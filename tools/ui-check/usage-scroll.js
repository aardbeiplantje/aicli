// The chat's end stays at the end when the chat grows with no text to follow: the usage line of an answer comes in after
// its last text, and the window can change its height. A desktop and a phone-sized view: eight exchanges, then the page is
// read with no scrolling by the check. The last line must be above the message box and the page at its end. Then the
// window gets shorter and taller, and the end is kept again. Then a question the model answers late: its waiting line
// must be above the box too.
//   AICLI_URL=... AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node usage-scroll.js
// Needs the fake services (fake-services.py) and a server started with AICLI_CHECK_LLM (see start-server.sh).
const { firefox } = require('playwright');
const { url, token } = require('./common');

let failed = 0;
const check = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed++; };

// the last line of the chat (its usage line when it has one) and the box's top edge, and whether the page is at its end
const state = p => p.evaluate(() => {
  const tags = document.querySelectorAll('#log .tag');
  const last = tags[tags.length - 1];
  const t = last ? last.getBoundingClientRect().bottom : null;
  const f = document.getElementById('form').getBoundingClientRect().top;
  const atMax = Math.abs(Math.round(window.scrollY) + window.innerHeight - document.documentElement.scrollHeight) <= 1;
  return { lineBottom: t, formTop: f, atMax, scrollY: Math.round(window.scrollY), max: document.documentElement.scrollHeight - window.innerHeight };
});

async function run(b, name, viewport) {
  const ctx = await b.newContext({ viewport, deviceScaleFactor: 1 });
  const p = await ctx.newPage();
  const errors = [];
  p.on('pageerror', e => errors.push('pageerror: ' + e.message));
  await p.goto(url + '/?token=' + token);
  await p.waitForFunction(() => document.getElementById('status').textContent.startsWith('session'), null, { timeout: 15000 });

  // a new session, eight exchanges; nothing scrolls the page after the last one but the page itself
  await p.click('#menu-btn');
  await p.click('#newsessionbtn');
  await p.waitForFunction(() => document.querySelectorAll('#log .user, #log .answer').length === 0, null, { timeout: 15000 });
  await p.click('#menu-btn');
  await p.waitForTimeout(300);
  for (let k = 1; k <= 8; k++) {
    const before = await p.evaluate(() => document.querySelectorAll('#log .answer').length);
    await p.fill('#text', 'describe ' + k);
    await p.click('#send');
    await p.waitForFunction(n => document.querySelectorAll('#log .answer').length > n, before, { timeout: 15000 });
    await p.waitForFunction(() => document.getElementById('send').disabled === false, null, { timeout: 15000 });
  }
  await p.waitForTimeout(600);

  const end = await state(p);
  check(end.lineBottom !== null && end.lineBottom <= end.formTop + 1 && end.atMax,
    `${name}: after the last answer the usage line is above the box and the page is at its end (line bottom ${Math.round(end.lineBottom)}, box top ${Math.round(end.formTop)}, scroll ${end.scrollY}/${end.max})`);

  // the window changes its height (a shorter one, then a taller one): the end is kept
  const h = viewport.height;
  await p.setViewportSize({ width: viewport.width, height: h - 100 });
  await p.waitForTimeout(400);
  const shorter = await state(p);
  check(shorter.lineBottom <= shorter.formTop + 1 && shorter.atMax,
    `${name}: window ${h - 100} px high: the end is kept (line bottom ${Math.round(shorter.lineBottom)}, box top ${Math.round(shorter.formTop)})`);
  await p.setViewportSize({ width: viewport.width, height: h + 100 });
  await p.waitForTimeout(400);
  const taller = await state(p);
  check(taller.lineBottom <= taller.formTop + 1 && taller.atMax,
    `${name}: window ${h + 100} px high: the end is kept (line bottom ${Math.round(taller.lineBottom)}, box top ${Math.round(taller.formTop)})`);

  // a reader who scrolled up keeps the place: the chat does not jump to its end
  await p.evaluate(() => window.scrollTo(0, 0));
  await p.waitForTimeout(200);
  await p.setViewportSize({ width: viewport.width, height: h });
  await p.waitForTimeout(400);
  const up = await state(p);
  check(up.scrollY < 20, `${name}: a reader at the top stays there when the window changes (scroll ${up.scrollY})`);

  // a question the model answers late: the waiting line comes in after the question, below the chat, and must be above
  // the box too. The reader is at the top here: the question goes to the end, and the line with it
  await p.fill('#text', 'slow late please');
  await p.click('#send');
  await p.waitForFunction(() => !document.getElementById('wait').hidden, null, { timeout: 15000 });
  await p.waitForTimeout(400);
  const waiting = await p.evaluate(() => ({
    waitBottom: document.getElementById('wait').getBoundingClientRect().bottom,
    formTop: document.getElementById('form').getBoundingClientRect().top,
    atMax: Math.abs(Math.round(window.scrollY) + window.innerHeight - document.documentElement.scrollHeight) <= 1,
  }));
  check(waiting.waitBottom <= waiting.formTop + 1 && waiting.atMax,
    `${name}: a question the model waits for: the waiting line is above the box and the page is at its end (line bottom ${Math.round(waiting.waitBottom)}, box top ${Math.round(waiting.formTop)})`);
  await p.click('#abort');
  await p.waitForFunction(() => document.getElementById('abort').disabled, null, { timeout: 15000 });

  check(errors.length === 0, `${name}: no page errors (${JSON.stringify(errors)})`);
  await ctx.close();
}

(async () => {
  const b = await firefox.launch();
  await run(b, 'desktop', { width: 1280, height: 800 });
  await run(b, 'phone', { width: 390, height: 844 });
  await b.close();
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAILED', e.message); process.exit(1); });
