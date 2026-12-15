// The login page and the back button. A browser that is logged in and opens the login page goes to the chat
// (GET /auth/me answers 200), and a login does not leave the login page in the history: after a login, back from
// the chat does not show the login page. A ticket from another device (#qr=) is not sent away, whoever opens it.
// Nothing here needs the local interface: the login page is the file, and the auth service is answered by the
// route stubs below (nginx and auth.pl do that in the product). Run: node login-back.js (NODE_PATH as in README).
const fs = require('fs');
const path = require('path');
const { firefox } = require('playwright');

const ORIGIN = 'http://aicli.test';
const LOGIN = fs.readFileSync(path.join(__dirname, '..', '..', 'ai', 'ui', 'login.html'));
const APP = '<!doctype html><title>aicli</title><p>the chat (a stand-in)</p>';
const TICKET = 'abcdefghijklmnopqrstuvwxyz0123456789';

(async () => {
  const b = await firefox.launch();
  const ctx = await b.newContext({ viewport: { width: 900, height: 700 } });
  const p = await ctx.newPage();
  let failed = 0;
  const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
  const errors = [];
  p.on('pageerror', e => errors.push(e.message));

  // the answers of the auth service for the browser's session: 200 when logged in, else 401
  let session = 401;
  await p.route('**/*', route => {
    const u = new URL(route.request().url());
    const json = body => route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify(body) + '\n' });
    if (u.pathname === '/login.html') return route.fulfill({ status: 200, contentType: 'text/html', body: LOGIN });
    if (u.pathname === '/') return route.fulfill({ status: 200, contentType: 'text/html', body: APP });
    if (u.pathname === '/auth/me') {
      return session === 200 ? json({ user: 'acme', totp: false, fresh: true })
        : route.fulfill({ status: 401, contentType: 'text/plain', body: 'unauthorized\n' });
    }
    if (u.pathname === '/auth/login') { session = 200; return json({ ok: true }); }
    if (u.pathname === '/auth/providers') return json({ google: false, github: false });
    if (u.pathname === '/auth/qr/peek') return json({ user: 'acme' });
    return route.fulfill({ status: 404, contentType: 'text/plain', body: 'not here\n' });
  });

  // 1. logged in: the login page goes to the chat, and back from there does not show the login page
  session = 200;
  await p.goto(ORIGIN + '/');                 // the chat: the first entry of the history
  await p.goto(ORIGIN + '/login.html');       // a logged-in browser opens the login page
  await p.waitForURL(u => u.pathname === '/', { timeout: 10000 }).catch(() => {});
  check(new URL(p.url()).pathname === '/', 'a logged-in browser that opens the login page goes to the chat (' + p.url() + ')');
  await p.goBack();
  check(!/login/.test(p.url()), 'back from the chat does not show the login page (' + p.url() + ')');

  // 2. logged out: the login page stays, with its form
  session = 401;
  await p.goto(ORIGIN + '/login.html');
  await p.waitForTimeout(1500);
  check(new URL(p.url()).pathname === '/login.html' && await p.isVisible('#f'),
    'a browser with no login stays on the login page, with its form');

  // 3. a login from the page: the login page is not kept in the history, so back does not show it
  session = 401;
  await p.goto(ORIGIN + '/');
  await p.goto(ORIGIN + '/login.html');
  await p.fill('input[name=user]', 'acme');
  await p.fill('#pw', 'right-password');     // a test stub: the auth service here takes any password
  await p.click('#f > button');
  await p.waitForURL(u => u.pathname === '/', { timeout: 10000 }).catch(() => {});
  check(new URL(p.url()).pathname === '/', 'a login goes to the chat (' + p.url() + ')');
  await p.goBack();
  check(!/login/.test(p.url()), 'after a login, back does not show the login page (' + p.url() + ')');

  // 4. a ticket from another device is not sent away by a browser that is logged in (from the chat, so that
  // the page is loaded anew: from the login page itself a change of the fragment loads nothing)
  session = 200;
  await p.goto(ORIGIN + '/');
  await p.goto(ORIGIN + '/login.html#qr=' + TICKET);
  await p.waitForFunction(() => !document.getElementById('qrask').hidden, null, { timeout: 10000 }).catch(() => {});
  await p.waitForTimeout(500);
  check(new URL(p.url()).pathname === '/login.html' && await p.isVisible('#qrask'),
    'a ticket from another device stays on the login page for the code, even when logged in');

  check(errors.length === 0, 'no page errors (' + JSON.stringify(errors) + ')');
  await b.close();
  console.log(failed ? failed + ' check(s) failed' : 'all checks passed');
  process.exit(failed ? 1 : 0);
})().catch(e => { console.error('FAILED', e.message); process.exit(1); });
