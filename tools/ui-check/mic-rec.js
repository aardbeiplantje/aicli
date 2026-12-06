// The mic button while it records: a solid, bright red disc with a white mic, and a ring that pulses (not with reduced
// motion). Headless Firefox has no microphone, so the recording state is set the way the page sets it (the class rec and
// aria-pressed), then the computed style is read. The hover keeps the red. Writes screenshots with AICLI_SHOTS.
//   AICLI_URL=... AICLI_STATE=<state dir> [AICLI_SHOTS=<dir>] NODE_PATH=$(npm root -g) node mic-rec.js
const fs = require('fs');
const path = require('path');
const { firefox } = require('playwright');
const { url, token } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };

const style = p => p.evaluate(() => {
  const m = document.getElementById('mic');
  const s = getComputedStyle(m);
  return { color: s.color, background: s.backgroundColor, animation: s.animationName, disabled: m.disabled };
});

(async () => {
  const dir = process.env.AICLI_SHOTS;
  if (dir) fs.mkdirSync(dir, { recursive: true });
  const b = await firefox.launch();

  for (const [name, viewport, reducedMotion] of [
    ['phone', { width: 390, height: 844 }, 'no-preference'],
    ['desktop', { width: 1000, height: 700 }, 'no-preference'],
    ['phone, reduced motion', { width: 390, height: 844 }, 'reduce'],
  ]) {
    const ctx = await b.newContext({ viewport, deviceScaleFactor: dir ? 2 : 1, reducedMotion });
    const p = await ctx.newPage();
    const errors = [];
    p.on('pageerror', e => errors.push('pageerror: ' + e.message));
    await p.goto(url + '/?token=' + token);
    await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
    // the mic is enabled only with a recognizer; the state of the page's voice check decides it, so the check sets it
    await p.evaluate(() => { const m = document.getElementById('mic'); m.disabled = false; m.title = 'speak'; });
    await p.waitForTimeout(100);

    const idle = await style(p);
    check(idle.background === 'rgba(0, 0, 0, 0)' && idle.animation === 'none', `${name}: the mic at rest has no red disc and no pulse`);

    await p.evaluate(() => { const m = document.getElementById('mic'); m.classList.add('rec'); m.setAttribute('aria-pressed', 'true'); });
    await p.waitForTimeout(100);
    const rec = await style(p);
    check(rec.background === 'rgb(240, 32, 44)', `${name}: recording: the disc is bright red (${rec.background})`);
    check(rec.color === 'rgb(255, 255, 255)', `${name}: recording: the mic is white (${rec.color})`);
    if (reducedMotion === 'reduce') {
      check(rec.animation === 'none', `${name}: recording: no pulse with reduced motion (${rec.animation})`);
    } else {
      check(rec.animation === 'rec-pulse', `${name}: recording: the ring pulses (${rec.animation})`);
    }

    // the pointer over the recording mic keeps the red (the hover of the other buttons would take it)
    await p.hover('#mic');
    await p.waitForTimeout(100);
    const hovered = await style(p);
    check(hovered.background === 'rgb(240, 32, 44)' && hovered.color === 'rgb(255, 255, 255)',
      `${name}: recording, pointer over it: still the red disc (${hovered.background})`);

    if (dir) {
      const bar = await p.$('.bar');
      await bar.screenshot({ path: path.join(dir, `mic-rec-${name.replace(/[ ,]+/g, '-')}.png`) });
    }

    // stopped: the disc goes back to the bar's look
    await p.evaluate(() => { const m = document.getElementById('mic'); m.classList.remove('rec'); m.setAttribute('aria-pressed', 'false'); });
    await p.mouse.move(0, 0);
    await p.waitForTimeout(100);
    const stopped = await style(p);
    check(stopped.background === 'rgba(0, 0, 0, 0)' && stopped.animation === 'none', `${name}: stopped: back to the bar's look`);

    check(errors.length === 0, `${name}: no page errors (${JSON.stringify(errors)})`);
    await ctx.close();
  }

  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
