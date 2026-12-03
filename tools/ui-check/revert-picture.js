// A picture the model looked at is no question of the user: one revert takes the whole exchange out, the
// question with its picture and its answers, not only the picture and what came after it (the picture is
// the image tool's message, after the job's result). "bigpicture" makes the picture a job of 25 s, so its
// result wakes the chat; "inspect" makes the fake model call the image tool once the picture is there.
// Needs the fake services and a fresh fixture, with the image tool and vision offered:
//   python3 tools/ui-check/fake-services.py 8790 8791 8792 &
//   AI_IMAGE=1 AI_VISION=1 AICLI_CHECK_LLM=http://127.0.0.1:8790/v1 AICLI_CHECK_IMAGE=http://127.0.0.1:8791/rocm sh tools/ui-check/start-server.sh
//   AICLI_URL=... AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node revert-picture.js
const { open, chatFile } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
const sleep = ms => new Promise(r => setTimeout(r, ms));

(async () => {
  const { b, p, errors } = await open();
  await p.fill('#text', 'bigpicture inspect');
  await p.click('#send');
  await p.waitForFunction(() => document.getElementById('send').disabled, null, { timeout: 15000 });

  // the question's turn is over, then the job's result wakes the chat: the picture is in the chat file and its
  // answer is over
  for (let t = 0; t < 300 && !chatFile('s1').includes('Image: live.png'); t++) { await sleep(250); }
  check(chatFile('s1').includes('Image: live.png'), 'the model looked at the picture (its message is in the chat)');
  await p.waitForFunction(() => {
    const bs = document.querySelectorAll('#log .tag button.revert');
    const last = bs[bs.length - 1];
    return !document.getElementById('send').disabled && last && !last.disabled && last.textContent === 'revert';
  }, null, { timeout: 60000 });

  // one revert: two clicks on the last exchange's button
  const last = p.locator('#log .tag button.revert').last();
  await last.click();
  await last.click();
  for (let t = 0; t < 40 && chatFile('s1').includes('bigpicture inspect'); t++) { await sleep(250); }
  await sleep(500);
  const file = chatFile('s1');
  check(!file.includes('bigpicture inspect'), 'one revert takes the question out of the chat file');
  check(!file.includes('Image: live.png'), 'and the picture message with it');
  check(!file.includes('Here is the picture.'), 'and the answers of the exchange');

  // after a reload the page shows the chat without the exchange
  await p.reload();
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  await sleep(500);
  const shown = await p.evaluate(() => [...document.querySelectorAll('#log .msg.user')].map(u => u.textContent));
  check(!shown.some(t => t.includes('bigpicture') || t.includes('Image:')), 'after a reload no user line of the exchange is shown (' + JSON.stringify(shown) + ')');
  check(errors.length === 0, 'no page errors (' + JSON.stringify(errors) + ')');

  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
