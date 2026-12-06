// A revert confirmed while an answer runs: "bigpicture" makes the picture a job of 25 s, so the turn ends
// with the job started, and the job's result wakes the chat (a turn of its own, with the picture and an
// answer on the same exchange). The revert is armed ("sure?") and confirmed while that wake turn runs: the
// answer is cancelled, and the exchange, with its picture, is taken out when the turn has stopped. Needs the fake services and
// a fresh fixture, with the image tool offered (AI_IMAGE=1):
//   python3 tools/ui-check/fake-services.py 8780 8781 &
//   AI_IMAGE=1 AICLI_CHECK_LLM=http://127.0.0.1:8780/v1 AICLI_CHECK_IMAGE=http://127.0.0.1:8781/rocm sh tools/ui-check/start-server.sh
//   AICLI_URL=... AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node revert-wake.js
const fs = require('fs');
const { open, chatFile, state } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };

(async () => {
  const { b, p, errors } = await open();
  await p.fill('#text', 'bigpicture one');
  await p.click('#send');
  await p.waitForFunction(() => document.getElementById('send').disabled, null, { timeout: 15000 });
  await p.waitForFunction(() => {
    const bs = document.querySelectorAll('#log .tag button.revert');
    const last = bs[bs.length - 1];
    return !document.getElementById('send').disabled && last && !last.disabled && last.textContent === 'revert';
  }, null, { timeout: 90000 });
  // the job's result comes (the picture) and wakes the chat: a turn starts on the same exchange
  await p.waitForFunction(() => document.getElementById('send').disabled, null, { timeout: 60000 });
  const armed = p.locator('#log .tag button.revert').last();
  check(await armed.isEnabled(), 'the revert of the exchange is enabled while its wake turn runs');

  // ask for the revert (sure?) and confirm it at once, during the wake turn: the page says the answer is cancelled
  await armed.click();
  check(await armed.textContent() === 'sure?', 'the revert asks "sure?"');
  await armed.click();
  await p.waitForFunction(() => [...document.querySelectorAll('#log .msg.note')]
    .some(n => n.textContent.includes('the answer is cancelled')), null, { timeout: 5000 });
  check(true, 'the page says the answer is cancelled');

  // the turn stops: the exchange is taken out by itself, with its picture
  await p.waitForFunction(() => !document.getElementById('send').disabled, null, { timeout: 30000 });
  for (let t = 0; t < 40 && chatFile('s1').includes('bigpicture one'); t++) { await p.waitForTimeout(250); }
  await p.waitForTimeout(500);
  check(!chatFile('s1').includes('bigpicture one'), 'the exchange is taken out when the turn has stopped');
  check(await p.locator('#log .msg.user', { hasText: 'bigpicture one' }).count() === 0,
    'the page no longer shows the exchange');
  check(errors.length === 0, 'no page errors (' + JSON.stringify(errors) + ')');

  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
