// The project and session selects show a project by its name, not by account/project: the account
// is an ID the user does not need to see. Two projects of one name in different accounts are shown
// in full, so they can be told apart. Needs a fresh fixture: it makes acme/lab and other/lab.
const { open } = require('./common');

(async () => {
  const { b, p, errors } = await open();
  let failed = 0;
  const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
  const make = name => p.evaluate(async n => (await fetch('/project/new', {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ name: n }) })).ok, name);
  const options = sel => p.evaluate(s => [...document.getElementById(s).options].map(o => ({ value: o.value, text: o.textContent })), sel);
  const waitFor = value => p.waitForFunction(v => [...document.getElementById('project').options].some(o => o.value === v), value, { timeout: 10000 });

  check(await make('acme/lab'), 'a project acme/lab is made');
  await waitFor('acme/lab');
  let proj = await options('project');
  let sess = await options('session');
  check(proj.some(o => o.value === 'acme/lab' && o.text === 'lab'), 'the project select shows its name: lab');
  check(sess.some(o => o.text.startsWith('[lab] ')), 'the session select shows [lab]');
  // the text the user reads (the values keep account/project: the page switches by them)
  check(![...proj, ...sess].some(o => o.text.includes('acme')), 'no account name in the text of the project or the session select');

  check(await make('other/lab'), 'a project other/lab is made');
  await waitFor('other/lab');
  proj = await options('project');
  check(proj.some(o => o.value === 'acme/lab' && o.text === 'acme/lab') && proj.some(o => o.value === 'other/lab' && o.text === 'other/lab'),
    'the same name in two accounts: both shown in full');
  check(errors.length === 0, 'no page errors' + (errors.length ? ' (' + errors.join('; ') + ')' : ''));

  await b.close();
  console.log(failed ? failed + ' check(s) failed' : 'all checks passed');
  process.exit(failed ? 1 : 0);
})().catch(e => { console.error('FAILED', e.message); process.exit(1); });
