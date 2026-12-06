// The refresh button in the header: it sits next to the menu button (left of the ☰), and a click loads the page again,
// with the chat as it was (the server keeps the sessions). Checks on a phone-sized and a desktop view.
//   AICLI_URL=... AICLI_STATE=<state dir> [AICLI_SHOTS=<dir>] NODE_PATH=$(npm root -g) node refresh.js
// Needs no model: the fixture's session has two exchanges.
const fs = require('fs');
const path = require('path');
const { firefox } = require('playwright');
const { url, token } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };

(async () => {
  const dir = process.env.AICLI_SHOTS;
  if (dir) fs.mkdirSync(dir, { recursive: true });
  const b = await firefox.launch();

  for (const [name, viewport] of [['phone', { width: 390, height: 844 }], ['desktop', { width: 1000, height: 700 }]]) {
    const ctx = await b.newContext({ viewport, deviceScaleFactor: dir ? 2 : 1 });
    const p = await ctx.newPage();
    const errors = [];
    p.on('pageerror', e => errors.push('pageerror: ' + e.message));
    p.on('console', m => {
      if (/was interrupted while the page was loading/.test(m.text())) return; // a reload ends the event stream
      if (m.type() === 'error') errors.push('console.error: ' + m.text());
    });
    await p.goto(url + '/?token=' + token);
    await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
    await p.waitForFunction(() => document.querySelectorAll('#log .user').length > 0, null, { timeout: 15000 });

    // the position: the refresh button is immediately left of the menu button, on the same line
    const pos = await p.evaluate(() => {
      const r = document.getElementById('reload-btn').getBoundingClientRect();
      const m = document.getElementById('menu-btn').getBoundingClientRect();
      return { reloadRight: r.right, menuLeft: m.left, reloadMid: (r.top + r.bottom) / 2, menuMid: (m.top + m.bottom) / 2,
        reloadW: r.width, menuW: m.width };
    });
    check(pos.reloadRight <= pos.menuLeft + 1 && pos.menuLeft - pos.reloadRight < 16,
      `${name}: the refresh button is next to the menu button (gap ${(pos.menuLeft - pos.reloadRight).toFixed(1)} px)`);
    check(Math.abs(pos.reloadMid - pos.menuMid) < 2, `${name}: both are on the same line`);
    check(pos.reloadW > 0 && pos.reloadW < 60, `${name}: the refresh button is small (${pos.reloadW.toFixed(1)} px wide)`);

    if (dir) {
      const header = await p.$('header');
      await header.screenshot({ path: path.join(dir, `header-${name}.png`) });
    }

    // a click loads the page again: the window is new, and the chat is back as it was
    const before = await p.evaluate(() => document.querySelectorAll('#log .user').length);
    await p.evaluate(() => { window.__before_reload = true; });
    await Promise.all([
      p.waitForNavigation({ waitUntil: 'load', timeout: 15000 }),
      p.click('#reload-btn'),
    ]);
    await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
    await p.waitForFunction(n => document.querySelectorAll('#log .user').length === n, before, { timeout: 15000 });
    const reloaded = await p.evaluate(() => window.__before_reload === undefined);
    check(reloaded, `${name}: a click loads the page again`);
    check(await p.evaluate(() => history.scrollRestoration) === 'manual', `${name}: the browser does not put back the scroll of a reload (scrollRestoration manual)`);
    check(await p.evaluate(() => document.querySelectorAll('#log .user').length) === before,
      `${name}: the chat is back as it was (${before} questions)`);

    check(errors.length === 0, `${name}: no page errors (${JSON.stringify(errors)})`);
    await ctx.close();
  }

  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
