// The message box (the form: the text box and its buttons) sits at the bottom of the screen: in a new, empty chat
// too (not right under the header), and at the end of a long chat. On a phone, when the keyboard covers the bottom
// of the screen, the form rises by the part it covers (visualViewport); a pinch zoom does not lift it.
// The keyboard is a stand-in (headless Firefox has none): window.visualViewport is replaced before the page loads.
// Writes screenshots (AICLI_SHOTS, a directory) at deviceScaleFactor 2 for a person to look at.
//   AICLI_URL=... AICLI_STATE=<state dir> [AICLI_SHOTS=<dir>] NODE_PATH=$(npm root -g) node input-bottom.js
const fs = require('fs');
const path = require('path');
const { firefox } = require('playwright');
const { url, token } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };

// a stand-in visualViewport: its height, offset and scale are set by the check, and its listeners get the events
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

async function newPage(b, viewport) {
  const ctx = await b.newContext({ viewport, deviceScaleFactor: 2 });
  const p = await ctx.newPage();
  p.errors = [];
  p.on('pageerror', e => p.errors.push('pageerror: ' + e.message));
  p.on('console', m => {
    if (/was interrupted while the page was loading/.test(m.text())) return; // a navigation ends the event stream
    if (m.type() === 'error' || m.type() === 'warning') p.errors.push('console.' + m.type() + ': ' + m.text());
  });
  await p.addInitScript(FAKE_VV);
  await p.goto(url + '/?token=' + token);
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  return p;
}

// the form's bottom edge and the window's bottom edge, in CSS pixels
// (the page's own padding under the form is main's bottom padding: the form's edge is that far from the screen's)
const formBottom = p => p.evaluate(() => {
  const f = document.getElementById('form').getBoundingClientRect();
  const pad = parseFloat(getComputedStyle(document.querySelector('main')).paddingBottom);
  return { bottom: f.bottom, inner: window.innerHeight, pad };
});

(async () => {
  const dir = process.env.AICLI_SHOTS;
  if (dir) fs.mkdirSync(dir, { recursive: true });
  const b = await firefox.launch();

  for (const [name, viewport] of [['desktop', { width: 900, height: 700 }], ['phone', { width: 390, height: 844 }]]) {
    const p = await newPage(b, viewport);
    await p.click('#menu-btn');
    await p.click('#newsessionbtn');
    await p.waitForFunction(() => document.querySelectorAll('#log .user, #log .answer').length === 0, null, { timeout: 15000 });
    await p.click('#menu-btn'); // close the menu
    await p.waitForTimeout(300);
    let r = await formBottom(p);
    check(Math.abs(r.bottom - (r.inner - r.pad)) < 2, `${name}, new chat: the form is at the bottom of the screen (bottom ${r.bottom.toFixed(1)}, screen ${r.inner}, padding ${r.pad})`);
    if (dir) await p.screenshot({ path: path.join(dir, name + '-new-chat.png') });

    // a long chat: the form follows the end of the chat, and is at the bottom of the screen there
    for (let k = 1; k <= 6; k++) {
      await p.fill('#text', 'describe ' + k);
      await p.click('#send');
      await p.waitForFunction(n => document.querySelectorAll('.tag').length >= n, k, { timeout: 15000 });
    }
    await p.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
    await p.waitForTimeout(300);
    r = await formBottom(p);
    check(Math.abs(r.bottom - (r.inner - r.pad)) < 2, `${name}, long chat at its end: the form is at the bottom of the screen (bottom ${r.bottom.toFixed(1)}, screen ${r.inner}, padding ${r.pad})`);

    if (name === 'phone') {
      // the keyboard: the bottom 300 px of the screen are covered; the form rises by them
      await p.evaluate(() => { window.__vv.height = window.innerHeight - 300; window.__vv.fire('resize'); });
      await p.waitForTimeout(200);
      r = await formBottom(p);
      check(Math.abs(r.bottom - (r.inner - 300)) < 2, `phone, keyboard up (300 px covered): the form rises above it (bottom ${r.bottom.toFixed(1)}, keyboard at ${r.inner - 300})`);
      if (dir) await p.screenshot({ path: path.join(dir, 'phone-keyboard.png') });

      // a pinch zoom changes the visual viewport too, but it is no keyboard
      await p.evaluate(() => { window.__vv.height = window.innerHeight / 2; window.__vv.scale = 2; window.__vv.fire('resize'); });
      await p.waitForTimeout(200);
      r = await formBottom(p);
      check(Math.abs(r.bottom - (r.inner - r.pad)) < 2, `phone, pinch zoom: the form stays at the bottom (bottom ${r.bottom.toFixed(1)}, screen ${r.inner}, padding ${r.pad})`);
    }

    check(p.errors.length === 0, `${name}: no page errors (${JSON.stringify(p.errors)})`);
    await p.context().close();
  }

  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
