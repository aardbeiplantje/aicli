// The speech model of the mic: with a recognizer that lists transcription models, the settings group offers them and the
// default (whisper-v3:turbo), keeps the choice for the account, and the account's next recording goes to the chosen model.
// The speech language (en by default) is the same kind of choice: a code such as nl is kept, and a recording goes in it.
// The check makes the project acme/speech (the page switches to it), sees the choices, picks parakeet-v3, reloads to see it
// kept, sends a silent recording (said to be nothing heard) and a sound one (the fake recognizer answers with the model's
// name: "fake words from parakeet-v3"), then takes the choice back to the default and sends one more.
// Needs a fresh fixture with the fake recognizer (fake-services.py serves it at 8783):
//   python3 tools/ui-check/fake-services.py 8780 8781 8782 8783 &
//   AICLI_CHECK_LLM=http://127.0.0.1:8780 AICLI_CHECK_ASR=http://127.0.0.1:8783/v1/audio/transcriptions \
//     AICLI_CHECK_STATE=$(mktemp -d) sh tools/ui-check/start-server.sh
//   AICLI_URL=... AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node tools/ui-check/speech.js
const fs = require('fs');
const { open, state } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
const speechFile = state + '/ai/locale/acme.speech.json';
const kept = () => (fs.existsSync(speechFile) ? JSON.parse(fs.readFileSync(speechFile, 'utf8')).model || '' : '');
// the speech language is one of the account's settings (locale/acme.json, with the units and the place)
const localeFile = state + '/ai/locale/acme.json';
const keptLang = () => (fs.existsSync(localeFile) ? JSON.parse(fs.readFileSync(localeFile, 'utf8')).speech_language || '' : '');

// a recording of one second, made in the page: a tone (speech-like) or silence, sent to /voice as the mic sends it
const sendRecording = (p, loud) => p.evaluate(async (loud) => {
  const n = 16000, buf = new ArrayBuffer(44 + n * 2), v = new DataView(buf);
  const str = (o, s) => { for (let i = 0; i < s.length; i++) { v.setUint8(o + i, s.charCodeAt(i)); } };
  str(0, 'RIFF'); v.setUint32(4, 36 + n * 2, true); str(8, 'WAVE'); str(12, 'fmt ');
  v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 1, true); v.setUint32(24, 16000, true);
  v.setUint32(28, 32000, true); v.setUint16(32, 2, true); v.setUint16(34, 16, true); str(36, 'data'); v.setUint32(40, n * 2, true);
  for (let i = 0; i < n; i++) { v.setInt16(44 + i * 2, loud ? Math.round(8000 * Math.sin(i / 10)) : 0, true); }
  const r = await fetch('/voice', { method: 'POST', headers: { 'Content-Type': 'audio/wav' }, body: new Blob([buf], { type: 'audio/wav' }) });
  return r.status;
}, loud);

(async () => {
  const { b, p, errors } = await open();
  if (!(await p.isVisible('#newproject'))) { await p.click('#menu-btn'); }

  await p.fill('#newproject', 'acme/speech');
  await p.click('#projcreate');
  await p.waitForFunction(() => !document.getElementById('speechrow').hidden, null, { timeout: 15000 });
  check(true, 'in the project of an account, the speech model is offered (the recognizer lists transcription models)');

  const opts = await p.$$eval('#speechmodel option', os => os.map(o => [o.value, o.textContent]));
  check(JSON.stringify(opts) === JSON.stringify([['', 'default: whisper-v3:turbo'], ['whisper-v3:turbo', 'whisper-v3:turbo'],
    ['parakeet-v3', 'parakeet-v3']]), 'the choices: the default, then the models that transcribe (the chat model is left out)');
  check(await p.inputValue('#speechmodel') === '', 'with no choice kept, the default is selected');

  await p.selectOption('#speechmodel', 'parakeet-v3');
  await p.waitForFunction(() => document.getElementById('speechnote').textContent.startsWith('saved'), null, { timeout: 5000 });
  check(kept() === 'parakeet-v3', 'the choice is saved for the account (acme.speech.json)');

  await p.reload();
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  await p.waitForFunction(() => document.getElementById('speechmodel').value === 'parakeet-v3', null, { timeout: 10000 });
  check(true, 'after a reload the choice is selected');
  check(await p.inputValue('#speechlang') === '' && await p.getAttribute('#speechlang', 'placeholder') === 'speech language, default: en',
    'the language: no choice kept, so the field is empty and its placeholder names the default, en');

  // a click on the mic and off again: nothing is said, and the recognizer is not asked for it
  const before = await p.$$eval('#log .user', els => els.length);
  check(await sendRecording(p, false) === 202, 'a silent recording is queued');
  await p.waitForFunction(() => document.getElementById('log').textContent.includes('nothing heard'), null, { timeout: 10000 });
  check((await p.$$eval('#log .user', els => els.length)) === before, 'a silent recording is said to be nothing heard, and no words come of it');

  // a sound one: the recognizer answers with the model it was asked for, and the language (en by default)
  check(await sendRecording(p, true) === 202, 'a sound recording is queued');
  await p.waitForFunction(() => document.getElementById('log').textContent.includes('fake words from parakeet-v3 in en'), null, { timeout: 15000 });
  check(true, 'the recording is recognized with the chosen model and the default language (fake words from parakeet-v3 in en)');

  // the language is one of the settings: a choice for the account, saved when it changes (Enter), and the next
  // recording is recognized in it (the field is in the menu)
  if (!(await p.isVisible('#speechlang'))) { await p.click('#menu-btn'); }
  await p.fill('#speechlang', 'NL');
  await p.press('#speechlang', 'Enter');
  await p.waitForFunction(() => document.getElementById('setnote').textContent.startsWith('saved'), null, { timeout: 5000 });
  check(keptLang() === 'nl', 'the language is saved with the settings, in lower case (nl)');
  check(await sendRecording(p, true) === 202, 'a sound recording in the chosen language is queued');
  await p.waitForFunction(() => document.getElementById('log').textContent.includes('fake words from parakeet-v3 in nl'), null, { timeout: 15000 });
  check(true, 'the recording is recognized in the chosen language (fake words from parakeet-v3 in nl)');

  // auto: no language is sent, and the recognizer detects it (the fake one says "in auto" then)
  await p.fill('#speechlang', 'auto');
  await p.press('#speechlang', 'Enter');
  await p.waitForFunction(() => document.getElementById('setnote').textContent.startsWith('saved'), null, { timeout: 5000 });
  check(keptLang() === 'auto', 'auto is a choice like a code, and kept');
  check(await sendRecording(p, true) === 202, 'a sound recording with auto is queued');
  await p.waitForFunction(() => document.getElementById('log').textContent.includes('fake words from parakeet-v3 in auto'), null, { timeout: 15000 });
  check(true, 'with auto, no language is sent and the recognizer detects it (fake words from parakeet-v3 in auto)');

  // the choices taken back: the default model and the default language, and the files keep nothing
  if (!(await p.isVisible('#speechmodel'))) { await p.click('#menu-btn'); }
  await p.selectOption('#speechmodel', '');
  await p.waitForFunction(() => document.getElementById('speechnote').textContent.startsWith('saved'), null, { timeout: 5000 });
  check(kept() === '', 'the default takes the choice back: nothing is kept');
  await p.fill('#speechlang', '');
  await p.press('#speechlang', 'Enter');
  await p.waitForFunction(() => document.getElementById('setnote').textContent.startsWith('saved'), null, { timeout: 5000 });
  check(keptLang() === '', 'an empty language takes its choice back: the default, en');
  check(await sendRecording(p, true) === 202, 'another sound recording is queued');
  await p.waitForFunction(() => document.getElementById('log').textContent.includes('fake words from whisper-v3:turbo in en'), null, { timeout: 15000 });
  check(true, 'with the defaults, the recording goes to whisper-v3:turbo in en');

  check(errors.filter(e => !/ERR_|NetworkError|Failed to fetch|Load failed|401/.test(e)).length === 0,
    'no page errors (' + JSON.stringify(errors) + ')');
  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
