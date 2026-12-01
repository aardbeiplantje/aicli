// A picture the user uploads, with a message: the chat's model sees no pictures, the server lists a vision model (fake-vision),
// so that model answers the picture for this turn, the page says so in a note, and the chat stays on its own model. The fake model
// answers with the number of pictures it got and the model that got them ("describe" in the message). The next message goes to
// the chat's model, and that model is told the picture's name only.
// Needs the fake services (their model list has fake-model and fake-vision) and a fresh start-server.sh fixture:
//   python3 tools/ui-check/fake-services.py 8790 8791 &
//   AICLI_CHECK_PORT=8772 AICLI_CHECK_LLM=http://127.0.0.1:8790/v1 AICLI_CHECK_IMAGE=http://127.0.0.1:8791/rocm sh tools/ui-check/start-server.sh
//   (before start-server.sh: mkdir -p <state>/ai/sessions/s1 && echo fake-model > <state>/ai/sessions/s1/model: the chat's own model)
//   AICLI_URL=http://127.0.0.1:8772 AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node vision.js
const fs = require('fs');
const path = require('path');
const { open, state, chatFile } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };
// a small PNG (one pixel): the server reads its type from its signature
const PNG = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==', 'base64');

(async () => {
  const { b, p, errors } = await open();
  await p.setInputFiles('#file', [{ name: 'cat.png', mimeType: 'image/png', buffer: PNG }]);
  await p.waitForFunction(() => document.querySelectorAll('#chips .chip a').length === 1, null, { timeout: 15000 });
  await p.fill('#text', 'describe the picture');
  await p.click('#send');
  await p.waitForFunction(() => document.querySelectorAll('#log .msg.note').length >= 1, null, { timeout: 30000 });
  const note = await p.$eval('#log .msg.note', n => n.textContent);
  check(/fake-vision looks at the picture/.test(note), 'the page says which model looks at the picture (' + note + ')');
  await p.waitForFunction(() => /answered by/.test(document.getElementById('log').textContent), null, { timeout: 30000 });
  const answer = await p.$eval('#log', l => l.textContent);
  check(/I see 1 picture\(s\), answered by fake-vision/.test(answer), 'the vision model got the picture with the message');
  const status = await p.textContent('#status');
  check(!/fake-vision/.test(status), 'the chat stays on its own model (status: ' + status.slice(0, 80) + ')');

  // the next message goes to the chat's model: its name in place of the picture
  await p.fill('#text', 'describe it again');
  await p.click('#send');
  await p.waitForFunction(() => /answered by/.test(document.getElementById('log').textContent.split('describe it again').pop()),
    null, { timeout: 30000 });
  const after = await p.$eval('#log', l => l.textContent);
  check(/I see 0 picture\(s\), answered by fake-model/.test(after), 'the next message: the chat model gets no picture');

  check(errors.length === 0, 'the page has no errors' + (errors.length ? ': ' + errors.join(' | ') : ''));
  await b.close();
  console.log(failed ? failed + ' check(s) failed' : 'all checks passed');
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAIL ' + e.message); process.exit(1); });
