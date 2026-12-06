// The chat's text size: on a phone the text is smaller than on a desktop (both looks), the menu's "size" chooses
// small, normal or large (and auto, the screen's), the choice is remembered in the browser (a reload keeps it), and
// the text box stays at 16 px (a smaller one zooms the page on iOS). Uses common.js's settings; needs no fixture.
//   AICLI_URL=... AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node textsize.js
const { firefox, devices } = require('playwright');
const { url, token } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };

(async () => {
  const b = await firefox.launch();
  const phone = devices['iPhone 13'];
  const views = [
    { name: 'phone', opts: { viewport: phone.viewport, userAgent: phone.userAgent, deviceScaleFactor: 1 } },
    { name: 'desktop', opts: { viewport: { width: 900, height: 700 } } },
  ];
  const errors = [];
  for (const v of views) {
    const ctx = await b.newContext(v.opts);
    const p = await ctx.newPage();
    p.on('pageerror', e => errors.push(e.message));
    await p.goto(url + '/?token=' + token);
    await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
    const size = () => p.evaluate(() => getComputedStyle(document.body).fontSize);
    const areaSize = () => p.evaluate(() => getComputedStyle(document.getElementById('text')).fontSize);
    const choose = async name => { await p.click('#menu-btn'); await p.waitForFunction(() => document.getElementById('menu').classList.contains('open'));
      await p.selectOption('#size', name); await p.click('#menu-btn'); };

    // the simple look (the default) and the cards look, at the screen's size
    const simple = await size();
    await p.evaluate(() => localStorage.removeItem('aicli-size'));
    await p.reload();
    await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
    const expect_simple = v.name === 'phone' ? '14px' : '16px';
    check((await size()) === expect_simple, v.name + ', simple look, auto: ' + (await size()) + ' (' + expect_simple + ')');
    check((await areaSize()) === '16px', v.name + ': the text box is 16 px');

    await choose('large');
    check((await size()) === '19px', v.name + ', large: ' + (await size()) + ' (19px)');
    check(await p.evaluate(() => document.documentElement.getAttribute('data-size')) === 'large', v.name + ': the choice is on the page');
    await p.reload();
    await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
    check((await size()) === '19px' && (await p.inputValue('#size')) === 'large', v.name + ': a reload keeps large');

    await choose('small');
    check((await size()) === '13px', v.name + ', small: ' + (await size()) + ' (13px)');
    await choose('auto');
    check((await size()) === expect_simple && (await p.evaluate(() => document.documentElement.hasAttribute('data-size'))) === false,
      v.name + ', auto: back to the screen\'s size');

    // the cards look: the body's own size (17 px desktop, 15 px phone), not the simple look's 1 px less
    const look = async name => { await p.click('#menu-btn'); await p.waitForFunction(() => document.getElementById('menu').classList.contains('open'));
      await p.selectOption('#look', name); await p.click('#menu-btn'); };
    await look('cards');
    const expect_cards = v.name === 'phone' ? '15px' : '17px';
    check((await size()) === expect_cards, v.name + ', cards look, auto: ' + (await size()) + ' (' + expect_cards + ')');
    await look('simple');
    await ctx.close();
  }
  check(errors.length === 0, 'no page errors (' + JSON.stringify(errors) + ')');
  await b.close();
  console.log(failed ? failed + ' check(s) failed' : 'all checks passed');
  process.exit(failed ? 1 : 0);
})().catch(e => { console.error('FAILED', e.message); process.exit(1); });
