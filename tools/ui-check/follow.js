// The page follows a streamed answer on a phone: the newest lines of the answer stay above the message box (the form),
// and above the keyboard when it is up. A long chat is filled first; then "slow please" streams an answer a second a word.
// Checks: with no keyboard, and with the keyboard covering 300 px (a stand-in for visualViewport, as in input-bottom.js),
// the newest answer's last line is above the form in each sample, and the page moves with the answer.
//   AICLI_URL=... AICLI_STATE=<state dir> [AICLI_SHOTS=<dir>] NODE_PATH=$(npm root -g) node follow.js
// Needs the fake services (fake-services.py) and a server started with AICLI_CHECK_LLM (see start-server.sh).
const fs = require('fs');
const path = require('path');
const { firefox } = require('playwright');
const { url, token } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };

// a stand-in visualViewport: its height is set by the check, and its listeners get the events
const FAKE_VV = () => {
  const listeners = {};
  const vv = {
    width: window.innerWidth, height: window.innerHeight, offsetTop: 0, offsetLeft: 0, scale: 1,
    addEventListener(type, fn) { (listeners[type] = listeners[type] || []).push(fn); },
    removeEventListener() {},
    fire(type) { (listeners[type] || []).forEach(fn => fn({ type })); },
  };
  Object.defineProperty(window, 'visualViewport', { configurable: true, get: () => vv });
  window.__vv = vv;
};

// the newest answer's last line and the form's top edge, in the screen's coordinates, and the scroll position
const sample = p => p.evaluate(() => {
  const answers = document.querySelectorAll('#log .answer');
  const last = answers[answers.length - 1];
  return {
    answerBottom: last ? last.getBoundingClientRect().bottom : null,
    formTop: document.getElementById('form').getBoundingClientRect().top,
    scrollY: window.scrollY,
    words: last ? (last.textContent.match(/word\d+/g) || []).length : 0,
  };
});

async function run(b, keyboard) {
  const ctx = await b.newContext({ viewport: { width: 390, height: 844 }, deviceScaleFactor: 1 });
  const p = await ctx.newPage();
  p.errors = [];
  p.on('pageerror', e => p.errors.push('pageerror: ' + e.message));
  await p.addInitScript(FAKE_VV);
  await p.goto(url + '/?token=' + token);
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });

  // a new session, filled with exchanges so the chat is taller than the screen
  await p.click('#menu-btn');
  await p.click('#newsessionbtn');
  await p.waitForFunction(() => document.querySelectorAll('#log .user, #log .answer').length === 0, null, { timeout: 15000 });
  await p.click('#menu-btn');
  await p.waitForTimeout(300);
  for (let k = 1; k <= 10; k++) {
    const before = await p.evaluate(() => document.querySelectorAll('#log .answer').length);
    await p.fill('#text', 'describe ' + k);
    await p.click('#send');
    await p.waitForFunction(n => document.querySelectorAll('#log .answer').length > n, before, { timeout: 15000 });
    await p.waitForTimeout(150);
  }
  await p.waitForTimeout(300);

  const name = keyboard ? 'keyboard up' : 'no keyboard';
  await p.fill('#text', 'slow please');
  await p.click('#send');
  if (keyboard) {
    // the keyboard comes with the focus of the text box
    await p.click('#text');
    await p.evaluate(kb => { window.__vv.height = window.innerHeight - kb; window.__vv.fire('resize'); }, 300);
  }

  // stream for about six words, sampling each second; the answer's last line must stay above the form
  const first = await sample(p);
  let hidden = 0, samples = [];
  for (let t = 0; t < 7; t++) {
    await p.waitForTimeout(1000);
    const s = await sample(p);
    samples.push(s);
    // a line under the form (or the keyboard) is not seen: its bottom edge is below the form's top
    if (s.answerBottom > s.formTop + 1) hidden++;
  }
  const last = samples[samples.length - 1];
  check(last.words >= 5, `${name}: the answer streams (${last.words} words in seven seconds)`);
  check(hidden === 0, `${name}: the newest line is above the form in every sample (${hidden} of 7 under it, last bottom ${Math.round(last.answerBottom)}, form top ${Math.round(last.formTop)})`);
  check(last.scrollY > first.scrollY, `${name}: the page moved with the answer (scrollY ${Math.round(first.scrollY)} → ${Math.round(last.scrollY)})`);

  if (process.env.AICLI_SHOTS) {
    fs.mkdirSync(process.env.AICLI_SHOTS, { recursive: true });
    await p.screenshot({ path: path.join(process.env.AICLI_SHOTS, keyboard ? 'follow-keyboard.png' : 'follow.png') });
  }

  // stop the answer, so the next case starts on a finished chat. With the keyboard up, the tap on stop keeps the focus in
  // the text box, so the form does not move under the finger
  const beforeStop = (await sample(p)).formTop;
  await p.click('#abort');
  if (keyboard) {
    const after = await sample(p);
    const focused = await p.evaluate(() => document.activeElement.id);
    check(focused === 'text' && Math.abs(after.formTop - beforeStop) < 2, `${name}: a tap on stop keeps the focus in the text box and the form in place (focus ${focused}, form top ${Math.round(beforeStop)} → ${Math.round(after.formTop)})`);
  }
  await p.waitForFunction(() => document.getElementById('abort').disabled, null, { timeout: 15000 });
  check(p.errors.length === 0, `${name}: no page errors (${JSON.stringify(p.errors)})`);
  await ctx.close();
}

(async () => {
  const b = await firefox.launch();
  await run(b, false);
  await run(b, true);
  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
