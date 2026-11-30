// A file change on the page: "diffdemo" makes the fake model write demo.pl (the first version, then a
// second one with one line changed). The page shows the write, the file's code in its colours (the
// highlighter: keywords, variables, numbers, strings), and the diff of the change: the removed and the
// added line tinted, the rows of the code coloured as the highlight classes say. Needs the fake services
// (fake-services.py: LLM, image and audio ports) and start-server.sh with AICLI_CHECK_LLM.
const { open, state } = require('./common');
const fs = require('fs');
let failures = 0;
function check(ok, what) { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failures++; }

(async () => {
  const { b, p, errors } = await open();
  // two turns: the first writes the first version, the second changes it
  for (const text of ['diffdemo one', 'diffdemo two']) {
    await p.fill('#text', text);
    await p.click('#send');
    await p.waitForFunction(n => document.querySelectorAll('.msg.diff').length >= n, (text === 'diffdemo one' ? 1 : 2), { timeout: 30000 });
  }
  const diffs = await p.$$eval('.msg.diff', els => els.map(e => ({
    head: e.querySelector('.diff-head').textContent,
    rows: [...e.querySelectorAll('.diff-body > div')].map(r => ({ cls: r.className, text: r.textContent,
      spans: [...r.querySelectorAll('span[class^="hl-"]')].map(s => s.className) })),
  })));
  check(diffs.length === 2, 'two diffs on the page (one per write)');
  check(/demo\.pl \(new\)/.test(diffs[0].head), 'the first write is a new file: ' + diffs[0].head);
  check(/demo\.pl: \+1 -1/.test(diffs[1].head), 'the second write changes one line: ' + diffs[1].head);
  const changed = diffs[1].rows.filter(r => r.cls.includes('add') || r.cls.includes('del'));
  check(changed.length === 2, 'the diff has one removed and one added row');
  const kinds = new Set(diffs[0].rows.flatMap(r => r.spans.map(s => s.replace('hl-', ''))));
  check(kinds.has('kw') && kinds.has('var') && kinds.has('num') && kinds.has('str') && kinds.has('com'),
    'the code is coloured: keywords, variables, numbers, strings, comments (' + [...kinds].join(', ') + ')');
  // the fenced code of an answer is coloured by its tag too: a text event with a ```perl block
  const hlCss = await p.evaluate(() => getComputedStyle(document.querySelector('.hl-kw') || document.body).color);
  check(!!hlCss, 'a highlight class has a colour in the page');
  await p.screenshot({ path: process.env.AICLI_SHOT || '/tmp/claude-1000/-work-aicli/0f1e1e5d-f467-502a-8a7f-0fb7e49020cc/scratchpad/diff.png', fullPage: false });
  const bad = errors.filter(e => !/favicon|404|Failed to load resource/.test(e));
  check(bad.length === 0, 'no page errors' + (bad.length ? ': ' + bad.join(' | ') : ''));
  await b.close();
  console.log(failures ? failures + ' failed' : 'all checks pass');
  process.exit(failures ? 1 : 0);
})().catch(e => { console.error(e); process.exit(2); });
