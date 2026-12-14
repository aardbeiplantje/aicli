// The live mic of the web page, in headless Firefox. Firefox's fake microphone (a tone) feeds the page; the speech server is
// live-streams.pl (one word a piece), or the same with "no-streams" (the recording then goes whole, as WAV, when the mic stops).
// Live: the words come into the message box while the mic is on (the box is read-only then). The mic's own stop (a click)
// brings the last words, and the message is sent then, with no Enter. Enter on the box stops the mic the same way: the message
// goes once its last words are in, sent once. Legacy: no live stream, the box is not touched, the recording goes as WAV.
//   AICLI_LIVE_MODE=live|legacy|fileonly|livedown (default live; the server is started to match, see below):
//     live      AICLI_CHECK_ASR = the live speech server (live-streams.pl 8784)
//     legacy    AICLI_CHECK_ASR = the speech server with no live streams (live-streams.pl 8784 no-streams): 501 on open
//     fileonly  no AI_ASR_URL, AICLI_CHECK_FILE = the no-streams server: the mic has only the whole-recording route (503 on
//               open, no error in the chat, the recording goes as WAV)
//     livedown  AICLI_CHECK_ASR = a closed port, AICLI_CHECK_FILE = the no-streams server: the live open fails (said in the
//               chat), and the recording still goes as WAV
//   AICLI_URL, AICLI_TOKEN, AICLI_STATE (as common.js), AICLI_LIVE_LOG (the speech server's log, live mode)
//   AICLI_SIM_AUDIO=1: the page's audio graph is a stand-in (a 440 Hz tone, a block of 4096 frames at 48 kHz each 85 ms). The
//   Firefox of a container with no audio device never starts an AudioContext (resume() stays pending), so its
//   ScriptProcessor never fires. The microphone is still Firefox's fake device, and the page's own code runs unchanged.
//   NODE_PATH=<the node_modules with playwright> node live-mic.js
const fs = require('fs');
const { firefox } = require('playwright');
const { url, token } = require('./common');

const mode = process.env.AICLI_LIVE_MODE || 'live';
let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { if (await fn()) return true; await sleep(100); }
  return false;
}

(async () => {
  const b = await firefox.launch({ firefoxUserPrefs: {
    'media.navigator.streams.fake': true,            // a fake microphone: a tone
    'media.navigator.permission.disabled': true,     // no question about the microphone
  } });
  const p = await b.newPage({ viewport: { width: 900, height: 700 } });
  if (process.env.AICLI_SIM_AUDIO) {
    await p.addInitScript(() => {
      const RATE = 48000;
      class FakeNode { connect() {} disconnect() {} }
      class FakeContext {
        constructor() { this.state = 'running'; this.sampleRate = RATE; this.destination = new FakeNode(); }
        resume() { return Promise.resolve(); }
        close() { this.state = 'closed'; return Promise.resolve(); }
        createMediaStreamSource() { return new FakeNode(); }
        createScriptProcessor(size) {
          const proc = new FakeNode();
          let phase = 0;
          const timer = setInterval(() => {
            if (typeof proc.onaudioprocess !== 'function') return;
            const buf = new Float32Array(size);
            for (let i = 0; i < size; i++) buf[i] = 0.3 * Math.sin(2 * Math.PI * 440 * (phase + i) / RATE);
            phase += size;
            proc.onaudioprocess({ inputBuffer: { getChannelData: () => buf } });
          }, size / RATE * 1000);
          proc.disconnect = () => clearInterval(timer);
          return proc;
        }
      }
      window.AudioContext = FakeContext;
      window.webkitAudioContext = FakeContext;
    });
  }
  const errors = [];
  p.on('pageerror', e => errors.push('pageerror: ' + e.message));
  const posts = [];
  const messages = [];  // the bodies of the /message posts (the text the page sent)
  p.on('request', r => {
    if (r.method() !== 'POST') { return; }
    const path = new URL(r.url()).pathname;
    posts.push(path + ' ' + (r.headers()['content-type'] || ''));
    if (path === '/message') { messages.push(r.postData() || ''); }
  });
  // the live stream is a WebSocket (ui.pm's _ws_open): it is recorded as a request of its own
  p.on('websocket', ws => {
    if (new URL(ws.url()).pathname === '/voice/live') { posts.push('/voice/live websocket'); }
  });
  const count = prefix => posts.filter(x => x.startsWith(prefix)).length;

  await p.goto(url + '/?token=' + token);
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  await p.waitForFunction(() => !document.getElementById('mic').disabled, null, { timeout: 15000 });

  await p.fill('#text', 'note:');
  await p.click('#mic');
  check(await until(() => p.evaluate(() => document.getElementById('mic').classList.contains('rec'))), `${mode}: the mic is on`);

  if (mode === 'live') {
    check(await until(() => p.evaluate(() => document.getElementById('text').readOnly), 10000), 'live: the box is read-only while the mic is on');
    check(await until(() => p.evaluate(() => /\bw2\b/.test(document.getElementById('text').value)), 15000),
      'live: the words come into the box while the speaking goes on');
    const during = await p.inputValue('#text');
    check(/^note: w\d+( w\d+)*$/.test(during), `live: the box is the typed text and the words, none repeated (${during.slice(0, 40)})`);

    // the mic's own stop (a click on it): the last words come, and the message goes by itself, no Enter
    const before = count('/message');
    await p.click('#mic');
    check(await until(() => p.evaluate(() => !document.getElementById('text').readOnly), 20000),
      'live: the box is editable again once the last words are in');
    check(await until(() => count('/message') > before, 5000), 'live: the message is sent when the mic is off (no Enter)');
    check(await until(() => p.evaluate(() => document.getElementById('text').value === ''), 5000), 'live: the box is empty after the send');
    const sent = JSON.parse(messages[messages.length - 1] || '{}').text || '';
    check(/^note: w1( w\d+)+$/.test(sent), `live: the message is the whole speech (${sent.split(' ').length - 1} words)`);
    await sleep(1000);
    check(count('/message') === before + 1, 'live: the message is sent once');

    // a second recording, stopped by Enter: Enter on the box stops the mic, and the message goes once the last words are in
    // (the same as the mic's own stop: a send while the mic is on stops it, sendWhenDone in the page)
    const before2 = count('/message');
    await p.click('#mic');
    check(await until(() => p.evaluate(() => document.getElementById('mic').classList.contains('rec'))), 'live: the second recording is on');
    check(await until(() => p.evaluate(() => /\bw2\b/.test(document.getElementById('text').value)), 15000),
      'live: its words come into the box');
    await p.focus('#text');
    await p.keyboard.press('Enter');
    check(await until(() => p.evaluate(() => !document.getElementById('mic').classList.contains('rec')), 5000),
      'live: Enter stops the mic');
    check(await until(() => count('/message') > before2, 20000), 'live: the message goes once the last words are in (Enter)');
    await sleep(1000);
    check(count('/message') === before2 + 1, 'live: and it is sent once');
    check(messages.length && /^w1( w\d+)+$/.test(JSON.parse(messages[messages.length - 1]).text || ''),
      'live: its text is the second recording\'s words');
    check(await until(() => p.evaluate(() => document.getElementById('text').value === ''), 5000), 'live: the box is empty after that send');

    // an empty box: Enter sends nothing
    await p.focus('#text');
    await p.keyboard.press('Enter');
    await sleep(400);
    check(count('/message') === before2 + 1, 'live: Enter on an empty box sends nothing');

    const log = process.env.AICLI_LIVE_LOG;
    if (log) {
      const lines = fs.readFileSync(log, 'utf8').split('\n');
      check(lines.filter(l => l.startsWith('push ')).length >= 2, 'live: the speech server got the audio in pieces');
      check(lines.includes('deleted'), 'live: the stream is closed on the speech server');
    }
  } else {
    // no live stream: the page records as before, and the box stays as it was
    check(await until(() => count('/voice/live') > 0), 'legacy: the page asked for a live stream first');
    await sleep(1500);
    check((await p.inputValue('#text')) === 'note:', 'legacy: the box is not touched while the mic is on');
    check(!(await p.evaluate(() => document.getElementById('text').readOnly)), 'legacy: the box is not read-only');
    await p.click('#mic');
    check(await until(() => posts.some(x => x.startsWith('/voice ') && x.endsWith('audio/wav'))),
      'legacy: the recording is sent as WAV when the mic stops');
    check((await p.inputValue('#text')) === 'note:', 'legacy: the box keeps what it had');
    // the chat's errors about the live stream: none when the server has no live stream (501) or AI_ASR_URL is not set (503),
    // the failed open is said when AI_ASR_URL is set and does not answer (fileonly and legacy: none; livedown: said)
    const liveErrors = await p.evaluate(() => [...document.querySelectorAll('.msg.error')].map(d => d.textContent)
      .filter(t => t.startsWith('live speech:')));
    if (mode === 'livedown') {
      check(liveErrors.length > 0, `livedown: the failed live stream is said in the chat (${(liveErrors[0] || '').slice(0, 60)})`);
    } else {
      check(liveErrors.length === 0, `${mode}: no live stream error in the chat${liveErrors.length ? ': ' + liveErrors[0] : ''}`);
    }
  }

  check(errors.length === 0, 'no page errors' + (errors.length ? ': ' + errors.join('; ') : ''));
  console.log(failed ? `${failed} failed` : 'all checks passed');
  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.error('FAIL', e.stack || e.message); process.exit(1); });
