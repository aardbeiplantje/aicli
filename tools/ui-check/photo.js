// The camera button: a photo is drawn again before it is uploaded (upright, at most 3072 pixels on its longer side, a JPEG without its
// location). The check sends a 4000 x 3000 PNG of about 36 MB (above the old 25 MB limit, below the new 64 MB) through the camera
// input: its chip is the JPEG, the folder has a JPEG of 3072 x 2304, and the next message names it.
// Needs a fresh start-server.sh fixture (the session s1 runs in the root, as the local operator; see upload.js):
//   AICLI_URL=http://127.0.0.1:8770 AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node photo.js
const fs = require('fs');
const path = require('path');
const zlib = require('zlib');
const { open, state, chatFile } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };

// a PNG of w x h pixels of noise: the rows are a filter byte and the pixels
function bigPng(w, h) {
  const stride = 1 + w * 3;
  const raw = require('crypto').randomBytes(stride * h); // noise, so that the file is as big as a photo's
  for (let y = 0; y < h; y++) raw[y * stride] = 0; // no filter
  const chunk = (type, data) => {
    const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
    const td = Buffer.concat([Buffer.from(type), data]);
    const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(td));
    return Buffer.concat([len, td, crc]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 2; // 8 bits, RGB
  return Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), chunk('IHDR', ihdr),
    chunk('IDAT', zlib.deflateSync(raw, { level: 1 })), chunk('IEND', Buffer.alloc(0))]);
}
function crc32(buf) {
  let crc = 0xffffffff;
  for (const byte of buf) {
    let c = (crc ^ byte) & 0xff;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    crc = (crc >>> 8) ^ c;
  }
  return (crc ^ 0xffffffff) >>> 0;
}
// the size of a JPEG: its first frame header (SOF0, SOF1 or SOF2)
function jpegSize(buf) {
  for (let i = 2; i < buf.length - 9; i++) {
    if (buf[i] === 0xff && (buf[i + 1] === 0xc0 || buf[i + 1] === 0xc1 || buf[i + 1] === 0xc2)) {
      return { h: buf.readUInt16BE(i + 5), w: buf.readUInt16BE(i + 7) };
    }
  }
  return null;
}

(async () => {
  const photo = bigPng(4000, 3000);
  if (process.env.PHOTO_OUT) fs.writeFileSync(process.env.PHOTO_OUT, photo); // (to look at the file with other tools)
  check(photo.length > 25 * 1024 * 1024, 'the test photo is bigger than the old limit (' + (photo.length / 1048576).toFixed(1) + ' MB)');
  const { b, p, errors } = await open();
  await p.setInputFiles('#camera', [{ name: 'photo.png', mimeType: 'image/png', buffer: photo }]);
  // the chip shows the path the server gave the file (photo.jpg, or photo-2.jpg when the folder has one of that name)
  await p.waitForFunction(() => [...document.querySelectorAll('#chips .chip a')].some(a => /^uploads\/photo(-\d+)?\.jpg$/.test(a.textContent)),
    null, { timeout: 60000 });
  const shown = await p.$eval('#chips .chip a', a => a.textContent);
  check(/^uploads\/photo(-\d+)?\.jpg$/.test(shown), 'the photo is a chip named ' + shown + ' (drawn again as a JPEG)');

  const file = path.join(state, 'root', shown);
  check(fs.existsSync(file), 'the folder has the JPEG');
  const size = fs.existsSync(file) ? jpegSize(fs.readFileSync(file)) : null;
  check(size && size.w === 3072 && size.h === 2304, 'it is 3072 x 2304 (' + JSON.stringify(size) + ')');
  // (the photo is noise, the worst case for a JPEG: a real photo comes out far smaller)
  check(fs.existsSync(file) && fs.statSync(file).size < photo.length, 'and smaller than the photo was (' + (fs.statSync(file).size / 1048576).toFixed(1) + ' MB)');

  await p.fill('#text', 'what is in the photo?');
  await p.click('#send');
  await p.waitForFunction(() => document.querySelectorAll('#chips .chip').length === 0, null, { timeout: 15000 });
  for (let i = 0; i < 50 && !chatFile('s1').includes('Uploaded: ' + shown); i++) await new Promise(r => setTimeout(r, 200));
  check(chatFile('s1').includes('Uploaded: ' + shown), 'the next message names it');

  // the picture is in the chat for the user, live and after a reload; the note says that the model can not look at it
  await p.waitForFunction(() => document.querySelectorAll('#log .msg.file img').length >= 1, null, { timeout: 30000 });
  check(true, 'the picture is shown in the chat, live');
  const notes = await p.$$eval('#log .msg.note', ns => ns.map(n => n.textContent));
  check(notes.some(t => /can not look at pictures/.test(t) || /looks at the picture/.test(t)),
    'the page says which model looks at it, or that none can (' + JSON.stringify(notes) + ')');
  await p.reload();
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });
  await p.waitForFunction(() => document.querySelectorAll('#log .msg.file img').length >= 1, null, { timeout: 30000 });
  check(true, 'after a reload the picture is still in the chat');

  check(errors.length === 0, 'the page has no errors' + (errors.length ? ': ' + errors.join(' | ') : ''));
  await b.close();
  console.log(failed ? failed + ' check(s) failed' : 'all checks passed');
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAIL ' + e.message); process.exit(1); });
