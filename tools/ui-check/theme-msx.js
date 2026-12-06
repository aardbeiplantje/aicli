// The msx theme on the page: the theme list has it, choosing it paints the chat in the MSX screen's colours
// (white on dark blue) with the monospace font, a reload keeps it, and system takes it back. Writes a screenshot
// (AICLI_SHOT, a path) of the chat, at deviceScaleFactor 2, for a person to look at.
//   AICLI_URL=... AICLI_STATE=<state dir> [AICLI_SHOT=<png>] NODE_PATH=$(npm root -g) node theme-msx.js
const { firefox } = require('playwright');
const { url, token } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };

(async () => {
  const b = await firefox.launch();
  const ctx = await b.newContext({ viewport: { width: 900, height: 700 }, deviceScaleFactor: 2 });
  const p = await ctx.newPage();
  const errors = [];
  p.on('pageerror', e => errors.push('pageerror: ' + e.message));
  p.on('console', m => {
    // a navigation (the second load) ends the page's event stream: Firefox reports that as an error, it is not one
    if (/was interrupted while the page was loading/.test(m.text())) { return; }
    if (m.type() === 'error' || m.type() === 'warning') errors.push('console.' + m.type() + ': ' + m.text());
  });
  const load = async () => {
    await p.goto(url + '/?token=' + token);
    await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  };
  const openMenu = async () => { if (!(await p.isVisible('#theme'))) { await p.click('#menu-btn'); } };
  const paint = () => p.evaluate(() => {
    const body = getComputedStyle(document.body);
    return { attr: document.documentElement.getAttribute('data-theme'), bg: getComputedStyle(document.documentElement).getPropertyValue('--bg').trim(),
      background: body.backgroundColor, color: body.color, font: body.fontFamily };
  });

  await load();
  await openMenu();
  const options = await p.$$eval('#theme option', os => os.map(o => o.value));
  check(options.includes('msx'), 'the theme list has msx (' + options.join(', ') + ')');

  await p.selectOption('#theme', 'msx');
  let st = await paint();
  check(st.attr === 'msx', 'data-theme is msx on the page');
  check(st.bg === '#5455ed', '--bg is the MSX blue (' + st.bg + ')');
  check(st.background === 'rgb(84, 85, 237)', 'the page background is that blue (' + st.background + ')');
  check(st.color === 'rgb(255, 255, 255)', 'the text is white (' + st.color + ')');
  check(/mono|menlo|consolas|courier/i.test(st.font), 'the page text is in the monospace font (' + st.font + ')');
  check((await p.evaluate(() => localStorage.getItem('aicli-theme'))) === 'msx', 'the choice is remembered in the browser');

  await load();
  st = await paint();
  check(st.attr === 'msx' && st.background === 'rgb(84, 85, 237)', 'after a reload it is still msx');

  if (process.env.AICLI_SHOT) {
    await p.screenshot({ path: process.env.AICLI_SHOT });
    console.log('shot ' + process.env.AICLI_SHOT);
  }

  await openMenu();
  await p.selectOption('#theme', 'system');
  st = await paint();
  check(st.attr === null, 'system: no data-theme on the page');
  check(st.background !== 'rgb(84, 85, 237)', 'system: the page is not the MSX blue (' + st.background + ')');

  check(errors.length === 0, 'no page errors (' + JSON.stringify(errors) + ')');
  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
