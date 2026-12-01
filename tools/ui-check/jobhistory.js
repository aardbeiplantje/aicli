// The job history on the page: a finished job is archived with its icon (ok), a click on its row opens its detail (its input,
// its output, its stats and its file), a revert takes its job out of the history, and the history is still there after the server
// restarts (a new aicli reads the session's jobs file). Needs the fake services and a server with a state dir that the restart keeps:
//   python3 tools/ui-check/fake-services.py 8790 8791 &
//   AI_IMAGE=1 AICLI_CHECK_STATE=<dir> AICLI_CHECK_PORT=8772 AICLI_CHECK_LLM=http://127.0.0.1:8790/v1 AICLI_CHECK_IMAGE=http://127.0.0.1:8791/rocm sh tools/ui-check/start-server.sh
//   AICLI_URL=http://127.0.0.1:8772 AICLI_STATE=<dir> NODE_PATH=$(npm root -g) node jobhistory.js
// (the same environment as for jobs.js; the check restarts the server itself, with the same settings).
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const { open, state, url } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
const sleep = ms => new Promise(r => setTimeout(r, ms));
const OK = '✅';

// the server stops (its pid is in the state dir) and starts again with the same settings and state dir
async function restartServer() {
  const pid = parseInt(fs.readFileSync(state + '/server.pid', 'utf8'), 10);
  process.kill(pid, 'SIGINT');
  for (let i = 0; i < 100; i++) {
    try { process.kill(pid, 0); } catch (e) { break; }
    await sleep(100);
  }
  const env = Object.assign({}, process.env, { AI_IMAGE: '1', AICLI_CHECK_STATE: state, AICLI_CHECK_PORT: new URL(url).port });
  const r = spawnSync('sh', [path.join(__dirname, 'start-server.sh')], { env, stdio: 'ignore' });
  if (r.status !== 0) throw new Error('the server did not start again');
}

(async () => {
  // 1. a picture job ends: it is archived, with the ok icon
  let { b, p, errors } = await open();
  await p.fill('#text', 'draw a cube');
  await p.click('#send');
  await p.waitForFunction(() => document.querySelectorAll('#jobarchive li').length >= 1, null, { timeout: 30000 });
  const icon = await p.$eval('#jobarchive .jicon', x => x.textContent);
  check(icon === OK, 'a job that ended is archived with the ok icon (' + icon + ')');
  check(await p.$eval('#joblist', ul => ul.children.length) === 0, 'and the running list is empty');

  // 1b. a reload: the picture the job wrote is still in the chat, inline, with its download (the history has it on the start call)
  await p.reload();
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  await p.waitForFunction(() => document.querySelectorAll('#log .msg.file img').length >= 1, null, { timeout: 15000 });
  const picSrc = await p.$eval('#log .msg.file img', i => i.getAttribute('src'));
  check(/path=live\.png/.test(picSrc || ''), 'after a reload the picture is still in the chat (' + picSrc + ')');
  check(/path=live\.png/.test(await p.$eval('#log .msg.file a', a => a.getAttribute('href'))), '  and it has its link (download)');

  // 2. a click on the row opens its detail: the input by name, the output, the status, the file
  await p.click('#jobarchive .jtool'); // the row's head: the detail is inside the row, so its middle is not the head
  await p.waitForFunction(() => !!document.querySelector('#jobarchive .jdetail pre') &&
    document.querySelector('#jobarchive .jdetail pre').textContent.length > 0, null, { timeout: 15000 });
  const detail = await p.$eval('#jobarchive .jdetail', x => x.textContent);
  check(/prompt/.test(detail) && /a cube/.test(detail), 'the detail has the input by its name (prompt: a cube)');
  check(/started/.test(detail) && /seconds/.test(detail), 'and the stats: when it started, and its seconds');
  check(/wrote live\.png/.test(detail), 'and the output');
  const href = await p.$eval('#jobarchive .jdetail a', a => a.getAttribute('href'));
  check(/path=live\.png/.test(href || ''), 'the file it wrote is linked (' + href + ')');
  check(await p.$eval('#jobarchive li', li => li.getAttribute('aria-expanded')) === 'true', 'the row says it is open');
  // a click in the detail does not close it
  await p.click('#jobarchive .jdetail pre');
  check(await p.$eval('#jobarchive li', li => li.getAttribute('aria-expanded')) === 'true', 'a click in the detail keeps it open');
  await p.click('#jobarchive .jtool');
  check(await p.$eval('#jobarchive li', li => li.getAttribute('aria-expanded')) === 'false', 'a click on the row closes it');

  // 3. a revert takes the job out of the history
  await p.fill('#text', 'draw a cube');
  await p.click('#send');
  await p.waitForFunction(() => document.querySelectorAll('#jobarchive li').length >= 2, null, { timeout: 30000 });
  await p.waitForFunction(() => { const r = document.querySelectorAll('#log .tag button.revert');
    return r.length > 0 && !r[r.length - 1].disabled; }, null, { timeout: 30000 });
  const revert = p.locator('#log .tag button.revert').last();
  await revert.click();
  await revert.click();
  await p.waitForFunction(() => document.querySelectorAll('#jobarchive li').length === 1, null, { timeout: 15000 });
  check(true, 'a revert takes its job out of the history (one archived job is left)');

  // 4. the history survives a restart of the server
  const kept = await p.$eval('#jobarchive .jid', x => x.textContent);
  await b.close();
  await restartServer();
  ({ b, p, errors } = await open());
  await p.waitForFunction(() => document.querySelectorAll('#jobarchive li').length >= 1, null, { timeout: 30000 });
  check((await p.$eval('#jobarchive .jid', x => x.textContent)) === kept, 'after a restart of the server the job is still in the history (' + kept + ')');
  check((await p.$eval('#jobarchive .jicon', x => x.textContent)) === OK, '  and still with its ok icon');
  await p.click('#jobarchive .jtool');
  await p.waitForFunction(() => !!document.querySelector('#jobarchive .jdetail pre'), null, { timeout: 15000 });
  check(/wrote live\.png/.test(await p.$eval('#jobarchive .jdetail', x => x.textContent)), '  and its detail is there too');

  // 5. each session has its own list: a new session has none, and the first one's list is there again after the switch back
  const first = await p.$eval('#session', x => x.value);
  if (!(await p.isVisible('#newsession'))) { await p.click('#menu-btn'); }
  await p.fill('#newsession', 'other-jobs');
  await p.click('#newsessionbtn');
  await p.waitForFunction(() => document.getElementById('status').textContent.indexOf('other-jobs') >= 0, null, { timeout: 15000 });
  await sleep(500);
  check(await p.$eval('#jobarchive', ul => ul.children.length) === 0 && await p.$eval('#joblist', ul => ul.children.length) === 0,
    'a new session has no jobs');
  await p.selectOption('#session', first);
  await p.waitForFunction(() => document.querySelectorAll('#jobarchive li').length >= 1, null, { timeout: 15000 });
  check((await p.$eval('#jobarchive .jid', x => x.textContent)) === kept, 'the first session\'s history is there after the switch back (' + kept + ')');

  check(errors.length === 0, 'the page has no errors' + (errors.length ? ': ' + errors.join(' | ') : ''));
  await b.close();
  console.log(failed ? failed + ' check(s) failed' : 'all checks passed');
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAIL ' + e.message); process.exit(1); });
