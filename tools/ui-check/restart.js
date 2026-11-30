// A restart on the page: "failnext" makes the fake model fail its first request (a server error: the
// error line, and the revert and the restart in its tag). The page is reloaded while the restart waits:
// the restart is still there (the session's marker, the state). The restart makes the same request again,
// which answers; the chat keeps one question and one answer, and the button goes.
// Needs the fake services (fake-services.py: the LLM, image and audio ports) and start-server.sh with
// AICLI_CHECK_LLM and AI_RETRIES=0 (the server does not retry the failed request), a fresh fixture.
const fs = require('fs');
const { open, state } = require('./common');
let failures = 0;
function check(ok, what) { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failures++; }

(async () => {
  const { b, p, errors } = await open();
  await p.fill('#text', 'failnext hello');
  await p.click('#send');
  await p.waitForFunction(() => [...document.querySelectorAll('.msg.error')].some(e => /overloaded/.test(e.textContent)), null, { timeout: 30000 });
  await p.waitForFunction(() => document.querySelector('.tag button.restart'), null, { timeout: 10000 });
  const tags = await p.evaluate(() => {
    const r = document.querySelector('.tag button.restart');
    return [...r.parentNode.children].map(x => x.tagName + (x.className ? '.' + x.className : '') + (x.textContent ? ':' + x.textContent : ''));
  });
  console.log('      the tag: ' + tags.join(' | '));
  check(tags.some(t => t.startsWith('BUTTON.revert')) && tags.some(t => t.startsWith('BUTTON.restart')),
    'the restart button is in the same tag as the revert');
  check(tags.indexOf(tags.find(t => t.startsWith('BUTTON.restart'))) > tags.indexOf(tags.find(t => t.startsWith('BUTTON.revert'))),
    'the restart comes after the revert');
  await p.screenshot({ path: '/tmp/claude-1000/-work-aicli/0f1e1e5d-f467-502a-8a7f-0fb7e49020cc/scratchpad/restart-failed.png' });

  // a reload: the failure is still there, and so is the restart
  await p.reload();
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  await p.waitForFunction(() => document.querySelector('.tag button.restart'), null, { timeout: 15000 });
  check(true, 'after a reload the restart is still offered');

  // the restart: the same request again, and it answers
  await p.click('.tag button.restart');
  await p.waitForFunction(() => !document.querySelector('.tag button.restart') && document.querySelectorAll('.msg.answer').length > 0,
    null, { timeout: 90000 });
  check(true, 'after the restart the answer comes, and the restart button is gone');
  const log = fs.readFileSync(state + '/ai/sessions/s1/chat', 'utf8').trim().split('\n').map(l => JSON.parse(l));
  const questions = log.filter(m => m.role === 'user' && /failnext hello/.test(m.content));
  check(questions.length === 1, 'the chat has the question once (' + questions.length + ')');
  check(!log.some(m => m.role === 'assistant' && /overloaded/.test(m.content || '')), 'no failed answer is in the chat');
  const bad = errors.filter(e => !/favicon|404|Failed to load resource/.test(e));
  check(bad.length === 0, 'no page errors' + (bad.length ? ': ' + bad.join(' | ') : ''));
  await b.close();
  console.log(failures ? failures + ' failed' : 'all checks pass');
  process.exit(failures ? 1 : 0);
})().catch(e => { console.error(e); process.exit(2); });
