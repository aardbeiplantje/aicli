// The two-step login set up on the page, in headless Firefox. Without a second step the menu's "log in on
// another device" is greyed out, with "set up two-step login" next to it and a line saying why; the set-up
// shows the QR code and the secret, a wrong code is refused, the app's code keeps the set-up, and the buttons
// change. A set-up that needs a sign-in again is said so. The auth service is not here: /auth/me, the set-up
// and its confirm are answered by this check (the app's code is 123456). Needs the local interface
// (start-server.sh) and qrencode on the PATH. Uses common.js's settings.
const { firefox, devices } = require('playwright');
const { execFileSync } = require('child_process');
const { url, token } = require('./common');

const views = [
  { name: 'phone', viewport: devices['iPhone 13'].viewport, userAgent: devices['iPhone 13'].userAgent },
  { name: 'desktop', viewport: { width: 900, height: 700 }, userAgent: undefined },
];
const shots = process.env.AICLI_SHOTS;

// the answers of the check's auth service: the account's state, the set-up, the confirm
function serviceFor(state) {
  return {
    me: route => {
      if (state.me === 500) return route.fulfill({ status: 500, contentType: 'text/plain', body: 'no\n' });
      return route.fulfill({ status: 200, contentType: 'application/json',
        body: JSON.stringify({ user: 'dana', totp: state.totp, fresh: state.fresh }) + '\n' });
    },
    setup: route => {
      if (!state.fresh) return route.fulfill({ status: 403, contentType: 'text/plain', body: 'sign in again first: a two-step login is set up with a sign-in of the last 300 seconds\n' });
      const secret = 'JBSWY3DPEHPK3PXP';
      const uri = `otpauth://totp/aicli:dana?secret=${secret}&issuer=aicli`;
      const svg = execFileSync('qrencode', ['-t', 'SVG', '-m', '2', '-o', '-', uri]).toString();
      return route.fulfill({ status: 200, contentType: 'application/json',
        body: JSON.stringify({ secret, url: uri, svg, ttl: 600 }) + '\n' });
    },
    confirm: route => {
      const body = JSON.parse(route.request().postData() || '{}');
      if (body.code !== '123456') return route.fulfill({ status: 401, contentType: 'text/plain', body: 'that is not the code the app shows now: try the next one\n' });
      state.totp = true;
      return route.fulfill({ status: 200, contentType: 'application/json', body: '{"totp":true}\n' });
    },
  };
}

(async () => {
  const b = await firefox.launch();
  let failed = 0;
  const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
  const scenarios = [
    { name: 'no second step, recent sign-in', start: { totp: false, fresh: true, me: 200 } },
    { name: 'no second step, old sign-in', start: { totp: false, fresh: false, me: 200 } },
    { name: 'second step on', start: { totp: true, fresh: true, me: 200 } },
    { name: 'the account is not answered', start: { totp: false, fresh: true, me: 500 } },
  ];
  for (const v of views) {
    for (const sc of scenarios) {
      const state = { ...sc.start };
      const svc = serviceFor(state);
      const ctx = await b.newContext({ viewport: v.viewport, userAgent: v.userAgent });
      const p = await ctx.newPage();
      const errors = [];
      p.on('pageerror', e => errors.push(e.message));
      await p.route('**/auth/me', svc.me);
      await p.route('**/auth/totp/setup', svc.setup);
      await p.route('**/auth/totp/confirm', svc.confirm);
      await p.goto(url + '/?token=' + token);
      await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
      await p.click('#menu-btn');
      await p.waitForFunction(() => document.getElementById('menu').classList.contains('open'));
      // the state of the buttons once /auth/me has answered (or not)
      await p.waitForTimeout(600);
      const at = await p.evaluate(() => ({
        qrDisabled: document.getElementById('qrnew').disabled,
        setupShown: !document.getElementById('totpnew').hidden,
        noteShown: !document.getElementById('twofanote').hidden,
      }));
      const tag = `${v.name}: ${sc.name}:`;
      if (sc.start.me === 500) {
        check(at.qrDisabled && !at.setupShown && !at.noteShown, `${tag} no answer greys out the other-device login, no set-up offered`);
      } else if (sc.start.totp) {
        check(!at.qrDisabled && !at.setupShown && !at.noteShown, `${tag} the other-device login is on, no set-up offered`);
      } else {
        check(at.qrDisabled && at.setupShown && at.noteShown, `${tag} greyed out, the set-up button and the reason shown`);
      }
      if (!sc.start.totp && sc.start.me === 200) {
        // the set-up: the QR code and the secret, the form
        await p.click('#totpnew');
        await p.waitForFunction(() => !document.getElementById('totpbox').hidden, null, { timeout: 10000 });
        await p.waitForTimeout(400);
        if (!sc.start.fresh) {
          const note = await p.textContent('#totpnote');
          check(/too old for the set-up/.test(note) && /sign in again/.test(note) && !/log out/.test(note), `${tag} an old sign-in is told to sign in again (not to log out)`);
          check(await p.evaluate(() => document.getElementById('totpform').hidden), `${tag} and no code is asked for`);
        } else {
          const shown = await p.evaluate(() => ({
            img: document.getElementById('totpimg').getAttribute('src') || '',
            secret: document.getElementById('totpsecret').textContent,
            form: !document.getElementById('totpform').hidden,
          }));
          check(shown.img.startsWith('data:image/svg+xml;base64,') && shown.secret === 'JBSWY3DPEHPK3PXP' && shown.form,
            `${tag} the set-up shows its QR code, the secret and the code field`);
          if (shots) await p.screenshot({ path: `${shots}/totp-setup-${v.name}.png`, fullPage: false });
          await p.fill('#totpcode', '111111');
          await p.click('#totpconfirm');
          await p.waitForFunction(() => /not the code/.test(document.getElementById('totpnote').textContent), null, { timeout: 10000 });
          check(await p.evaluate(() => document.getElementById('qrnew').disabled), `${tag} a wrong code keeps the other-device login greyed out`);
          await p.fill('#totpcode', '123456');
          await p.press('#totpcode', 'Enter');
          await p.waitForFunction(() => /two-step login is on/.test(document.getElementById('totpnote').textContent), null, { timeout: 10000 });
          const after = await p.evaluate(() => ({
            qrDisabled: document.getElementById('qrnew').disabled,
            setupShown: !document.getElementById('totpnew').hidden,
            noteShown: !document.getElementById('twofanote').hidden,
          }));
          check(!after.qrDisabled && !after.setupShown && !after.noteShown, `${tag} the app's code turns it on: the other-device login is live, the set-up gone`);
          if (shots) await p.screenshot({ path: `${shots}/totp-on-${v.name}.png`, fullPage: false });
        }
      }
      check(errors.length === 0, `${tag} no page errors${errors.length ? ': ' + errors.join('; ') : ''}`);
      await ctx.close();
    }
  }
  await b.close();
  if (failed) { console.log(`${failed} check(s) failed`); process.exit(1); }
  console.log('all checks passed');
})().catch(e => { console.error(e); process.exit(1); });
