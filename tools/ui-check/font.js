// The font choice of the menu: "default" is the look's own font (nothing set on the page), "pixel" is VT323 (the
// font file is served behind the login and loaded), the size is raised for it, a reload keeps the choice, and
// default takes it back. Writes a screenshot (AICLI_SHOT, a path) of the chat in the msx theme with the pixel font,
// at deviceScaleFactor 2, for a person to look at.
//   AICLI_URL=... AICLI_STATE=<state dir> [AICLI_SHOT=<png>] NODE_PATH=$(npm root -g) node font.js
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
    // a navigation (a reload) ends the page's event stream: Firefox reports that as an error, it is not one
    if (/was interrupted while the page was loading/.test(m.text())) { return; }
    if (m.type() === 'error' || m.type() === 'warning') errors.push('console.' + m.type() + ': ' + m.text());
  });
  const load = async () => {
    await p.goto(url + '/?token=' + token);
    await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  };
  const openMenu = async () => { if (!(await p.isVisible('#font'))) { await p.click('#menu-btn'); } };
  const paint = () => p.evaluate(() => {
    const body = getComputedStyle(document.body);
    return { attr: document.documentElement.getAttribute('data-font'), family: body.fontFamily, size: parseFloat(body.fontSize),
      loaded: [...document.fonts].some(f => f.family.includes('VT323') && f.status === 'loaded') };
  });

  await load();
  await openMenu();
  const options = await p.$$eval('#font option', os => os.map(o => o.value));
  check(JSON.stringify(options) === '["default","pixel"]', 'the font choice offers default and pixel (' + options.join(', ') + ')');

  await p.selectOption('#theme', 'msx');
  let st = await paint();
  check(st.attr === null, 'default: no data-font on the page');
  check(!/VT323/.test(st.family), 'default: the look\'s own font, not the pixel one (' + st.family + ')');
  const defaultSize = st.size;

  await p.selectOption('#font', 'pixel');
  st = await paint();
  check(st.attr === 'pixel', 'pixel: data-font is pixel');
  check(/^"?VT323"?/.test(st.family), 'pixel: the chat text is in VT323 (' + st.family + ')');
  // the file is served behind the login and loaded when the text is drawn
  await p.waitForFunction(() => [...document.fonts].some(f => f.family.includes('VT323') && f.status === 'loaded'), null, { timeout: 10000 })
    .then(() => check(true, 'pixel: the font file is loaded'))
    .catch(() => check(false, 'pixel: the font file is not loaded'));
  check(Math.abs(st.size - defaultSize * 1.2) < 0.5, 'pixel: the size is raised a fifth (' + defaultSize + ' px -> ' + st.size + ' px)');
  check((await p.evaluate(() => localStorage.getItem('aicli-font'))) === 'pixel', 'the choice is remembered in the browser');

  await load();
  st = await paint();
  check(st.attr === 'pixel' && /VT323/.test(st.family), 'after a reload it is still pixel');

  if (process.env.AICLI_SHOT) {
    await p.screenshot({ path: process.env.AICLI_SHOT });
    console.log('shot ' + process.env.AICLI_SHOT);
  }

  await openMenu();
  await p.selectOption('#font', 'default');
  st = await paint();
  check(st.attr === null && !/VT323/.test(st.family), 'back to default: the look\'s font again');

  check(errors.length === 0, 'no page errors (' + JSON.stringify(errors) + ')');
  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
