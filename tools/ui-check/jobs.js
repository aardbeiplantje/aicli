// The jobs of the chat on the page: a status on the right, each job's tool, state and seconds, and a cancel for a
// running one. A message with "bigpicture" asks for a picture that takes 25 seconds (a running job). Checks: the
// status shows the job, a reload keeps it, a cancel stops it (its picture is not written), a revert takes out the
// exchange of a running job with its job, and on a phone the status is above the chat, with no sideways scroll.
// Needs the fake services and a fresh fixture (see "Testing the page in a browser" in AGENTS.md):
//   python3 tools/ui-check/fake-services.py 8790 8791 &
//   AI_IMAGE=1 AICLI_CHECK_PORT=8772 AICLI_CHECK_LLM=http://127.0.0.1:8790/v1 AICLI_CHECK_IMAGE=http://127.0.0.1:8791/rocm sh tools/ui-check/start-server.sh
// (AI_IMAGE=1: the generate_image tool is offered, the fake model's list has no capability for it. Stop the
// server of an earlier run first: a server on the same port keeps the page, and the new one does not start.)
//   AICLI_URL=http://127.0.0.1:8772 AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node jobs.js
const fs = require('fs');
const { open, state } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
const sleep = ms => new Promise(r => setTimeout(r, ms));

(async () => {
  const { b, p, errors } = await open();
  // the running jobs (#joblist) and the archived ones (#jobarchive: ok, exited badly, or stopped)
  const rowsOf = sel => p.$$eval(sel + ' li', lis => lis.map(li => ({
    text: li.textContent,
    state: li.querySelector('.jstate') ? li.querySelector('.jstate').textContent : '',
    cancel: !!li.querySelector('button') })));
  const rows = () => rowsOf('#joblist');
  const archived = () => rowsOf('#jobarchive');
  const panelShown = () => p.evaluate(() => !document.getElementById('jobs').hidden);
  const chat = () => fs.readFileSync(state + '/ai/sessions/s1/chat', 'utf8');

  // 1. a message starts a job: the status on the right shows it running, with a cancel
  await p.fill('#text', 'draw a cube bigpicture');
  await p.click('#send');
  await p.waitForFunction(() => document.querySelectorAll('#joblist li').length >= 1, null, { timeout: 30000 });
  let r = await rows();
  check(r.length === 1 && /generate_image/.test(r[0].text) && r[0].state === 'running' && r[0].cancel,
    'the status shows the job running, with a cancel (' + JSON.stringify(r.map(x => x.text)) + ')');
  check(await panelShown(), 'the status is shown while a job runs');
  const wide = await p.evaluate(() => {
    const a = document.getElementById('jobs').getBoundingClientRect();
    const m = document.querySelector('main').getBoundingClientRect();
    return { asideLeft: a.left, mainLeft: m.left, mainRight: m.right };
  });
  check(wide.asideLeft >= wide.mainRight - 1, 'on a wide page the status is to the right of the chat');
  await sleep(1500);
  const secs1 = await p.$eval('#joblist .jsec', x => x.textContent);
  await sleep(2100);
  const secs2 = await p.$eval('#joblist .jsec', x => x.textContent);
  check(secs1 !== secs2, 'the seconds of a running job count on the page (' + secs1 + ' then ' + secs2 + ')');

  // 2. a reload keeps the status: the state carries the list
  await p.reload();
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  await p.waitForFunction(() => document.querySelectorAll('#joblist li').length >= 1, null, { timeout: 15000 });
  check((await rows()).length === 1, 'after a reload the status has the job');

  // 3. cancel: at once, and the picture that comes later is not written
  await p.click('#joblist button');
  await p.waitForFunction(() => {
    const s = document.querySelector('#jobarchive .jstate');
    return s && s.textContent === 'stopped';
  }, null, { timeout: 15000 });
  check((await rows()).length === 0, 'a cancelled job leaves the running list');
  check((await archived())[0] && (await archived())[0].state === 'stopped' && !(await archived())[0].cancel,
    'and is archived as stopped, with no cancel');
  await sleep(27000); // the picture would have come after 25 seconds
  check(!fs.existsSync(state + '/root/live.png'), 'the cancelled job writes no picture');

  // 4. a revert takes out the exchange of a running job: the job goes with it
  await p.fill('#text', 'draw a cube bigpicture');
  await p.click('#send');
  await p.waitForFunction(() => {
    const lis = document.querySelectorAll('#joblist li');
    const last = lis[lis.length - 1];
    return lis.length >= 1 && last && last.querySelector('.jstate') && last.querySelector('.jstate').textContent === 'running';
  }, null, { timeout: 30000 });
  const before = (chat().match(/draw a cube bigpicture/g) || []).length;
  // the revert of the new exchange comes with its answer, after the turn: until then the last revert in the
  // page is an earlier exchange's, which stays disabled (so the click waits for the new one, enabled)
  await p.waitForFunction(() => { const r = document.querySelectorAll('#log .tag button.revert');
    return r.length > 0 && !r[r.length - 1].disabled; }, null, { timeout: 30000 });
  const revert = p.locator('#log .tag button.revert').last();
  await revert.click();
  await revert.click();
  await p.waitForFunction(() => document.querySelectorAll('#joblist li').length === 0, null, { timeout: 15000 });
  const after = (chat().match(/draw a cube bigpicture/g) || []).length;
  check(before === 2 && after === 1, 'the revert takes out the exchange (questions: ' + before + ' then ' + after + ')');
  check((await archived()).length === 1 && (await archived())[0].state === 'stopped',
    'the revert takes the reverted job out of the history: only the stopped job of the other exchange is left');
  await sleep(27000);
  check(!fs.existsSync(state + '/root/live.png'), 'the reverted job writes no picture');

  // 5. a phone: the status is above the chat, and nothing scrolls sideways
  await p.setViewportSize({ width: 390, height: 800 });
  await sleep(300);
  const phone = await p.evaluate(() => ({
    sideways: document.documentElement.scrollWidth > window.innerWidth,
    jobsTop: document.getElementById('jobs').getBoundingClientRect().top,
    logTop: document.getElementById('log').getBoundingClientRect().top }));
  check(!phone.sideways, 'on a phone nothing scrolls sideways');
  check(phone.jobsTop < phone.logTop, 'on a phone the status is above the chat');

  check(errors.length === 0, 'the page has no errors' + (errors.length ? ': ' + errors.join(' | ') : ''));
  await b.close();
  console.log(failed ? failed + ' check(s) failed' : 'all checks passed');
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAIL ' + e.message); process.exit(1); });
