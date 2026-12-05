// The login on another device, on a phone-sized view: the menu's QR box is on the screen and its
// code can be tapped (the menu scrolls itself, the page does not scroll that far), the note and the
// buttons are under it, and an error of the request (429, 500) is shown in the box. The local
// interface has no auth service, so /auth/qr/new is answered here with a real code (qrencode) and
// the link the way auth.pl gives them. Needs qrencode on the PATH. Uses common.js's settings.
const { firefox, devices } = require('playwright');
const { execFileSync } = require('child_process');
const { url, token } = require('./common');

// the views: a phone (the one Playwright names) and a desktop window
const views = [
  { name: 'phone', viewport: devices['iPhone 13'].viewport, userAgent: devices['iPhone 13'].userAgent },
  { name: 'desktop', viewport: { width: 900, height: 700 }, userAgent: undefined },
];

// the request's answer: a code of the link, or a failure of the given status and text
function answer(route, status, text) {
  if (status !== 200) return route.fulfill({ status, contentType: 'text/plain', body: text + '\n' });
  const link = 'https://ai.example.test/login.html#qr=' + Math.random().toString(36).slice(2, 12);
  const svg = execFileSync('qrencode', ['-t', 'SVG', '-m', '2', '-o', '-', link]).toString();
  return route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify({ svg, url: link, ttl: 120 }) + '\n' });
}

(async () => {
  const b = await firefox.launch();
  let failed = 0;
  const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
  for (const v of views) {
    for (const scenario of [{ name: 'a code', status: 200 }, { name: 'too many tickets', status: 429, text: 'too many open tickets: use one of them, or wait' }]) {
      const ctx = await b.newContext({ viewport: v.viewport, userAgent: v.userAgent });
      const p = await ctx.newPage();
      const errors = [];
      p.on('pageerror', e => errors.push(e.message));
      await p.route('**/auth/qr/new', route => answer(route, scenario.status, scenario.text || ''));
      await p.goto(url + '/?token=' + token);
      await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
      await p.click('#menu-btn');
      await p.waitForFunction(() => document.getElementById('menu').classList.contains('open'));
      await p.click('#qrnew');
      // the box answers: a code (its image) or the error's text in the note
      await p.waitForFunction(() => document.getElementById('qrnote').textContent !== 'making the code...', null, { timeout: 10000 });
      const info = await p.evaluate(() => {
        const inView = el => { const r = el.getBoundingClientRect(); return r.top >= 0 && r.bottom <= innerHeight && r.width > 0 && r.height > 0; };
        const img = document.getElementById('qrimg'), note = document.getElementById('qrnote'), copy = document.getElementById('qrcopy');
        const c = img.getBoundingClientRect();
        const hit = document.elementFromPoint(c.left + c.width / 2, c.top + c.height / 2);
        return {
          note: note.textContent, noteInView: inView(note), copyVisible: !copy.hidden && inView(copy),
          imgSet: img.getAttribute('src') !== null, imgInView: inView(img), imgHit: hit === img,
        };
      });
      const label = v.name + ', ' + scenario.name;
      check(info.noteInView, label + ': the note is on the screen');
      if (scenario.status === 200) {
        check(info.imgSet && info.imgInView && info.imgHit, label + ': the code is on the screen and can be tapped');
        check(info.copyVisible, label + ': copy link is on the screen');
        check(/scan it with the phone/.test(info.note), label + ': the note says to scan it');
      } else {
        check(info.note === scenario.text, label + ': the error is shown in the box');
        check(!info.imgSet, label + ': no code is shown');
      }
      check(errors.length === 0, label + ': no page errors' + (errors.length ? ' (' + errors.join('; ') + ')' : ''));
      await ctx.close();
    }
  }
  await b.close();
  console.log(failed ? failed + ' check(s) failed' : 'all checks passed');
  process.exit(failed ? 1 : 0);
})().catch(e => { console.error('FAILED', e.message); process.exit(1); });
