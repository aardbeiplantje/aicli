// The settings group of the menu: the units and the place of an account. The check makes a project
// acme/settings (the page switches to its session, so the settings are on), keeps Fahrenheit, imperial,
// a city and a place (each saved when it changes: there is no save button), reloads the page to see them,
// refuses a bad city, and makes a new session of the project: its system prompt has the line. Needs a fresh fixture (start-server.sh: the account acme).
//   AICLI_URL=... AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node settings.js
const fs = require('fs');
const { open, sessions, state } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
const sleep = ms => new Promise(r => setTimeout(r, ms));
const chatOf = name => fs.readFileSync(state + '/ai/sessions/' + name + '/chat', 'utf8');
const keptNow = () => { try { return JSON.parse(fs.readFileSync(state + '/ai/locale/acme.json', 'utf8')); } catch (e) { return {}; } };
const systemOf = name => chatOf(name).split('\n').filter(Boolean).map(l => JSON.parse(l)).find(m => m.role === 'system').content;

(async () => {
  const { b, p, errors } = await open();
  // what does a change of a field (act), and the answer of the save it starts
  const saved = async act => {
    await Promise.all([p.waitForResponse(r => r.url().endsWith('/settings') && r.request().method() === 'POST', { timeout: 5000 }), act()]);
    await sleep(100);
  };
  const note = () => p.textContent('#setnote');
  if (!(await p.isVisible('#newproject'))) { await p.click('#menu-btn'); }

  await p.fill('#newproject', 'acme/settings');
  await p.click('#projcreate');
  await p.waitForFunction(() => !document.getElementById('city').disabled, null, { timeout: 15000 });
  check(true, 'in the project of an account, the settings are on');
  check(await p.inputValue('#tempunit') === 'celsius' && await p.inputValue('#measures') === 'metric',
    'the defaults: Celsius, metric');

  // each field is saved when it changes: a select at once, a text field when it is left or Enter is pressed. A save is
  // waited for by its answer, so the notes of two saves do not race
  await saved(() => p.selectOption('#tempunit', 'fahrenheit'));
  check(keptNow().temperature === 'fahrenheit' && (await note()).startsWith('saved'), 'a select is saved when it changes, with no save button');
  await p.fill('#timezone', 'Europe/Amsterdam');
  await saved(() => p.press('#timezone', 'Enter'));
  await p.fill('#city', 'Utrecht');
  await saved(() => p.press('#city', 'Enter'));
  check(keptNow().timezone === 'Europe/Amsterdam' && keptNow().city === 'Utrecht', 'a text field is saved at Enter');
  await p.fill('#lat', '52.0907');
  await p.press('#lat', 'Enter');
  await p.waitForFunction(() => document.getElementById('setnote').textContent.startsWith('latitude and longitude go together'), null, { timeout: 5000 });
  check(keptNow().lat === '', 'a latitude with no longitude is not saved, and the note says why');
  await saved(() => p.selectOption('#measures', 'imperial'));
  check(keptNow().measures === 'imperial' && await p.inputValue('#lat') === '52.0907',
    'another field saved meanwhile: the latitude that is not saved yet stays in its field');
  await p.fill('#lon', '5.1214');
  await saved(() => p.press('#lon', 'Enter'));
  const kept = keptNow();
  check(kept.temperature === 'fahrenheit' && kept.measures === 'imperial' && kept.city === 'Utrecht' && kept.lat === '52.0907'
    && kept.lon === '5.1214' && kept.timezone === 'Europe/Amsterdam', 'each change saved, and kept for the account acme (with its time zone)');

  await p.reload();
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  await p.waitForFunction(() => document.getElementById('city').value === 'Utrecht', null, { timeout: 10000 });
  check(await p.inputValue('#tempunit') === 'fahrenheit' && await p.inputValue('#lon') === '5.1214'
    && await p.inputValue('#timezone') === 'Europe/Amsterdam', 'after a reload the values are shown');

  // the look-up: AI_GEO_URL names a closed port here, so the page says the service did not answer, and keeps the fields
  if (!(await p.isVisible('#city'))) { await p.click('#menu-btn'); }
  await p.fill('#city', 'Utrecht');
  await p.click('#setlocate');
  await p.waitForFunction(() => document.getElementById('setnote').textContent.startsWith('the place service'), null, { timeout: 15000 });
  check(await p.inputValue('#lat') === '52.0907' && await p.isEnabled('#setlocate'),
    'look up: no answer from the geocoder is said, the position is kept, the button is back');

  // a time zone the machine does not know: refused, the note says why, nothing is kept
  await p.fill('#timezone', 'Mars/Olympus');
  await p.press('#timezone', 'Enter');
  await p.waitForFunction(() => document.getElementById('setnote').textContent.startsWith('timezone:'), null, { timeout: 5000 });
  check(keptNow().timezone === 'Europe/Amsterdam', 'a time zone the machine does not know is refused and not kept');
  check(await p.inputValue('#timezone') === 'Mars/Olympus', 'the field keeps what was typed');
  await p.fill('#timezone', 'Europe/Amsterdam');
  await saved(() => p.press('#timezone', 'Enter'));

  // a city with marks outside the list: refused, the note says why, nothing is kept
  if (!(await p.isVisible('#city'))) { await p.click('#menu-btn'); }
  await p.fill('#city', 'Utrecht<b>');
  await p.press('#city', 'Enter');
  await p.waitForFunction(() => document.getElementById('setnote').textContent.startsWith('city:'), null, { timeout: 5000 });
  check(keptNow().city === 'Utrecht', 'a bad city is refused and not kept');
  await p.fill('#city', 'Utrecht');
  await saved(() => p.press('#city', 'Enter'));

  // a new session of the project takes the settings into its prompt
  await p.fill('#newsession', 'loc-check');
  await p.click('#newsessionbtn');
  for (let t = 0; t < 40 && !sessions().includes('loc-check'); t++) { await sleep(250); }
  check(sessions().includes('loc-check'), 'a new session is made in the project');
  const line = "The user's locale: Fahrenheit temperatures, imperial measures, time zone Europe/Amsterdam. Location: Utrecht, lat 52.0907, lon 5.1214.\n";
  check(systemOf('loc-check').endsWith(line), 'its system prompt ends with the locale line');
  check(!/Current date/.test(systemOf('loc-check')), 'and the prompt has no date');

  check(errors.length === 0, 'no page errors (' + JSON.stringify(errors) + ')');
  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
