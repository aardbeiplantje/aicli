// "use my position" on the settings group: the browser's position (here a fixed one from Playwright's geolocation)
// is sent to the server and kept for the account, the page shows it, a reload still shows it, and the account's
// file has it. The fix is not in the chat or the prompt. Needs a fresh fixture (start-server.sh: the account acme).
//   AICLI_URL=... AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node posit.js
const fs = require('fs');
const { firefox } = require('playwright');
const { url, token, state } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };

(async () => {
  const b = await firefox.launch();
  const ctx = await b.newContext({
    viewport: { width: 900, height: 700 },
    geolocation: { latitude: 52.090712, longitude: 5.12145, accuracy: 15 },
    permissions: ['geolocation'],
  });
  const p = await ctx.newPage();
  const errors = [];
  p.on('pageerror', e => errors.push('pageerror: ' + e.message));
  p.on('console', m => { if (m.type() === 'error') errors.push('console.error: ' + m.text()); });
  await p.goto(url + '/?token=' + token);
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });

  // a project of the account acme: the settings are on for its session
  if (!(await p.isVisible('#newproject'))) { await p.click('#menu-btn'); }
  await p.fill('#newproject', 'acme/posit');
  await p.click('#projcreate');
  await p.waitForFunction(() => !document.getElementById('setpos').disabled, null, { timeout: 15000 });
  check((await p.textContent('#posnote')) === 'no device position', 'before: no device position is shown');

  await p.click('#setpos');
  await p.waitForFunction(() => document.getElementById('posnote').textContent.startsWith('device position:'), null, { timeout: 20000 });
  const shown = await p.textContent('#posnote');
  check(shown.includes('52.090712, 5.121450') && shown.includes('just now'), 'the position is shown: ' + shown);
  await p.waitForFunction(() => !document.getElementById('setpos').disabled, null, { timeout: 5000 });
  check(true, 'the button is back');

  const kept = JSON.parse(fs.readFileSync(state + '/ai/locale/acme.position.json', 'utf8'));
  check(kept.lat === '52.090712' && kept.lon === '5.121450' && kept.accuracy === 15,
    'kept for the account acme (the file of the position, not the settings)');
  check(!fs.existsSync(state + '/ai/locale/acme.json') || !JSON.parse(fs.readFileSync(state + '/ai/locale/acme.json', 'utf8')).lat,
    'the settings\' place is not changed by it');

  await p.reload();
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  await p.waitForFunction(() => document.getElementById('posnote').textContent.startsWith('device position:'), null, { timeout: 15000 });
  check((await p.textContent('#posnote')).includes('52.090712'), 'after a reload the position is still shown');

  check(errors.length === 0, 'no page errors (' + JSON.stringify(errors) + ')');
  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
