// The QR box's countdown: next to the code, "valid for N s" counts down from the ticket's validity; at zero the box is
// reverted (no code, no link, no count, the button "log in on another device" is there again), so a new code has to be
// asked for. The close button stops the count too. The local interface has no auth service, so /auth/qr/new is answered
// here with a short ticket (6 s), the way auth.pl answers it (svg, url, ttl). Uses common.js's settings.
const { firefox } = require('playwright');
const { url, token } = require('./common');

const SVG = '<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10"/></svg>';
const TTL = 6;

(async () => {
  const b = await firefox.launch();
  const ctx = await b.newContext({ viewport: { width: 900, height: 700 } });
  const p = await ctx.newPage();
  let failed = 0;
  const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
  const errors = [];
  p.on('pageerror', e => errors.push(e.message));
  let asked = 0;
  await p.route('**/auth/qr/new', route => {
    asked++;
    route.fulfill({ status: 200, contentType: 'application/json',
      body: JSON.stringify({ svg: SVG, url: 'https://ai.example.test/login.html#qr=check' + asked, ttl: TTL }) + '\n' });
  });
  // the other-device button is enabled for an account with a second step (the page asks /auth/me)
  await p.route('**/auth/me', route => route.fulfill({ status: 200, contentType: 'application/json',
    body: JSON.stringify({ user: 'acme', totp: true, fresh: true }) + '\n' }));
  await p.goto(url + '/?token=' + token);
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  await p.click('#menu-btn');
  await p.waitForFunction(() => document.getElementById('menu').classList.contains('open'));

  await p.click('#qrnew');
  await p.waitForFunction(() => document.getElementById('qrcount').textContent.startsWith('valid for'), null, { timeout: 10000 });
  const first = await p.textContent('#qrcount');
  const n1 = parseInt(first.match(/\d+/)[0], 10);
  check(n1 <= TTL && n1 >= TTL - 1, 'the count starts at the ticket\'s validity: ' + first);
  await p.waitForTimeout(1600);
  const later = await p.textContent('#qrcount');
  const n2 = parseInt(later.match(/\d+/)[0], 10);
  check(n2 < n1, 'the count goes down: ' + first + ' -> ' + later);
  check(await p.getAttribute('#qrimg', 'src') !== null, 'the code is shown while it is valid');

  // at zero the box is reverted: no code, no link, no count, and the button asks again
  await p.waitForFunction(() => document.getElementById('qrbox').hidden, null, { timeout: 12000 });
  const reverted = await p.evaluate(() => ({
    hidden: document.getElementById('qrbox').hidden,
    src: document.getElementById('qrimg').getAttribute('src'),
    note: document.getElementById('qrnote').textContent,
    count: document.getElementById('qrcount').textContent,
    copy: document.getElementById('qrcopy').hidden,
    button: !document.getElementById('qrnew').disabled,
  }));
  check(reverted.hidden && reverted.src === null && reverted.note === '' && reverted.count === '' && reverted.copy,
    'at zero the box is reverted: no code, no link, no count');
  check(reverted.button, 'and the button "log in on another device" is there to ask again');

  // asking again makes a new code and a new count
  await p.click('#qrnew');
  await p.waitForFunction(() => document.getElementById('qrcount').textContent.startsWith('valid for'), null, { timeout: 10000 });
  check(asked === 2, 'a second request is made to the server (asked ' + asked + ' times)');

  // the close button stops the count and reverts the box at once
  await p.click('#qrclose');
  await p.waitForTimeout(1200);
  check(await p.textContent('#qrcount') === '' && (await p.getAttribute('#qrimg', 'src')) === null,
    'close stops the count, and the box is reverted');

  // a refused request says why and shows no picture: no empty white square
  await p.unroute('**/auth/qr/new');
  await p.route('**/auth/qr/new', route => route.fulfill({ status: 403, contentType: 'text/plain',
    body: 'a two-step login is needed first\n' }));
  await p.click('#qrnew');
  await p.waitForFunction(() => document.getElementById('qrnote').textContent.includes('two-step'), null, { timeout: 10000 });
  const refused = await p.evaluate(() => ({
    shown: document.getElementById('qrbox').hidden === false,
    imgHidden: document.getElementById('qrimg').hidden,
    src: document.getElementById('qrimg').getAttribute('src'),
  }));
  check(refused.shown && refused.imgHidden && refused.src === null,
    'a refused request shows its reason and no empty picture');

  check(errors.length === 0, 'no page errors (' + JSON.stringify(errors) + ')');
  await b.close();
  console.log(failed ? failed + ' check(s) failed' : 'all checks passed');
  process.exit(failed ? 1 : 0);
})().catch(e => { console.error('FAILED', e.message); process.exit(1); });
