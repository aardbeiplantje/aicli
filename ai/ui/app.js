// the script of the page (index.html), after highlight.js
(function () {
  "use strict";
  var log = document.getElementById("log");
  var restartable = false; // the last request of the session failed: the last exchange offers a restart
  // the end of the chat: where the page goes when something comes in. While the history is built off the
  // page nothing scrolls; stick says whether the reader is at the end (the scroll events keep it up to date).
  var building = false;
  var stick = true;
  // the browser must not put back the scroll position of a reload: some browsers do it at the load event, which can come
  // after the chat is drawn (and the page scrolled to its end), and that put the page back to the top
  if (window.history && "scrollRestoration" in window.history) { window.history.scrollRestoration = "manual"; }
  function atEnd() { return window.innerHeight + window.scrollY >= document.documentElement.scrollHeight - 40; }
  // the page follows what comes in while the reader is at the end (stick), and never pulls a reader back: not one that
  // scrolled up, by however little, and not while a finger is on the screen. force: a chat that was drawn anew
  var lastY = 0, touching = false, wheeled = -1e9;
  function scrollEnd(force) {
    if (building || (force !== true && (!stick || touching || performance.now() - wheeled < 400))) { return; }
    if (force === true) { stick = true; }
    window.scrollTo(0, document.documentElement.scrollHeight);
    lastY = window.scrollY;
  }
  // up is the reader's doing (a page that got shorter leaves its reader at the end); down to the end follows again. Text that
  // came in since the last scroll does not count as scrolling up
  window.addEventListener("scroll", function () {
    var y = window.scrollY, left = document.documentElement.scrollHeight - window.innerHeight - y;
    if (y < lastY && left > 2) { stick = false; }
    else if (y > lastY && atEnd()) { stick = true; }
    lastY = y;
  });
  // the wheel turns before its scroll is seen: the page waits for that, else a drawing in between takes the reader to the end
  window.addEventListener("wheel", function (ev) { if (ev.deltaY < 0) { wheeled = performance.now(); } }, { passive: true });
  window.addEventListener("touchstart", function () { touching = true; }, { passive: true });
  function touchOver(ev) { touching = !!(ev.touches && ev.touches.length); }
  window.addEventListener("touchend", touchOver, { passive: true });
  window.addEventListener("touchcancel", touchOver, { passive: true });
  // the text that streams in is drawn a few times a second, not at each piece: a drawing takes the whole text, so a long
  // thinking drawn at each word stops a phone. The pause grows with what a drawing takes. Every other event draws what waits first
  var drawWaits = null, drawTimer = null, drawPause = 80;
  function drawSoon(fn) {
    if (drawWaits && drawWaits !== fn) { flushDraw(); }
    drawWaits = fn;
    if (!drawTimer) { drawTimer = setTimeout(flushDraw, drawPause); }
  }
  function flushDraw() {
    clearTimeout(drawTimer); drawTimer = null;
    var fn = drawWaits; drawWaits = null;
    if (!fn) { return; }
    var t0 = performance.now();
    fn();
    drawPause = Math.min(2000, Math.max(80, 5 * (performance.now() - t0)));
  }
  // the window can change its height with no text to follow: a reader at the end stays at the end (stick is kept by the
  // scroll events; one that scrolled up keeps the place)
  window.addEventListener("resize", function () { if (stick) { scrollEnd(); } });
  var status = document.getElementById("status");
  var model = document.getElementById("model");
  var thinking = document.getElementById("thinking");
  var session = document.getElementById("session");
  var project = document.getElementById("project");
  var agentlist = document.getElementById("agentlist");
  var machinelist = document.getElementById("machinelist");
  var agentnote = document.getElementById("agentnote");
  var agentenroll = document.getElementById("agentenroll");
  var agenttoken = document.getElementById("agenttoken");
  var form = document.getElementById("form");
  var text = document.getElementById("text");
  var send = document.getElementById("send");
  var abort = document.getElementById("abort");
  var look = document.getElementById("look");
  var mic = document.getElementById("mic");
  var rec = null; // the recording in progress: {stream, ctx, src, proc, chunks}
  var liveCur = null; // the live speech session on, or still giving its last words (see startRec)
  var micSending = false; // true while the mic sends an utterance (sendUtter): the submit takes it with the mic on
  var micAgain = false;   // the mic was pressed while the last words of the recording before were still coming (see liveEnd)
  var current = null;  // the element the answer streams into

  // the look is a per-browser choice, remembered when the browser allows it
  function setLook(name) {
    if (name !== "cards") { name = "simple"; }
    document.documentElement.setAttribute("data-look", name);
    look.value = name;
    try { localStorage.setItem("aicli-look", name); } catch (e) { /* no storage: the default */ }
  }
  var saved = null;
  try { saved = localStorage.getItem("aicli-look"); } catch (e) { /* no storage */ }
  setLook(saved || "simple");
  look.addEventListener("change", function () { setLook(look.value); });

  // the theme: the system's by default; a name of the list when chosen
  // (remembered). The model may pick one too, then it is not remembered.
  var THEMES = ["system", "light", "dark", "amber", "matrix", "solarized", "paper", "neon", "msx"];
  var theme = document.getElementById("theme");
  function setTheme(name, remember) {
    if (THEMES.indexOf(name) < 0) { name = "system"; }
    if (name === "system") { document.documentElement.removeAttribute("data-theme"); }
    else { document.documentElement.setAttribute("data-theme", name); }
    theme.value = name;
    if (remember === false) { return; }
    try { localStorage.setItem("aicli-theme", name); } catch (e) { /* no storage: the system's */ }
  }
  var savedTheme = null;
  try { savedTheme = localStorage.getItem("aicli-theme"); } catch (e) { /* no storage */ }
  setTheme(savedTheme || "system");
  theme.addEventListener("change", function () { setTheme(theme.value); });

  // the text size of the chat: auto (the screen's, a phone's is smaller), small, normal or large; remembered in this browser
  var SIZES = ["auto", "small", "normal", "large"];
  var size = document.getElementById("size");
  function setSize(name) {
    if (SIZES.indexOf(name) < 0) { name = "auto"; }
    if (name === "auto") { document.documentElement.removeAttribute("data-size"); }
    else { document.documentElement.setAttribute("data-size", name); }
    size.value = name;
    try { localStorage.setItem("aicli-size", name); } catch (e) { /* no storage: auto */ }
  }
  var savedSize = null;
  try { savedSize = localStorage.getItem("aicli-size"); } catch (e) { /* no storage */ }
  setSize(savedSize || "auto");
  size.addEventListener("change", function () { setSize(size.value); });

  // the font of the chat: the look's own by default, or the pixel font (remembered in this browser)
  var FONTS = ["default", "pixel"];
  var font = document.getElementById("font");
  function setFont(name) {
    if (FONTS.indexOf(name) < 0) { name = "default"; }
    if (name === "default") { document.documentElement.removeAttribute("data-font"); }
    else { document.documentElement.setAttribute("data-font", name); }
    font.value = name;
    try { localStorage.setItem("aicli-font", name); } catch (e) { /* no storage: the default */ }
  }
  var savedFont = null;
  try { savedFont = localStorage.getItem("aicli-font"); } catch (e) { /* no storage */ }
  setFont(savedFont || "default");
  font.addEventListener("change", function () { setFont(font.value); });

  // a phone's keyboard covers the bottom of the screen while a text box has the focus: the form rises by the part it
  // covers (--kb). The visual viewport tells how much is covered. A pinch zoom changes it, and so does a toolbar that
  // shows or hides while the page scrolls: neither is a keyboard, so without the focus nothing counts. Android's browsers make
  // the page smaller themselves (interactive-widget in the head), so nothing is covered there.
  function keyboardRise() {
    var vv = window.visualViewport;
    var el = document.activeElement;
    var typing = !!el && /^(TEXTAREA|INPUT)$/.test(el.tagName);
    var covered = typing && vv && vv.scale === 1 ? window.innerHeight - vv.height - vv.offsetTop : 0;
    var kb = Math.max(0, Math.round(covered)) + "px";
    if (document.documentElement.style.getPropertyValue("--kb") === kb) { return; }
    // the bottom padding of the chat grows with the keyboard: a reader at the end of the chat stays at the end
    var atEnd = stick;
    document.documentElement.style.setProperty("--kb", kb);
    if (atEnd) { scrollEnd(); }
  }
  if (window.visualViewport) {
    // a keyboard slides in over many steps, and a scroll of the page moves the viewport too: once, when it is still
    var riseTimer = null;
    var riseSoon = function () { clearTimeout(riseTimer); riseTimer = setTimeout(keyboardRise, 80); };
    window.visualViewport.addEventListener("resize", riseSoon);
    window.visualViewport.addEventListener("scroll", riseSoon);
  }
  // the keyboard comes and goes with the focus; on a blur the focus has moved by the next tick
  document.addEventListener("focusin", keyboardRise);
  document.addEventListener("focusout", function () { setTimeout(keyboardRise, 0); });
  keyboardRise();
  // a tap on a button of the form keeps the focus in the text box: the keyboard stays up with it, and the form does not
  // drop under the finger (a button would take the focus, the keyboard would go with it, and the form with it). The
  // click still happens; only the focus change is kept off.
  function keepFocus(ev) {
    if (ev.target.closest && ev.target.closest("button")) { ev.preventDefault(); }
  }
  form.addEventListener("pointerdown", keepFocus);
  form.addEventListener("mousedown", keepFocus);

  // Markdown of an answer, as DOM nodes: never HTML from the text. Blocks:
  // headings, paragraphs, lists, tables, quotes, rules, fenced code. Inline: code, bold,
  // italic, links (http and https only), formulas (see texMath). Anything else is plain text.
  function el(tag) { return document.createElement(tag); }
  function txt(s) { return document.createTextNode(s); }
  var INLINE = /`([^`\n]+)`|\*\*([^*\n]+)\*\*|(?<![\w])__([^_\n]+)__(?!\w)|\*([^*\s][^*\n]*)\*|(?<![\w])_([^_\s][^_\n]*)_(?!\w)|\[([^\]\n]+)\]\((https?:\/\/[^\s)]+)\)|\$\$([^$\n]+)\$\$|\\\[(.+?)\\\]|\\\((.+?)\\\)|(?<![\w$\\])\$(?![\s$])((?:\\.|[^$\\\n])*(?:\\.|[^$\\\s]))\$(?![\w$])/g;
  function inline(s, parent) {
    // its own copy of the pattern: inline() calls itself for bold and italic
    var re = new RegExp(INLINE.source, "g"), last = 0, m;
    while ((m = re.exec(s)) !== null) {
      if (m.index > last) { parent.appendChild(txt(s.slice(last, m.index))); }
      var node;
      if (m[1] !== undefined) { node = el("code"); node.textContent = m[1]; }
      else if (m[2] !== undefined || m[3] !== undefined) { node = el("strong"); inline(m[2] !== undefined ? m[2] : m[3], node); }
      else if (m[4] !== undefined || m[5] !== undefined) { node = el("em"); inline(m[4] !== undefined ? m[4] : m[5], node); }
      else if (m[8] !== undefined || m[9] !== undefined) { node = formula(m[8] !== undefined ? m[8] : m[9], true, m[0]); }
      else if (m[10] !== undefined) { node = formula(m[10], false, m[0]); }
      else if (m[11] !== undefined) { node = isFormula(m[11]) ? formula(m[11], false, m[0]) : txt(m[0]); }
      else { node = el("a"); node.href = m[7]; node.target = "_blank"; node.rel = "noopener noreferrer"; node.textContent = m[6]; }
      parent.appendChild(node);
      last = re.lastIndex;
    }
    if (last < s.length) { parent.appendChild(txt(s.slice(last))); }
  }
  var RE_FENCE = /^\s*```/, RE_HEAD = /^(#{1,6})\s+(.*)$/, RE_HR = /^\s*(---|\*\*\*|___)\s*$/,
      RE_QUOTE = /^>\s?/, RE_ITEM = /^(\s*)([-*+]|\d+\.)\s+(.*)$/, RE_BLANK = /^\s*$/;
  function startsBlock(l) {
    return RE_FENCE.test(l) || RE_HEAD.test(l) || RE_HR.test(l) || RE_QUOTE.test(l) || RE_ITEM.test(l);
  }
  // a table: a row with pipes, and under it a delimiter row (| --- | :-: |)
  var RE_TSEP = /^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$/;
  function tableAt(lines, i) {
    return i + 1 < lines.length && lines[i].indexOf("|") >= 0 && !RE_BLANK.test(lines[i]) &&
      lines[i + 1].indexOf("|") >= 0 && RE_TSEP.test(lines[i + 1]);
  }
  // the cells of a row; \| is a pipe inside a cell
  function cells(l) {
    var s = l.trim();
    if (s.charAt(0) === "|") { s = s.slice(1); }
    if (s.slice(-1) === "|" && s.slice(-2) !== "\\|") { s = s.slice(0, -1); }
    return s.split(/(?<!\\)\|/).map(function (c) { return c.trim().replace(/\\\|/g, "|"); });
  }
  function alignOf(c) {
    var l = c.charAt(0) === ":", r = c.slice(-1) === ":";
    return l && r ? "center" : r ? "right" : l ? "left" : "";
  }
  // LaTeX formulas, for the models that write them all the same (the instructions ask for plain text): the common part of it as
  // MathML, which the browsers draw themselves. Nodes only; a command that is not known stays readable, as it was written.
  var MML = "http://www.w3.org/1998/Math/MathML";
  function mm(tag, kids) {
    var e = document.createElementNS(MML, tag);
    if (typeof kids === "string") { e.textContent = kids; }
    else { (kids || []).forEach(function (k) { e.appendChild(k); }); }
    return e;
  }
  var TEX_SYM = {}, TEX_BIG = { sum: "\u2211", prod: "\u220f", lim: "lim", max: "max", min: "min", bigcup: "\u22c3", bigcap: "\u22c2" };
  ("alpha \u03b1 beta \u03b2 gamma \u03b3 delta \u03b4 epsilon \u03f5 varepsilon \u03b5 zeta \u03b6 eta \u03b7 theta \u03b8 vartheta \u03d1 iota \u03b9 " +
   "kappa \u03ba lambda \u03bb mu \u03bc nu \u03bd xi \u03be pi \u03c0 rho \u03c1 sigma \u03c3 tau \u03c4 upsilon \u03c5 phi \u03d5 varphi \u03c6 chi \u03c7 " +
   "psi \u03c8 omega \u03c9 Gamma \u0393 Delta \u0394 Theta \u0398 Lambda \u039b Xi \u039e Pi \u03a0 Sigma \u03a3 Phi \u03a6 Psi \u03a8 Omega \u03a9 " +
   "times \u00d7 cdot \u22c5 div \u00f7 pm \u00b1 mp \u2213 ast \u2217 star \u22c6 circ \u2218 bullet \u2022 degree \u00b0 approx \u2248 sim \u223c simeq \u2243 " +
   "cong \u2245 equiv \u2261 ne \u2260 neq \u2260 le \u2264 leq \u2264 ge \u2265 geq \u2265 ll \u226a gg \u226b propto \u221d infty \u221e partial \u2202 nabla \u2207 " +
   "int \u222b iint \u222c oint \u222e in \u2208 notin \u2209 ni \u220b subset \u2282 subseteq \u2286 supset \u2283 supseteq \u2287 cup \u222a cap \u2229 " +
   "setminus \u2216 emptyset \u2205 varnothing \u2205 forall \u2200 exists \u2203 neg \u00ac land \u2227 wedge \u2227 lor \u2228 vee \u2228 oplus \u2295 otimes \u2297 " +
   "to \u2192 rightarrow \u2192 leftarrow \u2190 leftrightarrow \u2194 Rightarrow \u21d2 implies \u21d2 Leftarrow \u21d0 Leftrightarrow \u21d4 iff \u21d4 mapsto \u21a6 " +
   "longrightarrow \u27f6 uparrow \u2191 downarrow \u2193 ldots \u2026 dots \u2026 cdots \u22ef vdots \u22ee ddots \u22f1 prime \u2032 angle \u2220 perp \u22a5 " +
   "parallel \u2225 mid | vert | Vert \u2016 lvert | rvert | lVert \u2016 rVert \u2016 langle \u27e8 rangle \u27e9 lfloor \u230a rfloor \u230b lceil \u2308 rceil \u2309 " +
   "lbrace { rbrace } therefore \u2234 because \u2235 hbar \u210f ell \u2113 Re \u211c Im \u2111 checkmark \u2713 square \u25a1 triangle \u25b3 % % $ $ # # & & _ _ { { } } | \u2016")
    .split(" ").forEach(function (w, i, a) { if (i % 2) { TEX_SYM[a[i - 1]] = w; } });
  var TEX_SPACE = { ",": "0.17em", ":": "0.22em", ">": "0.22em", ";": "0.28em", " ": "0.25em", quad: "1em", qquad: "2em", "!": "0" };
  var TEX_ACCENT = { hat: "^", widehat: "^", bar: "\u00af", overline: "\u00af", vec: "\u2192", dot: "\u02d9", ddot: "\u00a8", tilde: "~", widetilde: "~" };
  var TEX_TEXT = /^(text|textrm|textbf|textit|texttt|textsf|mbox|hbox|operatorname)\*?$/, TEX_FONT = /^(mathrm|mathbf|mathit|mathsf|mathtt|mathcal|mathbb|boldsymbol|bm|rm|bf)$/,
      TEX_FUNC = /^(sin|cos|tan|cot|sec|csc|arcsin|arccos|arctan|sinh|cosh|tanh|log|ln|lg|exp|det|gcd|deg|dim|ker|arg|sup|inf|mod|bmod)$/,
      TEX_SKIP = /^(displaystyle|textstyle|scriptstyle|limits|nolimits|big|Big|bigg|Bigg|bigl|bigr|Bigl|Bigr|biggl|biggr|nonumber|hfill)$/;
  var TEX_BB = { R: "\u211d", N: "\u2115", Z: "\u2124", Q: "\u211a", C: "\u2102", P: "\u2119" };
  var TEX_FENCE = { pmatrix: "()", bmatrix: "[]", vmatrix: "||", cases: "{" };
  function texMath(src, display) {
    var toks = src.match(/\\[a-zA-Z]+\*?|\\[\s\S]|\d+(?:,\d{3})*(?:\.\d+)?|[\s\S]/g) || [], at = 0, depth = 0;
    function mo(s, stretchy) {
      var e = mm("mo", s);
      if (stretchy !== undefined) { e.setAttribute("stretchy", stretchy ? "true" : "false"); }
      return e;
    }
    function space(w) { var e = mm("mspace"); e.setAttribute("width", w); return e; }
    function blank() { while (at < toks.length && /^\s$/.test(toks[at])) { at++; } }
    function row(kids) { return kids.length === 1 ? kids[0] : mm("mrow", kids); }
    // the text of {...}, as it is written
    function raw() {
      blank();
      if (toks[at] !== "{") { return toks[at++] || ""; }
      var n = 1, s = "";
      for (at++; at < toks.length; at++) {
        if (toks[at] === "{") { n++; } else if (toks[at] === "}" && !--n) { at++; break; }
        s += /^\\[%$#&_{} ]$/.test(toks[at]) ? toks[at].charAt(1) : toks[at];
      }
      return s;
    }
    // one argument: a group, or the next piece (one digit of a number)
    function arg() {
      blank();
      if (at >= toks.length) { return mm("mrow"); }
      if (/^\d./.test(toks[at])) { var t = toks[at]; toks[at] = t.slice(1); return mm("mn", t.charAt(0)); }
      return atom() || mm("mrow");
    }
    function delimiter() {
      blank();
      var t = toks[at++] || ".";
      t = t.length > 1 && t.charAt(0) === "\\" ? TEX_SYM[t.slice(1)] || t.slice(1) : t;
      return t === "." ? mm("mrow") : mo(t, true);
    }
    function table(env) {
      var rows = [[]];
      if (/^array/.test(env)) { raw(); }
      while (at < toks.length) {
        rows[rows.length - 1].push(mm("mtd", list(true)));
        var t = toks[at++];
        if (t === "\\\\") { rows.push([]); }
        else if (t === "\\end") { raw(); break; }
      }
      if (rows.length > 1 && rows[rows.length - 1].length === 1 && !rows[rows.length - 1][0].childNodes.length) { rows.pop(); }
      var aligned = /^(align|split|gather)/.test(env), t2 = mm("mtable", rows.map(function (r) { return mm("mtr", r); }));
      if (aligned) { t2.setAttribute("class", "tex-align"); }
      else if (env === "cases") { t2.setAttribute("class", "tex-cases"); }
      var f = TEX_FENCE[env];
      return f ? mm("mrow", [mo(f.charAt(0), true), t2].concat(f.length > 1 ? [mo(f.charAt(1), true)] : [])) : t2;
    }
    function command(c) {
      var e, a, b;
      if (/^[dt]?frac$/.test(c) || c === "binom") {
        a = arg(); b = arg();
        e = mm("mfrac", [a, b]);
        if (c !== "binom") { return e; }
        e.setAttribute("linethickness", "0");
        return mm("mrow", [mo("(", true), e, mo(")", true)]);
      }
      if (c === "sqrt") {
        blank();
        if (toks[at] !== "[") { return mm("msqrt", [arg()]); }
        var end = toks.indexOf("]", at);
        if (end < 0) { return mm("msqrt", [arg()]); }
        b = mm("mtext", toks.slice(at + 1, end).join(""));
        at = end + 1;
        return mm("mroot", [arg(), b]);
      }
      if (TEX_TEXT.test(c)) {
        e = mm("mtext", raw().replace(/\s/g, "\u00a0"));
        if (c === "textbf") { e.style.fontWeight = "bold"; }
        if (c === "textit") { e.style.fontStyle = "italic"; }
        return e;
      }
      if (TEX_FONT.test(c)) {
        a = arg();
        if (c === "mathbb") { return TEX_BB[a.textContent] ? mm("mi", TEX_BB[a.textContent]) : a; }
        if (/^(mathbf|boldsymbol|bm|bf)$/.test(c)) { a = mm("mrow", [a]); a.style.fontWeight = "bold"; }
        if (/^(mathrm|mathbf|mathsf|mathtt|rm|bf)$/.test(c)) {
          (a.localName === "mi" ? [a] : Array.prototype.slice.call(a.getElementsByTagNameNS(MML, "mi")))
            .forEach(function (m) { m.setAttribute("mathvariant", "normal"); });
        }
        return a;
      }
      if (TEX_ACCENT[c]) { e = mm("mover", [arg(), mo(TEX_ACCENT[c], c === "overline")]); e.setAttribute("accent", "true"); return e; }
      if (c === "underline") { return mm("munder", [arg(), mo("_", true)]); }
      if (/^(boxed|underbrace|overbrace|substack|phantom)$/.test(c)) { return arg(); }
      if (c === "left" || c === "right" || c === "middle") { return delimiter(); }
      if (c === "begin") { return table(raw().replace(/\*$/, "")); }
      if (c === "tag") { return mm("mtext", "\u00a0\u00a0(" + raw() + ")"); }
      if (TEX_BIG[c]) { e = mo(TEX_BIG[c]); e.texBig = true; return e; }
      if (TEX_FUNC.test(c)) { return mm("mrow", [mm("mi", c.replace("bmod", "mod")), space("0.17em")]); }
      if (Object.prototype.hasOwnProperty.call(TEX_SPACE, c)) { return space(TEX_SPACE[c]); }
      if (TEX_SKIP.test(c) || c === "\\" || /^\s$/.test(c)) { return null; }
      if (Object.prototype.hasOwnProperty.call(TEX_SYM, c)) { return /^[\u0370-\u03ff\u210f\u2113\u221e\u2205]$/.test(TEX_SYM[c]) ? mm("mi", TEX_SYM[c]) : mo(TEX_SYM[c], false); }
      return mm("mtext", "\\" + c);
    }
    // one piece without its scripts; null for one that draws nothing
    function atom() {
      var t = toks[at++];
      if (t === "{") {
        if (++depth > 40) { throw new Error("too deep"); }
        var g = mm("mrow", list(false));
        depth--;
        if (toks[at] === "}") { at++; }
        return g;
      }
      if (t === "~") { return space("0.25em"); }
      if (/^\d/.test(t)) { return mm("mn", t); }
      if (/^[^\W\d_]$/.test(t) || (t.length === 1 && t > "\u00bf" && t.toLowerCase() !== t.toUpperCase())) { return mm("mi", t); }
      if (t.length > 1 && t.charAt(0) === "\\") { return command(t.slice(1).replace(/\*$/, "")); }
      return mo(t === "-" ? "\u2212" : t, false);
    }
    // the pieces up to the end of the group; in a table (cell) up to the next cell or row too
    function list(cell) {
      var out = [];
      while (at < toks.length) {
        var t = toks[at];
        if (/^\s$/.test(t)) { at++; continue; }
        if (t === "}") { if (depth) { break; } at++; continue; }
        if (cell && (t === "&" || t === "\\\\" || t === "\\end")) { break; }
        if (t === "&") { at++; continue; }
        var base = t === "^" || t === "_" || t === "'" ? mm("mrow") : atom(), sub = null, sup = null, p;
        if (!base) { continue; }
        for (;;) {
          p = at;
          blank();
          if (toks[at] === "^" && !sup) { at++; sup = arg(); }
          else if (toks[at] === "_" && !sub) { at++; sub = arg(); }
          else if (toks[at] === "'" && !sup) { var n = ""; while (toks[at] === "'") { n += "\u2032"; at++; } sup = mo(n); }
          else { at = p; break; }
        }
        // the limits of a sum are over and under it in a formula of its own
        var over = display && base.texBig;
        out.push(sub && sup ? mm(over ? "munderover" : "msubsup", [base, sub, sup]) :
          sub ? mm(over ? "munder" : "msub", [base, sub]) : sup ? mm(over ? "mover" : "msup", [base, sup]) : base);
        if ((t === "^" || t === "_") && at === p && !sub && !sup) { at++; }
      }
      return out;
    }
    var m = mm("math", [row(list(false))]);
    if (display) { m.setAttribute("display", "block"); }
    return m;
  }
  function formula(src, display, whole) {
    try { return texMath(src.trim(), display); } catch (e) { return txt(whole); }
  }
  // $...$ is a formula, and not two prices or two variables of a shell: a sign of LaTeX, or no word in it
  function isFormula(s) {
    var words = s.replace(/\\(?:text\w*|mathrm|operatorname|mbox)\s*\{[^}]*\}/g, "").replace(/\\[a-zA-Z]+/g, "");
    return /\\[a-zA-Z%,;]/.test(s) || (!/[A-Za-z]{3}/.test(words) && (/[\^_=<>+*\/]/.test(s) || /^[A-Za-z]'?(\([^()]*\))?$|^-?\d+([.,]\d+)?$/.test(s)));
  }
  // the formula of its own at a line ($$ ... $$ or \[ ... \], over one or more lines, no blank one): {src, next}, or null
  // (also while its end has not come yet)
  function mathAt(lines, i) {
    var m = /^\s*(\$\$|\\\[)/.exec(lines[i]);
    if (!m) { return null; }
    var close = m[1] === "$$" ? "$$" : "\\]", s = lines[i].slice(m[0].length), k = i;
    for (;;) {
      var e = s.indexOf(close);
      if (e >= 0) { return /^\s*[.,;]?\s*$/.test(s.slice(e + 2)) && s.slice(0, e).trim() ? { src: s.slice(0, e), next: k + 1 } : null; }
      if (++k >= lines.length || RE_BLANK.test(lines[k]) || RE_FENCE.test(lines[k])) { return null; }
      s += "\n" + lines[k];
    }
  }
  function mathBlock(f) {
    var d = el("div");
    d.className = "formula";
    d.appendChild(formula(f.src, true, "$$" + f.src + "$$"));
    return d;
  }
  function blocks(src, parent) {
    var lines = src.split("\n"), i = 0;
    while (i < lines.length) {
      var line = lines[i], m;
      if (RE_FENCE.test(line)) {
        // the language is the tag after the fence (```perl), when highlight.js knows it
        var tag = line.replace(RE_FENCE, "").trim().split(/\s+/)[0] || "";
        var lang = highlight.language(tag);
        var code = [];
        i++;
        while (i < lines.length && !RE_FENCE.test(lines[i])) { code.push(lines[i]); i++; }
        i++; // the closing fence, or the end of what has come so far
        var pre = el("pre"), c = el("code");
        highlight.tokens(lang, code.join("\n")).forEach(function (t) {
          if (!t[0]) { c.appendChild(txt(t[1])); return; }
          var s = el("span");
          s.className = "hl-" + t[0];
          s.textContent = t[1];
          c.appendChild(s);
        });
        pre.appendChild(c);
        parent.appendChild(pre);
        continue;
      }
      if ((m = RE_HEAD.exec(line))) {
        var h = el("h" + m[1].length);
        inline(m[2], h);
        parent.appendChild(h);
        i++;
        continue;
      }
      if (RE_HR.test(line)) { parent.appendChild(el("hr")); i++; continue; }
      if ((m = mathAt(lines, i))) { parent.appendChild(mathBlock(m)); i = m.next; continue; }
      if (tableAt(lines, i)) {
        var aligns = cells(lines[i + 1]).map(alignOf);
        var table = el("table"), thead = el("thead"), hrow = el("tr");
        cells(lines[i]).forEach(function (c, k) {
          var th = el("th");
          th.style.textAlign = aligns[k] || "";
          inline(c, th);
          hrow.appendChild(th);
        });
        thead.appendChild(hrow);
        table.appendChild(thead);
        var tbody = el("tbody");
        i += 2;
        while (i < lines.length && !RE_BLANK.test(lines[i]) && lines[i].indexOf("|") >= 0) {
          var row = el("tr");
          cells(lines[i]).forEach(function (c, k) {
            var td = el("td");
            td.style.textAlign = aligns[k] || "";
            inline(c, td);
            row.appendChild(td);
          });
          tbody.appendChild(row);
          i++;
        }
        table.appendChild(tbody);
        var wrap = el("div");
        wrap.className = "table-wrap";
        wrap.appendChild(table);
        parent.appendChild(wrap);
        continue;
      }
      if (RE_QUOTE.test(line)) {
        var q = [];
        while (i < lines.length && RE_QUOTE.test(lines[i])) { q.push(lines[i].replace(RE_QUOTE, "")); i++; }
        var bq = el("blockquote");
        blocks(q.join("\n"), bq);
        parent.appendChild(bq);
        continue;
      }
      if ((m = RE_ITEM.exec(line))) {
        var ordered = /\d/.test(m[2]);
        var list = el(ordered ? "ol" : "ul");
        while (i < lines.length) {
          var n = RE_ITEM.exec(lines[i]);
          if (!n || /\d/.test(n[2]) !== ordered) { break; }
          var li = el("li");
          inline(n[3], li);
          list.appendChild(li);
          i++;
          // an indented line that is not an item goes on in the same item
          while (i < lines.length && /^\s{2,}\S/.test(lines[i]) && !RE_ITEM.test(lines[i])) {
            if ((m = mathAt(lines, i))) { li.appendChild(mathBlock(m)); i = m.next; continue; }
            li.appendChild(txt(" "));
            inline(lines[i].trim(), li);
            i++;
          }
        }
        parent.appendChild(list);
        continue;
      }
      if (RE_BLANK.test(line)) { i++; continue; }
      // a paragraph: up to a blank line or the start of another block
      var para = [];
      while (i < lines.length && !RE_BLANK.test(lines[i]) && !startsBlock(lines[i]) && !tableAt(lines, i) && !mathAt(lines, i)) { para.push(lines[i]); i++; }
      var p = el("p");
      para.forEach(function (l, k) {
        if (k) { p.appendChild(el("br")); }
        inline(l.trim(), p);
      });
      parent.appendChild(p);
    }
  }
  // an answer is drawn again as its text comes: the markdown is whole at each step
  function drawAnswer(node) {
    node.textContent = "";
    blocks(node.raw, node);
  }

  function add(cls, s) {
    var d = document.createElement("div");
    d.className = "msg " + cls;
    d.textContent = s; // never innerHTML: the model's text is not markup
    log.appendChild(d);
    scrollEnd();
    return d;
  }
  // the diff of a file change: a head (the path, the counts) and the rows, the removed and added
  // lines tinted, the code coloured by the classes of highlight.js (hl-kw, hl-str, ...). Nodes only.
  function diffView(d) {
    var box = el("div");
    box.className = "msg diff";
    var head = el("div");
    head.className = "diff-head";
    head.textContent = d.path + (d.new ? " (new)" : "") +
      (d.binary ? ": a binary file" : ": +" + d.added + " -" + d.removed);
    box.appendChild(head);
    if (!d.binary) {
      var body = el("div");
      body.className = "diff-body";
      (d.rows || []).forEach(function (r) {
        var row = el("div");
        if (r.op === "@@" || r.op === "...") {
          row.className = "hunk";
          row.textContent = r.op === "@@" ? "@@ line " + r.ln + " @@" : "... the diff goes on";
        } else {
          row.className = "dl " + (r.op === "+" ? "add" : r.op === "-" ? "del" : "ctx");
          var mark = el("span");
          mark.className = "mark";
          mark.textContent = r.op + " ";
          row.appendChild(mark);
          (r.t || []).forEach(function (t) {
            if (!t[0]) { row.appendChild(txt(t[1])); return; }
            var s = el("span");
            s.className = "hl-" + t[0];
            s.textContent = t[1];
            row.appendChild(s);
          });
        }
        body.appendChild(row);
      });
      box.appendChild(body);
    }
    log.appendChild(box);
    scrollEnd();
    return box;
  }

  // a tool line: with the whole call (its arguments in full) it is a button that opens it, as the
  // thinking block does; without one it is a plain line
  function toolLine(text, full) {
    if (!full) { return add("tool", text); }
    var box = document.createElement("div");
    box.className = "msg";
    var head = document.createElement("button");
    head.type = "button";
    head.className = "tool tool-head";
    head.setAttribute("aria-expanded", "false");
    head.textContent = text; // never innerHTML
    var body = document.createElement("pre");
    body.className = "tool-full";
    body.textContent = full;
    body.hidden = true;
    head.addEventListener("click", function () {
      body.hidden = !body.hidden;
      head.setAttribute("aria-expanded", String(!body.hidden));
    });
    box.appendChild(head);
    box.appendChild(body);
    log.appendChild(box);
    scrollEnd();
    return box;
  }
  // the server took the last answer out (a redo): the page takes it off too. The question's pictures (its file blocks, right
  // after it) stay; what came after them goes
  function takeAnswerOff() {
    var kids = Array.prototype.slice.call(log.children), u = -1, k = 0;
    for (k = kids.length - 1; k >= 0; k--) { if (kids[k].classList.contains("user")) { u = k; break; } }
    k = u + 1;
    while (k < kids.length && kids[k].classList.contains("file")) { k++; }
    for (var j = kids.length - 1; j >= k; j--) { log.removeChild(kids[j]); }
    current = null;
    refreshReverts();
  }
  // a tool's output: a line with its size, and the output itself on a click, as a thinking block opens. The whole output is in
  // the event when it is short (full); a long one is fetched from the server (/output, by its id) when it is opened. The
  // download button saves the whole output.
  function resultBlock(summary, full, id, session) {
    var box = document.createElement("div");
    box.className = "msg result";
    var head = document.createElement("button");
    head.type = "button";
    head.className = "think-head";
    head.setAttribute("aria-expanded", "false");
    head.textContent = summary; // never innerHTML
    var body = document.createElement("div");
    body.className = "think-body";
    body.hidden = true;
    var pre = document.createElement("pre");
    pre.className = "tool-full";
    var dl = document.createElement("button");
    dl.type = "button";
    dl.className = "tool";
    dl.textContent = "download";
    body.appendChild(pre);
    body.appendChild(dl);
    var loaded = full !== undefined && full !== null;
    if (loaded) { pre.textContent = full; }
    function url(download) {
      return "/output?session=" + encodeURIComponent(session || "") + "&id=" + encodeURIComponent(id || "")
        + (download ? "&download=1" : "");
    }
    function load() {
      if (loaded || !id) { return; }
      loaded = true;
      pre.textContent = "loading\u2026";
      fetch(url(false), { credentials: "same-origin" }).then(function (r) {
        if (!r.ok) { throw new Error("no output"); }
        return r.text();
      }).then(function (text) {
        pre.textContent = text;
      }).catch(function () {
        loaded = false;
        pre.textContent = "the output could not be loaded";
      });
    }
    head.addEventListener("click", function () {
      body.hidden = !body.hidden;
      head.setAttribute("aria-expanded", String(!body.hidden));
      if (!body.hidden) { load(); }
    });
    dl.addEventListener("click", function () {
      var a = document.createElement("a");
      if (id) {
        a.href = url(true);
      } else {
        a.href = URL.createObjectURL(new Blob([pre.textContent], { type: "text/plain" }));
      }
      a.download = "output.txt";
      document.body.appendChild(a);
      a.click();
      a.remove();
    });
    box.appendChild(head);
    box.appendChild(body);
    log.appendChild(box);
    scrollEnd();
    return box;
  }
  // a file a tool wrote in the session: a picture or a sound shown inline (the server sends it,
  // the same file opens in a tab of its own), and a download. The path is the file's name in the
  // session's project, and the session is the one it was written in (a switch may come before a click).
  function fileBlock(session, path, v) {
    // v (the file's version) makes a changed file's address new, so the browser does not keep the old one
    var q = "session=" + encodeURIComponent(session) + "&path=" + encodeURIComponent(path) + (v ? "&v=" + encodeURIComponent(v) : "");
    var view = "/file?" + q;
    var kind = (path.split(".").pop() || "").toLowerCase();
    var box = document.createElement("div");
    box.className = "msg file";
    if (/^(png|jpe?g|gif|webp)$/.test(kind)) {
      var link = document.createElement("a");
      link.href = view;
      link.target = "_blank";
      link.rel = "noopener";
      var img = document.createElement("img");
      img.src = view;
      img.alt = path;
      img.addEventListener("load", function () { if (stick) { scrollEnd(); } });
      link.appendChild(img);
      box.appendChild(link);
    } else if (/^(wav|mp3|ogg)$/.test(kind)) {
      var audio = document.createElement("audio");
      audio.controls = true;
      audio.src = view;
      box.appendChild(audio);
    } else if (/^(glb|stl)$/.test(kind)) {
      // a 3D model: its view (viewer.js and three.js) is loaded on the first click, not with the page
      var model = document.createElement("div");
      model.className = "model";
      var open3d = document.createElement("button");
      open3d.type = "button";
      open3d.textContent = "view in 3D";
      open3d.addEventListener("click", function () {
        open3d.remove();
        viewModel(model, view, kind);
      });
      box.appendChild(open3d);
      box.appendChild(model);
    }
    var dl = document.createElement("a");
    dl.href = view + "&download=1";
    dl.setAttribute("download", path.split("/").pop());
    dl.textContent = "download " + path;
    box.appendChild(dl);
    log.appendChild(box);
    scrollEnd();
    return box;
  }

  // the text of an OCR read: a block of its own, open, with a copy button; the text is text (never Markdown) and scrolls in its box
  function ocrBlock(name, engine, text) {
    var box = el("div");
    box.className = "msg ocr";
    var head = el("div");
    head.className = "ocr-head";
    var title = el("span");
    title.className = "ocr-title";
    title.textContent = "text of " + name + " \u00b7 " + engine;
    var copy = el("button");
    copy.type = "button";
    copy.className = "ocr-copy";
    copy.textContent = "copy";
    copy.addEventListener("click", function () {
      copyText(text).then(function () { copy.textContent = "copied"; }, function () { copy.textContent = "copy failed"; });
    });
    head.appendChild(title);
    head.appendChild(copy);
    var pre = el("pre");
    pre.className = "ocr-text";
    pre.textContent = text;
    box.appendChild(head);
    box.appendChild(pre);
    log.appendChild(box);
    scrollEnd();
    return box;
  }

  // the 3D view of a model file: the page keeps four open at once (each one is a WebGL context), and the
  // oldest is closed for a new one; a view that fails says why in its place
  var views = [];
  function viewModel(holder, view, kind) {
    holder.textContent = "loading the 3D view...";
    import("/viewer.js").then(function (viewer) {
      return viewer.show(holder, view, kind);
    }).then(function (h) {
      views.push({ close: h.dispose, holder: holder });
      while (views.length > 4) {
        var old = views.shift();
        old.close();
        old.holder.textContent = "3D view closed: four are open at once";
      }
    }).catch(function (err) {
      holder.textContent = "3D view: " + (err && err.message ? err.message : String(err));
    });
  }

  // the mic needs a speech recognizer: without one it is not offered (the live streams' or the whole recording's: one that
  // answers is enough)
  var voiceNote = {
    none: "mic not available: no speech recognizer is set (AI_ASR_URL or AI_ASR_FILE_URL)",
    unreachable: "mic not available: no speech recognizer is reachable"
  };
  var voiceWarned = null;
  function setVoice(v) {
    var note = voiceNote[v];
    mic.disabled = !!note || v === "unknown";
    mic.title = note || "speak (click to start, click to stop)";
    if (note && voiceWarned !== v) { voiceWarned = v; add("error", note); }
    if (!note) { voiceWarned = null; }
  }

  // the model list: "provider/model" in one list; a choice is sent to the chat
  function setModel(current, list, ocr) {
    ocrNames = ocr || [];
    modelNames = (list || []).slice();
    if (lastLocale) { fillModelSettings(lastLocale); }
    model.textContent = "";
    var names = list.slice();
    if (current && names.indexOf(current) < 0) { names.unshift(current); }
    if (!names.length) {
      var none = document.createElement("option");
      none.textContent = "no models";
      none.value = "";
      model.appendChild(none);
      model.disabled = true;
      return;
    }
    names.forEach(function (name) {
      var o = document.createElement("option");
      o.value = name;
      o.textContent = name;
      model.appendChild(o);
    });
    model.disabled = false;
    model.value = current || names[0];
  }

  model.addEventListener("change", function () {
    fetch("/model", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ id: model.value })
    }).then(function (r) {
      if (!r.ok) { return r.json().then(function (j) { add("error", j.error || r.statusText); }); }
    }).catch(function (err) { add("error", String(err)); });
  });

  // a thinking value in a select: one the list lacks (on, or a budget of tokens set with /thinking) is added, as it is
  function thinkingLabel(v) { return /^\d+$/.test(v) ? v + " tokens" : v; }
  function selectThinking(sel, v) {
    var has = Array.prototype.some.call(sel.options, function (o) { return o.value === v; });
    if (!has) {
      var o = document.createElement("option");
      o.value = v;
      o.textContent = thinkingLabel(v);
      sel.appendChild(o);
    }
    sel.value = v;
  }
  // the session's thinking: '' is the default (the account's settings, AI_THINKING, else the provider's own)
  function setThinking(level) {
    if (level === undefined || level === null) { return; }
    selectThinking(thinking, level === "" ? "default" : String(level));
  }
  thinking.addEventListener("change", function () {
    fetch("/thinking", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ level: thinking.value })
    }).then(function (r) {
      if (!r.ok) { return r.json().then(function (j) { add("error", j.error || r.statusText); }); }
    }).catch(function (err) { add("error", String(err)); });
  });

  // a project is shown by its name, not as account/project: the account is an ID the user does not need
  // to see. Two projects of one name in different accounts (the local operator sees all) are shown in
  // full, so they can be told apart. projNames: the full names of the last lists (the sessions event).
  var projNames = [];
  function projLabel(name) {
    if (!name) { return "(root)"; }
    var short = name.slice(name.indexOf("/") + 1);
    var clash = projNames.some(function (o) { return o && o !== name && o.slice(o.indexOf("/") + 1) === short; });
    return clash ? name : short;
  }

  // the sessions to switch to, the new one first. A choice goes to the chat's
  // flow; the page is drawn again by the history event that follows the switch.
  var sessCur = "", sessList = [], sessBusy = [];
  function setSessions(current, list, busy) {
    if (current !== undefined) { sessCur = current; sessList = list || []; sessBusy = busy || []; }
    current = sessCur; list = sessList;
    session.textContent = "";
    // no session of the page: a placeholder (a new one is made with the name box above)
    var none = document.createElement("option");
    none.value = "";
    none.textContent = "no session";
    none.disabled = true;
    session.appendChild(none);
    var items = list.slice();
    if (current && !items.some(function (s) { return s.name === current; })) {
      items.unshift({ name: current, first: "" });
    }
    items.forEach(function (s) {
      // a helper is opened from the row of tabs; the menu shows only the one that is open
      if (s.helper && s.name !== current) { return; }
      var o = document.createElement("option");
      o.value = s.name;
      var mark = sessBusy.indexOf(s.name) >= 0 ? "\u25cf " : "";
      // a helper shows its name and the machine it runs on (an agent named by a UUID: its first 8 characters); a session
      // with a name of its own (renamed) shows the name; the automatic ones their first message
      var label;
      if (s.helper) {
        var at = s.helper.place ? s.helper.place : "this server";
        if (/^[0-9a-f]{8}-[0-9a-f-]{27}$/i.test(at)) { at = at.slice(0, 8); }
        label = "helper " + s.helper.name + " (" + at + ")";
      } else {
        var auto = s.name.indexOf("session-") === 0;
        label = auto ? (s.first || s.name) : s.name;
      }
      o.textContent = mark + "[" + (s.project ? projLabel(s.project) : "root") + "] " + label;
      o.title = s.cwd || s.name;
      session.appendChild(o);
    });
    session.value = current || "";
    session.disabled = false;
    setPlaceholder();
  }

  // the projects: the root and the directories under it. A choice makes the newest
  // session of that project the page's, or a new one in it (the master decides).
  function setProjects(current, list) {
    project.textContent = "";
    list.forEach(function (name) {
      var o = document.createElement("option");
      o.value = name;
      o.textContent = projLabel(name);
      project.appendChild(o);
    });
    project.value = current || "";
    project.disabled = list.length === 0;
  }

  project.addEventListener("change", function () {
    fetch("/project", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name: project.value })
    }).then(function (r) {
      if (!r.ok) { return r.json().then(function (j) { add("error", j.error || r.statusText); }); }
    }).catch(function (err) { add("error", String(err)); });
  });

  // the projects: create one (in the login's account), rename or delete the selected one. The
  // list of projects comes back with the sessions event. A delete of a project with sessions or
  // files asks again before it removes them.
  function projAsk(path, body) {
    return fetch(path, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body)
    }).then(function (r) {
      return r.json().then(function (j) { return { ok: r.ok, status: r.status, data: j }; });
    });
  }
  function projFail(res) { add("error", (res.data && res.data.error) || "the project request failed"); }
  document.getElementById("projcreate").addEventListener("click", function () {
    var name = document.getElementById("newproject").value.trim();
    if (!name) { add("error", "a project name is wanted"); return; }
    projAsk("/project/new", { name: name }).then(function (res) {
      if (res.ok) { document.getElementById("newproject").value = ""; add("usage", "project " + res.data.project + " made"); }
      else { projFail(res); }
    }).catch(function (err) { add("error", String(err)); });
  });
  // rename: the new name is in the box of the project row (no dialog), then rename
  document.getElementById("projrename").addEventListener("click", function () {
    if (!project.value) { add("error", "the root is no project: select one"); return; }
    var to = document.getElementById("newproject").value.trim();
    if (!to) { add("error", "type the new name in the box above, then rename"); return; }
    projAsk("/project/rename", { name: project.value, to: to }).then(function (res) {
      if (res.ok) { document.getElementById("newproject").value = ""; add("usage", "project renamed to " + res.data.project); }
      else { projFail(res); }
    }).catch(function (err) { add("error", String(err)); });
  });
  // delete: "sure?" and a blue "cancel" (no dialog). A project with sessions or files is deleted
  // with them: the sure click is the confirmation, so the page sends the force the server asks for
  twoClick(document.getElementById("projdelete"), document.getElementById("projdelete-cancel"), "delete", function () {
    var name = project.value;
    if (!name) { add("error", "the root is no project: select one"); return; }
    projAsk("/project/delete", { name: name }).then(function (res) {
      if (res.ok) { add("usage", "project " + name + " deleted"); return; }
      if (res.status === 409 && /sessions and/.test(res.data.error || "")) {
        return projAsk("/project/delete", { name: name, force: true }).then(function (r2) {
          if (r2.ok) { add("usage", "project " + name + " deleted with its sessions and files"); } else { projFail(r2); }
        });
      }
      projFail(res);
    }).catch(function (err) { add("error", String(err)); });
  });

  session.addEventListener("change", function () {
    if (!session.value) { return; }
    fetch("/session", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name: session.value })
    }).then(function (r) {
      if (!r.ok) { return r.json().then(function (j) { add("error", j.error || r.statusText); }); }
    }).catch(function (err) { add("error", String(err)); });
  });
  // a new session, with the name in the box if one is given (as a project is made)
  var newsession = document.getElementById("newsession");
  document.getElementById("newsessionbtn").addEventListener("click", function () {
    var body = { new: true };
    var name = newsession.value.trim();
    if (name) { body.name = name; }
    fetch("/session", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body)
    }).then(function (r) {
      if (!r.ok) { return r.json().then(function (j) { add("error", j.error || r.statusText); }); }
      newsession.value = "";
    }).catch(function (err) { add("error", String(err)); });
  });

  // the agents of the user: a new enrollment token (shown once, copied to the agent's machine), the
  // list of the agents enrolled with it, and a revoke for each. The broker answers the page here.
  function agentsCall(path, body) {
    var opts = { method: body ? "POST" : "GET", headers: { "Content-Type": "application/json" } };
    if (body) { opts.body = JSON.stringify(body); }
    return fetch(path, opts).then(function (r) {
      return r.json().then(function (j) {
        if (!r.ok) { throw new Error(j.error || r.statusText); }
        return j;
      });
    });
  }
  function agentsLoad() {
    agentsCall("/agent/list").then(setAgents).catch(function (err) { agentnote.textContent = String(err); });
  }
  function setMachines(d) {
    machinelist.textContent = "";
    (d.machines || []).forEach(function (m) {
      var li = document.createElement("li");
      var label = document.createElement("span");
      label.textContent = m.name + "  (" + (m.agents || []).length + " agents: " + (m.agents || []).join(", ") + ")";
      var btn = document.createElement("button");
      btn.type = "button";
      btn.textContent = "revoke";
      btn.addEventListener("click", function () {
        if (!window.confirm("Revoke the machine " + m.name + "? Its agents are revoked too.")) { return; }
        agentsCall("/agent/machine_revoke", { name: m.name }).then(agentsLoad).catch(function (err) { agentnote.textContent = String(err); });
      });
      li.appendChild(label);
      li.appendChild(btn);
      machinelist.appendChild(li);
    });
  }
  // an agent's about in short words (remote_hub.pm check_about): the GPUs, the cores, the memory, the OS
  function aboutShort(ab) {
    var p = (ab.gpu || []).slice();
    if (ab.cores != null) p.push(ab.cores + " cores");
    if (ab.memory_gb != null) p.push(ab.memory_gb + " GB");
    var os = String(ab.os || "").replace(/\s*\(.*?\)/g, "").replace(/\s*GNU\/Linux/, "").trim();
    if (os) p.push(os);
    return p.join(", ");
  }
  function setAgents(d) {
    agentlist.textContent = "";
    setMachines(d);
    runsonAgents = d.agents || [];
    runsonDraw();
    (d.agents || []).forEach(function (a) {
      var li = document.createElement("li");
      var label = document.createElement("span");
      label.textContent = a.name + (a.about ? "  " + aboutShort(a.about) : "") + "  " + (a.tags || []).join(", ")
        + (a.project ? "  (checkout of " + a.project + ")" : "");
      var btn = document.createElement("button");
      btn.type = "button";
      btn.textContent = "revoke";
      btn.addEventListener("click", function () {
        agentsCall("/agent/revoke", { name: a.name }).then(agentsLoad).catch(function (err) { agentnote.textContent = String(err); });
      });
      var state = document.createElement("span");
      state.className = a.online ? "online" : "offline";
      state.textContent = a.online ? "online" : "offline";
      li.appendChild(label);
      li.appendChild(state);
      li.appendChild(btn);
      agentlist.appendChild(li);
    });
  }
  // where the project runs: this server, or one of the login's agents (an offline one is marked). The select is
  // shown for a login with an agent only. A choice is the project's (POST /project/agent); the page's state says
  // which agent the active session's project runs on, and the agents are read again when the project changes.
  var runson = document.getElementById("runson");
  var runsonLabel = document.getElementById("runsonlabel");
  var runsonAgents = [];
  var runsonAgent = "";
  var runsonProject = null;
  function agentShort(a) {
    // an agent named by a UUID is shown by its first 8 characters, with its tags
    var name = /^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$/i.test(a.name) ? a.name.replace(/-/g, "").slice(0, 8) : a.name;
    return name + ((a.tags || []).length ? " (" + a.tags.join(", ") + ")" : "");
  }
  function runsonDraw() {
    runson.textContent = "";
    var none = document.createElement("option");
    none.value = "";
    none.textContent = "this server";
    runson.appendChild(none);
    runsonAgents.forEach(function (a) {
      var o = document.createElement("option");
      o.value = a.name;
      o.textContent = agentShort(a) + (a.online ? "" : " (offline)");
      runson.appendChild(o);
    });
    // the project's agent, when it is no agent of this login (it was revoked): shown, so the choice is visible
    if (runsonAgent && !runsonAgents.some(function (a) { return a.name === runsonAgent; })) {
      var gone = document.createElement("option");
      gone.value = runsonAgent;
      gone.textContent = runsonAgent + " (not connected)";
      runson.appendChild(gone);
    }
    runson.value = runsonAgent;
    runsonLabel.hidden = runsonAgents.length === 0 && !runsonAgent;
  }
  function runsonSet(agent) {
    runsonAgent = agent || "";
    runsonDraw();
  }
  runson.addEventListener("change", function () {
    var agent = runson.value;
    if (!project.value) { add("error", "the root is no project: select one"); runsonDraw(); return; }
    projAsk("/project/agent", { project: project.value, agent: agent }).then(function (res) {
      if (res.ok) { runsonSet(agent); add("usage", "the project runs on " + (agent || "this server")); }
      else { projFail(res); runsonDraw(); }
    }).catch(function (err) { add("error", String(err)); runsonDraw(); });
  });
  document.getElementById("agentnew").addEventListener("click", function () {
    agentsCall("/agent/token", {}).then(function (d) {
      agenttoken.value = d.token;
      agentenroll.hidden = false;
      agentnote.textContent = "shown once, one per machine: agent.sh --enroll TOKEN --broker https://" + location.host + "/ (in any directory), then agent.sh in each directory. Without docker: ai.pl --enroll TOKEN --machine-file FILE --broker https://" + location.host + "/ --tags TAGS";
    }).catch(function (err) { agentnote.textContent = String(err); });
  });
  document.getElementById("agentcopy").addEventListener("click", function () {
    agenttoken.select();
    if (navigator.clipboard) { navigator.clipboard.writeText(agenttoken.value); } else { document.execCommand("copy"); }
  });
  agentsLoad();

  // an API token for the services behind /api/<service>/ (flm: the models and inference), made
  // from this login: a week, shown once, sent as Authorization: Bearer
  var apinote = document.getElementById("apinote");
  var apienroll = document.getElementById("apienroll");
  var apitokenbox = document.getElementById("apitokenbox");
  document.getElementById("apinew").addEventListener("click", function () {
    fetch("/auth/api/token?aud=flm", { method: "POST" }).then(function (r) {
      if (!r.ok) { throw new Error(r.status === 401 ? "not logged in" : "no API token (" + r.status + ")"); }
      return r.json();
    }).then(function (d) {
      apitokenbox.value = d.token;
      apienroll.hidden = false;
      apinote.textContent = "shown once, valid " + Math.round(d.expires_in / 86400) + " days: Authorization: Bearer TOKEN on https://" + location.host + "/api/flm/";
    }).catch(function (err) { apinote.textContent = String(err); });
  });
  document.getElementById("apicopy").addEventListener("click", function () {
    apitokenbox.select();
    if (navigator.clipboard) { navigator.clipboard.writeText(apitokenbox.value); } else { document.execCommand("copy"); }
  });

  // the state names the current model: selected, added first when the list lacks it
  function setCurrent(current) {
    if (!current) { return; }
    var has = Array.prototype.some.call(model.options, function (o) { return o.value === current; });
    if (!has) {
      var o = document.createElement("option");
      o.value = current;
      o.textContent = current;
      model.insertBefore(o, model.firstChild);
    }
    model.value = current;
  }

  // the header: the session, then the tool calls of the session and the time they took (from the state,
  // and each stats event), then what the model asked for when it is done
  var headerBase = "", toolStats = null;
  function headerShow() {
    var stats = "";
    if (headerBase && toolStats && toolStats.tools) {
      stats = " · " + toolStats.tools + (toolStats.tools === 1 ? " tool call" : " tool calls") + ", " + toolStats.seconds.toFixed(1) + " s";
    }
    status.textContent = headerBase + stats;
  }
  // the jobs of the chat, in two lists: the running ones, and the archived ones (ended: ok, exited badly, or stopped; the newest
  // first). A row shows its state's icon, its tool, its id and its seconds; a running one has a cancel, and the progress the service
  // reports. A click opens the job: the page asks the server for its detail (its input, its output, its stats, its file), and asks
  // again while the job runs. The server's clock comes with each list, so the seconds count here between the lists.
  var jobsEl = document.getElementById("jobs"), joblist = document.getElementById("joblist"), jobarchive = document.getElementById("jobarchive");
  var jobnone = document.getElementById("jobnone"), jobnoarch = document.getElementById("jobnoarch");
  var jobsBtn = document.getElementById("jobs-btn"), jobsClose = document.getElementById("jobsclose");
  var jobsOffset = 0; // the server's clock minus this page's, in seconds
  var JOB_ICON = {running: "\u23F3", done: "\u2705", failed: "\u274C", cancelled: "\u23F9\uFE0F"}; // hourglass, check, cross, stop
  var JOB_WORD = {running: "running", done: "ok", failed: "exited badly", cancelled: "stopped"};
  var currentSession = null; // the session the page shows: its open jobs are its own (another session's ids may be the same)
  var jobsOpen = {};   // the ids of the jobs whose detail is open
  var jobsArmed = {}; // the ids of the running jobs whose cancel waits for a yes or no (and the timer that takes it back)
  var jobDetails = {}; // the detail of each open job, as the server last sent it
  var lastJobs = null; // the last list of jobs, drawn again when a row opens or a detail comes
  function jobSeconds(j) {
    var end = j.ended != null ? j.ended : (Date.now() / 1000 + jobsOffset);
    return Math.max(0, Math.round(end - j.started));
  }
  function clockOf(t) { return new Date(t * 1000).toLocaleTimeString(); }
  function askDetail(id) {
    fetch("/job/detail", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ id: id }) }).then(function (r) {
        if (!r.ok) { return r.json().catch(function () { return {}; }).then(function (d) { add("error", d.error || "no detail"); }); }
      }).catch(function () { add("error", "the chat does not answer"); });
  }
  function addKv(dl, k, v) {
    var dt = el("dt"); dt.textContent = k; dl.appendChild(dt);
    var dd = el("dd"); dd.textContent = v; dl.appendChild(dd);
  }
  function jobDetail(j) {
    var box = el("div"); box.className = "jdetail";
    box.addEventListener("click", function (ev) { ev.stopPropagation(); }); // a click in the detail is not a click on the row
    var d = jobDetails[j.id];
    var stats = el("dl");
    addKv(stats, "status", (JOB_ICON[j.state] || "") + " " + (JOB_WORD[j.state] || j.state));
    addKv(stats, "started", clockOf(j.started));
    if (j.ended != null) { addKv(stats, "ended", clockOf(j.ended)); }
    addKv(stats, "seconds", (d && d.seconds != null ? d.seconds : jobSeconds(j)) + " s");
    if (j.progress) { addKv(stats, "progress", j.progress); }
    if (d && d.seed != null) { addKv(stats, "seed", d.seed); } // the one it used, a random one too
    // the job's files: each a link, with its size (a job may write more than one; an old record has only `file`)
    var jfiles = (d && d.files && d.files.length) ? d.files
      : (d && d.file ? [{path: d.file, size: d.file_size}] : []);
    if (jfiles.length === 1 && jfiles[0].size != null) { addKv(stats, "file size", jfiles[0].size + " bytes"); }
    if (jfiles.length) {
      var ft = el("dt"); ft.textContent = jfiles.length > 1 ? "files" : "file"; stats.appendChild(ft);
      jfiles.forEach(function (f) {
        var fd = el("dd"), link = el("a");
        link.textContent = f.path;
        link.href = "/file?session=" + encodeURIComponent(currentSession || "") + "&path=" + encodeURIComponent(f.path);
        link.target = "_blank";
        fd.appendChild(link);
        if (jfiles.length > 1 && f.size != null) { fd.appendChild(document.createTextNode(" (" + f.size + " bytes)")); }
        stats.appendChild(fd);
      });
    }
    box.appendChild(stats);
    if (!d) {
      var wait = el("p"); wait.className = "jempty"; wait.textContent = "the job's detail is coming";
      box.appendChild(wait);
      return box;
    }
    var hi = el("h4"); hi.textContent = "input"; box.appendChild(hi);
    var inp = el("dl"), keys = Object.keys(d.input || {});
    keys.forEach(function (k) { addKv(inp, k, d.input[k]); });
    if (keys.length === 0) { var none = el("dd"); none.textContent = "no input"; inp.appendChild(none); }
    box.appendChild(inp);
    var ho = el("h4"); ho.textContent = "output"; box.appendChild(ho);
    var pre = el("pre");
    pre.textContent = d.text || (j.state === "running" ? "(nothing yet)" : "(no text)");
    box.appendChild(pre);
    return box;
  }
  function jobRow(j) {
    var li = el("li"); li.className = "jrow jclick";
    var ic = el("span"); ic.className = "jicon " + j.state; ic.textContent = JOB_ICON[j.state] || "?";
    ic.title = JOB_WORD[j.state] || j.state; li.appendChild(ic);
    var tool = el("span"); tool.className = "jtool"; tool.textContent = j.tool; li.appendChild(tool);
    var id = el("span"); id.className = "jid"; id.textContent = j.id; li.appendChild(id);
    var st = el("span"); st.className = "jstate"; st.textContent = JOB_WORD[j.state] || j.state; li.appendChild(st);
    var sec = el("span"); sec.className = "jsec"; sec.dataset.started = j.started;
    if (j.ended != null) { sec.dataset.ended = j.ended; }
    sec.textContent = jobSeconds(j) + " s"; li.appendChild(sec);
    if (j.state === "running" && jobsArmed[j.id]) {  // the second click asks: yes cancels, no (or the time out) keeps it
      var yes = el("button"), no = el("button");
      yes.type = "button"; yes.className = "armed"; yes.textContent = "yes";
      yes.setAttribute("aria-label", "yes, cancel job " + j.id);
      yes.addEventListener("click", function (ev) { ev.stopPropagation(); disarmJob(j.id); cancelJob(j.id); });
      no.type = "button"; no.className = "cancel"; no.textContent = "no";
      no.setAttribute("aria-label", "no, keep job " + j.id);
      no.addEventListener("click", function (ev) { ev.stopPropagation(); disarmJob(j.id); });
      li.appendChild(yes); li.appendChild(no);
      if (j.progress) { var pr0 = el("span"); pr0.className = "jprog"; pr0.textContent = j.progress; li.appendChild(pr0); }
    } else if (j.state === "running") {
      var b = el("button"); b.type = "button"; b.textContent = "cancel";
      b.setAttribute("aria-label", "cancel job " + j.id);
      b.addEventListener("click", function (ev) { ev.stopPropagation(); armJob(j.id); });
      li.appendChild(b);
      if (j.progress) { var pr = el("span"); pr.className = "jprog"; pr.textContent = j.progress; li.appendChild(pr); }
      if (typeof j.percent === "number") {  // an image job's share of its run: a bar
        var bar = el("progress"); bar.className = "jbar"; bar.max = 100; bar.value = j.percent;
        bar.setAttribute("aria-label", "progress of job " + j.id + ": " + j.percent + " percent"); li.appendChild(bar);
      }
    }
    li.tabIndex = 0;
    li.setAttribute("role", "button");
    li.setAttribute("aria-expanded", jobsOpen[j.id] ? "true" : "false");
    var toggle = function () {
      jobsOpen[j.id] = !jobsOpen[j.id];
      if (jobsOpen[j.id]) { askDetail(j.id); }
      drawJobs();
    };
    li.addEventListener("click", toggle);
    li.addEventListener("keydown", function (ev) {
      if (ev.key === "Enter" || ev.key === " ") { ev.preventDefault(); toggle(); }
    });
    if (jobsOpen[j.id]) { li.appendChild(jobDetail(j)); }
    return li;
  }
  // the lists as the last server list has them (and the open details it has); no request is made here
  function drawJobs() {
    var list = lastJobs && lastJobs.list ? lastJobs.list : [];
    jobsEl.hidden = list.length === 0;
    joblist.textContent = ""; jobarchive.textContent = "";
    var running = 0, archived = 0;
    list.forEach(function (j) {
      if (j.state === "running") { running++; joblist.appendChild(jobRow(j)); }
      else { archived++; jobarchive.appendChild(jobRow(j)); }
    });
    jobnone.hidden = running > 0;
    jobnoarch.hidden = archived > 0;
    // the button (a phone): "jobs", and the running ones counted; hidden when the chat has no job. A panel with no job is shut
    jobsBtn.hidden = list.length === 0;
    jobsBtn.textContent = running > 0 ? "jobs \u23f3 " + running : "jobs";
    if (list.length === 0) { jobsSet(false); }
  }
  // a phone (below 900 px): the jobs panel is an overlay under the header, opened and shut by the button, close or Escape
  function jobsSet(open) {
    if (open) { document.documentElement.style.setProperty("--head-h", document.querySelector("header").offsetHeight + "px"); }
    jobsEl.classList.toggle("jopen", open);
    jobsBtn.setAttribute("aria-expanded", open ? "true" : "false");
  }
  jobsBtn.addEventListener("click", function () { jobsSet(!jobsEl.classList.contains("jopen")); });
  jobsClose.addEventListener("click", function () { jobsSet(false); jobsBtn.focus({ preventScroll: true }); });
  document.addEventListener("keydown", function (ev) {
    if (ev.key === "Escape" && jobsEl.classList.contains("jopen")) { jobsSet(false); jobsBtn.focus({ preventScroll: true }); }
  });
  // a list from the server: drawn; an open job that runs is asked again (its progress, its seconds), and an open one without its
  // detail is asked for it
  function renderJobs(d) {
    if (d) { lastJobs = d; }
    if (d && d.now) { jobsOffset = d.now - Date.now() / 1000; }
    drawJobs();
    var list = lastJobs && lastJobs.list ? lastJobs.list : [];
    list.forEach(function (j) {
      if (jobsOpen[j.id] && (j.state === "running" || !jobDetails[j.id])) { askDetail(j.id); }
    });
  }
  // a cancel asks first, like a revert: "cancel" becomes "yes" (cancels the job) and "no" (keeps it); no answer in 4 s keeps it.
  // The rows are drawn again on each list, so the asked state is kept here (the job's timer), not on the button
  function armJob(id) {
    clearTimeout(jobsArmed[id]);
    jobsArmed[id] = setTimeout(function () { disarmJob(id); }, 4000);
    drawJobs();
  }
  function disarmJob(id) {
    clearTimeout(jobsArmed[id]);
    delete jobsArmed[id];
    drawJobs();
  }
  function cancelJob(id) {
    fetch("/job/cancel", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ id: id }) }).then(function (r) {
        if (!r.ok) { return r.json().catch(function () { return {}; }).then(function (d) { add("error", d.error || "not stopped"); }); }
      }).catch(function () { add("error", "the chat does not answer"); });
  }
  setInterval(function () {
    var secs = jobsEl.querySelectorAll(".jsec[data-started]");
    for (var i = 0; i < secs.length; i++) {
      if (secs[i].dataset.ended) { continue; }
      secs[i].textContent = Math.max(0, Math.round(Date.now() / 1000 + jobsOffset - parseFloat(secs[i].dataset.started))) + " s";
    }
  }, 1000);

  // --- the helpers' row (the event "helpers"): a tab per helper, the chat first; the open one is the page's session
  var helpersNav = document.getElementById("helpers");
  var helpersOff = document.getElementById("helpersoff");
  var helpersData = null, helpersOffset = 0, helpersArmed = {}, helpersDelArmed = {};
  var UUID_RX = /^[0-9a-f]{8}-[0-9a-f-]{27}$/i;
  // a place as the row shows it: '' is this server, an agent's UUID its first 8 characters
  function placeWord(place) {
    if (!place) { return "this server"; }
    return UUID_RX.test(place) ? place.slice(0, 8) : place;
  }
  // the helper the page is in (from the row, else from the session list), or null when the page is in a chat
  function currentHelper() {
    var rows = (helpersData && helpersData.list) || [];
    for (var i = 0; i < rows.length; i++) {
      if (rows[i].session === sessCur) { return { name: rows[i].name, place: rows[i].place }; }
    }
    for (var j = 0; j < sessList.length; j++) {
      if (sessList[j].name === sessCur && sessList[j].helper) { return { name: sessList[j].helper.name, place: sessList[j].helper.place || "" }; }
    }
    return null;
  }
  // the message box says whom it writes to
  function setPlaceholder() {
    var h = currentHelper();
    text.placeholder = h ? "Message to helper " + h.name + " (" + placeWord(h.place) + ")" : "Message";
  }
  // the draft in the box belongs to its session: switching away keeps it, switching back restores it, never another session's
  var drafts = {}, draftFor = null;
  function draftSwitch(session) {
    if (session === draftFor) { return; }
    // (the first session after the page's load: what was typed before it stays)
    if (draftFor !== null) { drafts[draftFor] = text.value; text.value = drafts[session] || ""; fitText(); }
    draftFor = session;
    setPlaceholder();
  }
  // a click opens the session, as the session menu does: the page is drawn again by the history event that follows
  function openSession(name) {
    if (!name) { return; }
    fetch("/session", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name: name })
    }).then(function (r) {
      if (!r.ok) { return r.json().then(function (j) { add("error", j.error || r.statusText); }); }
    }).catch(function (err) { add("error", String(err)); });
  }
  // the stop of a helper: asked first (yes or no, as a job's cancel), then POST /helper/stop
  // only one question is open in the row: the stop's, or a delete's
  function disarmAll() {
    Object.keys(helpersArmed).forEach(function (k) { clearTimeout(helpersArmed[k]); });
    Object.keys(helpersDelArmed).forEach(function (k) { clearTimeout(helpersDelArmed[k]); });
    helpersArmed = {}; helpersDelArmed = {};
  }
  function helperArm(s) {
    disarmAll();
    clearTimeout(helpersArmed[s]);
    helpersArmed[s] = setTimeout(function () { helperDisarm(s); }, 4000);
    helpersDraw(helpersData);
  }
  function helperDisarm(s) {
    clearTimeout(helpersArmed[s]);
    delete helpersArmed[s];
    helpersDraw(helpersData);
  }
  function helperStop(s) {
    fetch("/helper/stop", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ session: s }) }).then(function (r) {
        if (!r.ok) { return r.json().catch(function () { return {}; }).then(function (d) { add("error", d.error || "not stopped"); }); }
      }).catch(function () { add("error", "the chat does not answer"); });
  }
  function stopControls(r) {
    var frag = document.createDocumentFragment();
    var label = placeWord(r.place) ? r.name + " (" + placeWord(r.place) + ")" : r.name;
    if (Object.prototype.hasOwnProperty.call(helpersArmed, r.session)) {
      var yes = el("button"), no = el("button");
      yes.type = "button"; yes.className = "hstop armed"; yes.textContent = "yes";
      yes.setAttribute("data-key", "yes:" + r.session);
      yes.setAttribute("aria-label", "yes, stop helper " + label);
      yes.addEventListener("click", function () { helperDisarm(r.session); helperStop(r.session); });
      no.type = "button"; no.className = "hstop"; no.textContent = "no";
      no.setAttribute("data-key", "no:" + r.session);
      no.setAttribute("aria-label", "no, keep helper " + label + " running");
      no.addEventListener("click", function () { helperDisarm(r.session); });
      frag.appendChild(yes); frag.appendChild(no);
    } else {
      var st = el("button");
      st.type = "button"; st.className = "hstop"; st.textContent = "stop";
      st.setAttribute("data-key", "stop:" + r.session);
      st.setAttribute("aria-label", "stop helper " + label);
      st.addEventListener("click", function () { helperArm(r.session); });
      frag.appendChild(st);
    }
    return frag;
  }
  // the delete of a helper: asked first ("delete?" yes or no, as the stop), then POST /helper/delete. The offline ones go from a panel.
  function delArm(s) {
    disarmAll();
    helpersDelArmed[s] = setTimeout(function () { delDisarm(s); }, 4000);
    helpersDraw(helpersData);
  }
  function delDisarm(s) {
    clearTimeout(helpersDelArmed[s]);
    delete helpersDelArmed[s];
    helpersDraw(helpersData);
  }
  function helperDelete(s) {
    fetch("/helper/delete", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ session: s }) }).then(function (r) {
        if (!r.ok) { return r.json().catch(function () { return {}; }).then(function (d) { add("error", d.error || "not deleted"); }); }
        delete drafts[s];
      }).catch(function () { add("error", "the chat does not answer"); });
  }
  function deleteControls(r) {
    var frag = document.createDocumentFragment();
    var label = placeWord(r.place) ? r.name + " (" + placeWord(r.place) + ")" : r.name;
    if (Object.prototype.hasOwnProperty.call(helpersDelArmed, r.session)) {
      var q = el("span"); q.className = "hdelq"; q.textContent = "delete?";
      var yes = el("button"), no = el("button");
      yes.type = "button"; yes.className = "hdel armed"; yes.textContent = "yes";
      yes.setAttribute("data-key", "delyes:" + r.session);
      yes.setAttribute("aria-label", "yes, delete helper " + label);
      yes.addEventListener("click", function () { clearTimeout(helpersDelArmed[r.session]); delete helpersDelArmed[r.session]; helperDelete(r.session); helpersDraw(helpersData); });
      no.type = "button"; no.className = "hdel"; no.textContent = "no";
      no.setAttribute("data-key", "delno:" + r.session);
      no.setAttribute("aria-label", "no, keep helper " + label);
      no.addEventListener("click", function () { delDisarm(r.session); });
      frag.appendChild(q); frag.appendChild(yes); frag.appendChild(no);
    } else {
      var b = el("button");
      b.type = "button"; b.className = "hdel"; b.textContent = "delete";
      b.setAttribute("data-key", "del:" + r.session);
      b.setAttribute("aria-label", "delete helper " + label);
      b.addEventListener("click", function () { delArm(r.session); });
      frag.appendChild(b);
    }
    return frag;
  }
  // how long ago a helper was used (epoch seconds, 0 for never), in words
  function agoText(used) {
    if (!used) { return "never"; }
    var secs = Math.max(0, Date.now() / 1000 + helpersOffset - used);
    var units = [[86400, "day"], [3600, "hour"], [60, "minute"]];
    for (var i = 0; i < units.length; i++) {
      if (secs >= units[i][0]) {
        var n = Math.floor(secs / units[i][0]);
        return n + " " + units[i][1] + (n === 1 ? "" : "s") + " ago";
      }
    }
    return "less than a minute ago";
  }
  // the panel of the offline helpers: the names it shows are the ones it sends; the panel is drawn again when the list changes
  var offPanel = { open: false, names: [], kept: "" };
  function offToggle() {
    offPanel.open = !offPanel.open;
    offPanel.kept = "";
    helpersDraw(helpersData);
    if (offPanel.open) { var first = helpersOff.querySelector("button"); if (first) { first.focus(); } }
  }
  function offClose() {
    offPanel.open = false;
    helpersDraw(helpersData);
    var rm = helpersNav.querySelector('[data-key="rm"]');
    if (rm) { rm.focus(); }
  }
  function offRemove() {
    var names = offPanel.names.slice();
    if (!names.length) { return; }
    fetch("/helper/delete", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ sessions: names, offline: true }) }).then(function (r) {
        return r.json().catch(function () { return {}; }).then(function (d) {
          if (!r.ok) { add("error", d.error || "not removed"); return; }
          (d.deleted || []).forEach(function (s) { delete drafts[s]; });
          var kept = d.kept || [];
          offPanel.open = kept.length > 0;
          offPanel.kept = kept.map(function (k) { return k.session + " (" + k.why + ")"; }).join("; ");
          helpersDraw(helpersData);
        });
      }).catch(function () { add("error", "the chat does not answer"); });
  }
  function offCount() { return ((helpersData && helpersData.offline) || []).length; }
  function offDraw(d) {
    var list = (d && d.offline) || [];
    if (!offPanel.open || !list.length) {
      offPanel.open = false;
      helpersOff.hidden = true; helpersOff.textContent = "";
      return;
    }
    helpersOff.hidden = false;
    helpersOff.textContent = "";
    offPanel.names = list.map(function (r) { return r.session; });
    var head = el("p"); head.textContent = "Offline helpers (their agent is not connected):";
    var ul = el("ul");
    list.forEach(function (r) {
      var li = el("li");
      var nm = el("span"); nm.className = "hname"; nm.textContent = r.name;
      var pl = el("span"); pl.className = "hplace"; pl.textContent = " \u00b7 " + placeWord(r.place) + " \u00b7 last used " + agoText(r.used);
      li.appendChild(nm); li.appendChild(pl);
      ul.appendChild(li);
    });
    var row = el("div"); row.className = "hoffbtns";
    var go = el("button"); go.type = "button"; go.textContent = "remove these " + list.length;
    go.addEventListener("click", offRemove);
    var cancel = el("button"); cancel.type = "button"; cancel.textContent = "cancel";
    cancel.addEventListener("click", offClose);
    row.appendChild(go); row.appendChild(cancel);
    helpersOff.appendChild(head); helpersOff.appendChild(ul); helpersOff.appendChild(row);
    if (offPanel.kept) {
      var kp = el("p"); kp.className = "hkept"; kp.textContent = "kept: " + offPanel.kept;
      helpersOff.appendChild(kp);
    }
  }
  helpersOff.addEventListener("keydown", function (e) { if (e.key === "Escape") { offClose(); } });

  // the row scrolled sideways so far that the open tab and the buttons after it are seen
  var helpersView = null;
  function helpersShow() {
    var first = helpersNav.querySelector("[aria-current]"), last = first;
    if (!first) { return; }
    while (last.nextElementSibling && /\bh(stop|del|delq)\b/.test(last.nextElementSibling.className)) { last = last.nextElementSibling; }
    var nav = helpersNav.getBoundingClientRect(), a = first.getBoundingClientRect(), z = last.getBoundingClientRect();
    if (z.right > nav.right) { helpersNav.scrollLeft += z.right - nav.right; }
    else if (a.left < nav.left) { helpersNav.scrollLeft += a.left - nav.left; }
  }
  // the row, drawn from the list: the focus and the scroll position stay where they were
  function helpersDraw(d) {
    helpersData = d;
    setPlaceholder();
    var list = (d && d.list) || [];
    if (!list.length) { helpersNav.hidden = true; helpersNav.textContent = ""; offDraw(d); return; }
    helpersNav.hidden = false;
    headerTop();
    var keep = null, active = document.activeElement;
    if (active && helpersNav.contains(active)) { keep = active.getAttribute("data-key"); }
    var scroll = helpersNav.scrollLeft;
    helpersNav.textContent = "";
    var openHelper = currentHelper() !== null;
    // the chat: it leads back from a helper
    var chat = el("button");
    chat.type = "button"; chat.className = "htab"; chat.setAttribute("data-key", "chat");
    if (!openHelper) { chat.setAttribute("aria-current", "page"); }
    chat.setAttribute("aria-label", "the chat");
    var cline = el("span"); cline.className = "hline";
    var cname = el("span"); cname.textContent = "chat";
    cline.appendChild(cname);
    chat.appendChild(cline);
    chat.disabled = !d.chat;
    chat.addEventListener("click", function () { openSession(d.chat); });
    helpersNav.appendChild(chat);
    list.forEach(function (r) {
      var isOpen = r.session === d.current;
      var b = el("button");
      b.type = "button"; b.className = "htab"; b.setAttribute("data-key", "s:" + r.session);
      if (isOpen) { b.setAttribute("aria-current", "page"); }
      b.title = r.task || r.name;
      var line = el("span"); line.className = "hline";
      var mark = el("span"); mark.className = "hmark";
      if (r.state === "running") { mark.className += " hspin"; mark.textContent = FRAMES[0]; }
      else if (r.state === "talking") { mark.textContent = "\u25cf"; }
      else if (r.state === "waiting") { mark.textContent = "\u25f7"; }
      if (r.state !== "idle") { line.appendChild(mark); }
      var nm = el("span"); nm.textContent = r.name; line.appendChild(nm);
      var pl = el("span"); pl.className = "hplace"; pl.textContent = "\u00b7 " + placeWord(r.place); line.appendChild(pl);
      if (r.offline) {
        // an agent that is not connected: a word, not only the colour of the tab
        var off = el("span"); off.className = "hoff"; off.textContent = "offline";
        off.title = r.unknown_agent ? "the agent is not enrolled any more" : "the agent is not connected";
        line.appendChild(off);
        b.classList.add("hoffb");
      }
      if (r.state !== "idle") {
        var sec = el("span"); sec.className = "hsec"; sec.setAttribute("data-since", r.since);
        sec.textContent = Math.max(0, Math.round(Date.now() / 1000 + helpersOffset - r.since)) + " s";
        line.appendChild(sec);
      }
      if (r.last === "failed" || r.last === "interrupted") {
        var fl = el("span"); fl.className = "hfail"; fl.textContent = "!";
        fl.title = (r.last === "failed" ? "the last task failed" : "the last task was interrupted") + ": " + r.task;
        line.appendChild(fl);
      }
      b.appendChild(line);
      if (r.doing) {
        var dl = el("span"); dl.className = "hdoing"; dl.textContent = r.doing;
        b.appendChild(dl);
      }
      b.addEventListener("click", function () { openSession(r.session); });
      helpersNav.appendChild(b);
      if (isOpen && r.state !== "idle") { helpersNav.appendChild(stopControls(r)); }
      if (isOpen || r.offline) { helpersNav.appendChild(deleteControls(r)); }
    });
    if (offCount()) {
      var rm = el("button"); rm.type = "button"; rm.className = "hrm";
      rm.textContent = "remove offline (" + offCount() + ")";
      rm.setAttribute("data-key", "rm");
      rm.setAttribute("aria-expanded", offPanel.open ? "true" : "false");
      rm.setAttribute("aria-controls", "helpersoff");
      rm.addEventListener("click", offToggle);
      helpersNav.appendChild(rm);
    }
    helpersNav.scrollLeft = scroll;
    offDraw(d);
    // the open tab and its stop (or yes and no) come into view when they are new, else the row stays where the user put it
    var view = d.current + (openHelper && (helpersArmed[d.current] || helpersDelArmed[d.current]) ? " armed" : "");
    if (view !== helpersView) { helpersView = view; helpersShow(); }
    if (keep) {
      for (var i = 0; i < helpersNav.children.length; i++) {
        if (helpersNav.children[i].getAttribute("data-key") === keep) { helpersNav.children[i].focus(); break; }
      }
    }
  }
  // the row stays under the header while the page scrolls: the header's height (it wraps on a narrow screen)
  function headerTop() {
    var h = document.querySelector("header").offsetHeight;
    if (h) { document.documentElement.style.setProperty("--top", h + "px"); }
  }
  window.addEventListener("resize", headerTop);
  // the seconds and the spin of the row, once a second
  var helperFrame = 0;
  setInterval(function () {
    helperFrame++;
    var secs = helpersNav.querySelectorAll(".hsec[data-since]");
    for (var i = 0; i < secs.length; i++) {
      secs[i].textContent = Math.max(0, Math.round(Date.now() / 1000 + helpersOffset - parseFloat(secs[i].getAttribute("data-since")))) + " s";
    }
    var marks = helpersNav.querySelectorAll(".hmark.hspin");
    for (var j = 0; j < marks.length; j++) { marks[j].textContent = FRAMES[helperFrame % FRAMES.length]; }
  }, 1000);

  function setState(s) {
    // the project's agent (the "runs on" select); the agents are read again when the project changes
    if (s.project !== runsonProject) { runsonProject = s.project; agentsLoad(); }
    runsonSet(s.project_agent);
    setCurrent(s.model);
    setThinking(s.thinking);
    if (s.session !== currentSession) { currentSession = s.session; jobsOpen = {}; jobDetails = {}; }
    renderJobs(s.jobs);
    toolStats = s.tools || null;
    // the session, with its project in front: account/project/session (the root has no account)
    headerBase = s.session ? "session " + (s.project ? s.project + "/" : "") + s.session : "";
    // a rename the model asked for, done when its answer is over (kept on a refresh too)
    if (s.session && s.rename) { headerBase += " (renamed to " + s.rename + " when this answer is over)"; }
    if (s.session && s.switch) { headerBase += " (switching to " + s.switch + " when this answer is over)"; }
    headerShow();
    setVoice(s.voice);
    restartable = !!s.restart;
    refreshReverts();
    if (s.locale !== undefined) { setLocale(s.locale); }
    if (s.position !== undefined) { showPosition(s.position); }
    if (s.speech !== undefined) { showSpeech(s.speech); }
  }

  // the settings of the account (the units, the place, the speech language, the thinking): a new session's prompt has
  // the units and the place. Each field is saved when it changes: a select at once, a text field when it is left or
  // Enter is pressed. A save sends what changed, and the server keeps the rest as it is. New settings (a save's answer,
  // another page's save) come into the fields that show what was kept; a field with an edit that is not saved yet (one
  // being typed, a refused one, a latitude with no longitude) keeps it, unless that edit is what was just saved
  var setNote = document.getElementById("setnote");
  var setLoaded = null;
  var setShown = null;
  var setOn = false;
  var setFields = ["tempunit", "measures", "timezone", "speechlang", "setthinking", "city", "setlocate", "lat", "lon", "setvision", "setocr", "setagent", "setasr"];
  // each field and the setting it shows
  var setMap = [["tempunit", "temperature"], ["measures", "measures"], ["timezone", "timezone"],
    ["speechlang", "speech_language"], ["setthinking", "thinking"], ["city", "city"], ["lat", "lat"], ["lon", "lon"],
    ["setvision", "vision_model"], ["setocr", "ocr_model"], ["setagent", "agent_model"], ["setasr", "asr_model"]];
  // the model selects: the default (what the server says it is), then the server's models; a value the list lacks is kept as an option
  var modelNames = [], ocrNames = [], lastLocale = null;
  function fillModelSelect(sel, cur, dflt, names) {
    sel.textContent = "";
    var first = document.createElement("option");
    first.value = "";
    first.textContent = "default" + (dflt ? " (" + dflt + ")" : "");
    sel.appendChild(first);
    var all = (names || []).slice();
    if (cur && all.indexOf(cur) < 0) { all.unshift(cur); }
    all.forEach(function (n) {
      var o = document.createElement("option");
      o.value = n;
      o.textContent = n;
      sel.appendChild(o);
    });
    sel.value = cur || "";
  }
  function fillModelSettings(loc) {
    loc = loc || lastLocale || {};
    fillModelSelect(document.getElementById("setvision"), loc.vision_model || "", loc.vision_model_default || "the chat's model", modelNames);
    fillModelSelect(document.getElementById("setocr"), loc.ocr_model || "", loc.ocr_model_default || ocrNames[0] || "", ocrNames);
    document.getElementById("setocrrow").hidden = ocrNames.length < 2; // nothing to choose
    fillModelSelect(document.getElementById("setagent"), loc.agent_model || "", loc.agent_model_default || "the main chat's model", modelNames);
    var asr = document.getElementById("setasr");
    asr.placeholder = "default (" + (loc.asr_model_default || "the recognizer's own") + ")";
  }
  function setValue(loc, k) { return loc && loc[k] !== undefined && loc[k] !== null ? String(loc[k]) : ""; }
  // what default is for the thinking: the settings' default is AI_THINKING's (else the server's own), the menu's is
  // the account's setting, else that one
  function showThinkingDefaults(loc) {
    lastLocale = loc;
    fillModelSettings(loc);
    var env = loc && loc.thinking_default ? thinkingLabel(String(loc.thinking_default)) : "the server's";
    document.getElementById("setthinking").options[0].textContent = "default (" + env + ")";
    thinking.options[0].textContent = loc ? "default (" + (loc.thinking ? thinkingLabel(String(loc.thinking)) : env) + ")" : "default";
  }
  // the time zones of the browser's list (the server checks the name: the zone database of the machine)
  var zoneList = document.getElementById("zones");
  if (window.Intl && Intl.supportedValuesOf) {
    Intl.supportedValuesOf("timeZone").forEach(function (z) {
      var o = document.createElement("option");
      o.value = z;
      zoneList.appendChild(o);
    });
  }
  // saved: the change a save sent, when loc is its answer (those fields take the kept value, as the server wrote it)
  function setLocale(loc, saved) {
    setOn = !!loc;
    setFields.forEach(function (id) { document.getElementById(id).disabled = !loc; });
    document.getElementById("setpos").disabled = !loc || !navigator.geolocation;
    var key = JSON.stringify(loc || null);
    if (key === setLoaded && !saved) { return; }
    setLoaded = key;
    showThinkingDefaults(loc);
    if (!saved) { setNote.textContent = loc ? "" : "no account of this page's session: nothing to keep"; }
    var shown = setShown;
    setShown = loc;
    if (!loc) { return; }
    document.getElementById("speechlang").placeholder = "speech language, default: " + loc.speech_language_default;
    setMap.forEach(function (f) {
      var el = document.getElementById(f[0]);
      if (shown && el.value !== setValue(shown, f[1]) && !(saved && f[1] in saved)) { return; }
      if (f[0] === "setthinking") { selectThinking(el, setValue(loc, f[1])); }
      else if (f[0] === "setvision" || f[0] === "setocr" || f[0] === "setagent") { fillModelSettings(loc); el.value = setValue(loc, f[1]); }
      else { el.value = setValue(loc, f[1]); }
    });
  }
  // a change of the settings, kept now: the note says it is saved, or why not (the field keeps what was typed)
  function saveSettings(change, done) {
    setNote.textContent = "saving…";
    fetch("/settings", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify(change) }).then(function (r) {
        return r.json().then(function (j) { if (!r.ok) { throw new Error(j.error || r.statusText); } return j; });
      }).then(function (j) {
        setLocale(j.locale, change);
        setNote.textContent = done || "saved";
      }).catch(function (err) { setNote.textContent = String(err && err.message ? err.message : err); });
  }
  // a field is saved alone, but the position (below)
  setMap.forEach(function (f) {
    if (f[1] === "lat" || f[1] === "lon") { return; }
    document.getElementById(f[0]).addEventListener("change", function () {
      var change = {};
      change[f[1]] = this.value;
      saveSettings(change);
    });
  });
  // the position: latitude and longitude go together, so they are saved together, when both are given or both are empty
  function savePlace() {
    var lat = document.getElementById("lat").value.trim(), lon = document.getElementById("lon").value.trim();
    if (!lat !== !lon) { setNote.textContent = "latitude and longitude go together: give the other one too, or empty both"; return; }
    saveSettings({ lat: lat, lon: lon });
  }
  document.getElementById("lat").addEventListener("change", savePlace);
  document.getElementById("lon").addEventListener("change", savePlace);
  // the place of the city, from the web: the city and the position found are saved
  document.getElementById("setlocate").addEventListener("click", function () {
    var btn = this;
    var city = document.getElementById("city").value;
    btn.disabled = true;
    setNote.textContent = "looking up…";
    fetch("/settings/locate", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ city: city }) }).then(function (r) {
        return r.json().then(function (j) { if (!r.ok) { throw new Error(j.error || r.statusText); } return j; });
      }).then(function (j) {
        document.getElementById("lat").value = j.lat;
        document.getElementById("lon").value = j.lon;
        saveSettings({ city: city, lat: j.lat, lon: j.lon }, "found " + (j.name || "the place") + ": saved");
      }).catch(function (err) { setNote.textContent = String(err && err.message ? err.message : err); })
      .then(function () { btn.disabled = !setOn; });
  });

  // the speech model of the mic: the models the recognizer lists that transcribe, and the default (whisper-v3:turbo, or
  // AI_ASR_MODEL). The choice is kept for the account and used by its next recording. Hidden when the recognizer lists none.
  var speechRow = document.getElementById("speechrow");
  var speechSel = document.getElementById("speechmodel");
  var speechNote = document.getElementById("speechnote");
  var speechLoaded = null;
  var speechNow = null; // the last state of the speech model from the server: a save that fails goes back to it
  function showSpeech(sp) {
    var choices = (sp && sp.choices) || [];
    speechRow.hidden = choices.length === 0;
    speechSel.disabled = !setOn;
    speechNow = sp || null;
    var key = JSON.stringify(sp || null);
    if (key === speechLoaded) { return; }
    speechLoaded = key;
    while (speechSel.firstChild) { speechSel.removeChild(speechSel.firstChild); }
    if (!choices.length) { return; }
    function option(value, text) {
      var o = document.createElement("option");
      o.value = value;
      o.textContent = text;
      speechSel.appendChild(o);
    }
    option("", "default: " + sp.default);
    choices.forEach(function (id) { option(id, id); });
    // a choice the recognizer does not list any more is still the one in use: it stays in the list, marked
    if (sp.chosen && choices.indexOf(sp.chosen) < 0) { option(sp.chosen, sp.chosen + " (not listed any more)"); }
    speechSel.value = sp.chosen || "";
  }
  speechSel.addEventListener("change", function () {
    speechSel.disabled = true;
    speechNote.textContent = "saving…";
    fetch("/settings/speech", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ model: speechSel.value }) }).then(function (r) {
        return r.json().then(function (j) { if (!r.ok) { throw new Error(j.error || r.statusText); } return j; });
      }).then(function (j) {
        speechLoaded = null;
        showSpeech(j.speech);
        speechNote.textContent = "saved: the next recording uses it";
      }).catch(function (err) {
        speechNote.textContent = String(err && err.message ? err.message : err);
        if (speechNow) { speechSel.value = speechNow.chosen || ""; } // the choice the server still has
      }).then(function () { speechSel.disabled = !setOn; });
  });


  // the device's position: the browser's fix (the phone's GPS, or the laptop's Wi-Fi), kept for the account's location
  // tool while it is fresh. The fix is not in the prompt and not in the chat.
  var posNote = document.getElementById("posnote");
  var setPos = document.getElementById("setpos");
  function showPosition(fix) {
    if (!fix) { posNote.textContent = "no device position"; return; }
    var mins = Math.max(0, Math.round(fix.age / 60));
    posNote.textContent = "device position: " + fix.lat + ", " + fix.lon + " (" + (mins < 1 ? "just now" : mins + " min ago") + ")";
  }
  if (!navigator.geolocation) { setPos.disabled = true; posNote.textContent = "this browser gives no position"; }
  setPos.addEventListener("click", function () {
    setPos.disabled = true;
    posNote.textContent = "getting the position…";
    navigator.geolocation.getCurrentPosition(function (pos) {
      fetch("/settings/position", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ lat: pos.coords.latitude, lon: pos.coords.longitude, accuracy: pos.coords.accuracy }) }).then(function (r) {
          return r.json().then(function (j) { if (!r.ok) { throw new Error(j.error || r.statusText); } return j; });
        }).then(function (j) { showPosition(Object.assign({ age: 0 }, j.position)); })
        .catch(function (err) { posNote.textContent = String(err && err.message ? err.message : err); })
        .then(function () { setPos.disabled = !setOn; });
    }, function (err) {
      posNote.textContent = "no position: " + err.message;
      setPos.disabled = !setOn;
    }, { enableHighAccuracy: true, timeout: 20000, maximumAge: 60000 });
  });

  // The stream of events. A connection that is cut comes back by itself and says which event it had last, so the server sends
  // what was missed and the page goes on where it was. The browser gives up after an error answer (a restart of the server), and
  // does not see a connection that is dead (a phone that slept or changed its network): then the page makes a new one.
  var es = { src: null, on: [], last: "", at: 0, fails: 0, say: null, again: null };
  es.addEventListener = function (type, fn) { es.on.push([type, fn]); es.listen(type, fn); };
  es.listen = function (type, fn) {
    var src = es.src;
    src.addEventListener(type, function (e) {
      if (src !== es.src) { return; }
      es.at = Date.now();
      // (see drawSoon: the order on the page is the order of the events)
      if (type !== "text" && type !== "think") { flushDraw(); }
      fn(e);
      if (e.lastEventId) { es.last = e.lastEventId; }
    });
  };
  es.connect = function () {
    clearTimeout(es.again); es.again = null;
    if (es.src) { es.src.close(); }
    es.at = Date.now();
    var src = es.src = new EventSource("/events" + (es.last ? "?last=" + encodeURIComponent(es.last) : ""));
    src.onopen = function () {
      if (src !== es.src) { return; }
      es.at = Date.now(); es.fails = 0;
      clearTimeout(es.say); es.say = null;
      if (/ing…$/.test(status.textContent)) { status.textContent = "connected"; } // the state that follows names the session
    };
    src.onerror = function () {
      if (src !== es.src) { return; }
      // a cut of a moment is not said
      if (!es.say) { es.say = setTimeout(function () { status.textContent = "disconnected, retrying…"; }, 3000); }
      if (src.readyState === 2 && !es.again) {
        es.again = setTimeout(es.connect, Math.min(15000, 1000 * Math.pow(2, es.fails++)));
      }
    };
    es.on.forEach(function (l) { es.listen(l[0], l[1]); });
  };
  es.connect();
  es.addEventListener("ping", function () {}); // every 15 s
  function streamCheck(limit) {
    if (!document.hidden && !es.again && Date.now() - es.at > limit) { es.connect(); }
  }
  setInterval(function () { streamCheck(40000); }, 5000);
  document.addEventListener("visibilitychange", function () { streamCheck(17000); });
  window.addEventListener("online", function () { streamCheck(1000); });
  es.addEventListener("state", function (e) { setState(JSON.parse(e.data)); });
  es.addEventListener("jobs", function (e) { renderJobs(JSON.parse(e.data)); });
  // a note of the chat (say, which model looks at an uploaded picture): a line in the chat, not part of the answer
  es.addEventListener("notice", function (e) { add("note", JSON.parse(e.data).text); });
  // the reply got stuck in its thinking and is asked again: the text it had goes off the page, the note says why
  es.addEventListener("again", function (e) {
    thinkEnd();
    if (current) { current.remove(); current = null; }
    add("note", JSON.parse(e.data).text);
  });
  es.addEventListener("jobdetail", function (e) {
    var d = JSON.parse(e.data);
    if (!jobsOpen[d.id]) { return; } // a detail nobody asks for now (the row was closed, or the session changed)
    jobDetails[d.id] = d;
    drawJobs();
  });
  // a request of the turn failed (on), or the next turn or a revert took it away (off): the restart button
  es.addEventListener("restart", function (e) {
    restartable = !!JSON.parse(e.data).on;
    refreshReverts();
  });
  // the session's tool calls and their time, after each call
  es.addEventListener("redo", function () { takeAnswerOff(); });
  es.addEventListener("stats", function (e) { toolStats = JSON.parse(e.data); headerShow(); });
  // the model changed the look: a name of the list, applied for this page only
  es.addEventListener("theme", function (e) { setTheme(JSON.parse(e.data).text, false); });
  // the model the chat uses now (a switch made in a turn takes effect at the next one)
  es.addEventListener("model", function (e) { setCurrent(JSON.parse(e.data).text); });
  // the thinking changed: the menu, /thinking or the model itself (its thinking tool)
  es.addEventListener("thinking", function (e) { setThinking(JSON.parse(e.data).level); });
  es.addEventListener("models", function (e) {
    var d = JSON.parse(e.data);
    setModel(d.current, d.list || [], d.ocr);
  });
  // the helpers of the project: the row of tabs (the chat first), drawn again on each event
  es.addEventListener("helpers", function (e) {
    var d = JSON.parse(e.data);
    if (d.now) { helpersOffset = d.now - Date.now() / 1000; }
    helpersDraw(d);
  });
  es.addEventListener("sessions", function (e) {
    var d = JSON.parse(e.data);
    projNames = (d.projects || []).concat((d.list || []).map(function (s) { return s.project || ""; }));
    setSessions(d.current, d.list || [], d.busy || []);
    setProjects(d.project, d.projects || []);
  });
  // the sessions whose turns run now (a mark in the list): the others are not shown here
  es.addEventListener("busy", function (e) {
    setSessions(undefined, undefined, JSON.parse(e.data).list || []);
  });
  // the conversation of the session, drawn again on connect and after a switch: the newest items, and a button at its top
  // for the earlier ones (loadEarlier pages them in from GET /history)
  var historySession = "", historyBefore = 0, historySeq = 0, historyDropped = 0;
  var goneDepth = 0; // above 0 while the taken-out groups are drawn: their answers carry no revert
  var GONE_LABEL = {revert: "taken out (reverted)", redo: "first answer (redone)", restart: "cut answer (restarted)"};
  es.addEventListener("history", function (e) {
    var d = JSON.parse(e.data);
    draftSwitch(d.session || "");
    // the same chat again (a reconnect) for a reader that scrolled up: the place stays, counted from the end
    var keep = !stick && historySeq > 0 && historySession === (d.session || "")
      ? document.documentElement.scrollHeight - window.scrollY : 0;
    historySeq++;
    historySession = d.session || "";
    historyBefore = d.before || 0;
    var shown = log;
    var fresh = document.createElement("div");
    building = true;
    log = fresh;
    try {
      waitHide();
      thinkEnd();
      current = null;
      if (d.more) { log.appendChild(makeEarlier()); }
      drawItems(d.messages || []);
    } finally {
      log = shown;
      building = false;
    }
    // in place in one step: no layout comes between the old chat going and the new one coming
    shown.textContent = "";
    while (fresh.firstChild) { shown.appendChild(fresh.firstChild); }
    refreshReverts();
    if (keep) { window.scrollTo(0, document.documentElement.scrollHeight - keep); } else { scrollEnd(true); }
  });
  // The items of a history page, drawn at the end of log. Nothing live is touched here: a thinking is a closed block, and
  // no wait line or streaming answer changes, so a page that comes in while an answer streams leaves the stream alone.
  function drawItems(list) { list.forEach(drawItem); }
  function drawItem(m) {
    if (m.compacted) { add("usage", "the chat was compacted here: the model has a summary of what is above"); }
    if (m.role === "gone") { drawGone(m); return; }
    if (m.role === "ocr") { ocrBlock(m.name, m.engine, m.text); return; }
    if (m.role === "user") {
      add("user", m.text);
      // the words a message carried to its helpers (the server takes them out of the text): a muted line under it
      if (m.notes && m.notes.length) { add("usage", "told: " + m.notes.join(", ")); }
      (m.files || []).forEach(function (f) { fileBlock(historySession, f.path, f.v); });
      return;
    }
    // a tool call of the chat: its line and its result, drawn as the live ones are
    if (m.role === "tool") {
      toolLine(m.text, m.full);
      if (m.output || m.result_full !== undefined) { resultBlock(m.result, m.result_full, m.output, historySession); }
      else if (m.result !== undefined && m.result !== null) { add("result", m.result); }
      if (m.ocr) { ocrBlock(m.ocr.name, m.ocr.engine, m.ocr.text); }
      (m.files || []).forEach(function (f) { fileBlock(historySession, f.path, f.v); });
      return;
    }
    // the thinking of the answer (kept in the session's meta file), its usage as the tag
    if (m.thinking) { staticThink(m.thinking); }
    var node = add("answer", "");
    node.raw = m.text;
    drawAnswer(node);
    if (goneDepth) { if (m.usage) { add("usage", m.usage); } }
    else { makeRevert(node, m.usage || ""); } // every answer has its line, with the revert of the last one
  }
  // a thinking kept in the chat: a closed block (its text on a click), no timer and no state of a live thinking
  function staticThink(raw) {
    var box = el("div");
    box.className = "msg thinking";
    var head = el("button");
    head.type = "button";
    head.className = "think-head";
    head.setAttribute("aria-expanded", "false");
    var spin = el("span");
    spin.className = "think-spin";
    spin.textContent = "\u2713";
    var label = el("span");
    label.textContent = "thought";
    var count = el("span");
    count.textContent = " \u00b7 " + raw.length + " chars";
    head.appendChild(spin);
    head.appendChild(label);
    head.appendChild(count);
    var body = el("div");
    body.className = "think-body";
    body.hidden = true;
    blocks(raw, body); // the thinking is markdown too
    head.addEventListener("click", function () {
      body.hidden = !body.hidden;
      head.setAttribute("aria-expanded", String(!body.hidden));
    });
    box.appendChild(head);
    box.appendChild(body);
    log.appendChild(box);
    return box;
  }
  // a group taken out of the chat: a line like a thinking block, its messages drawn inside it (not as the chat's own)
  function drawGone(g) {
    var box = el("div");
    box.className = "msg thinking gone";
    var head = el("button");
    head.type = "button";
    head.className = "think-head";
    head.setAttribute("aria-expanded", "false");
    var spin = el("span");
    spin.className = "think-spin";
    spin.textContent = "\u2013";
    var label = el("span");
    label.textContent = GONE_LABEL[g.how] || "taken out";
    head.appendChild(spin);
    head.appendChild(label);
    var body = el("div");
    body.className = "think-body";
    body.hidden = true;
    head.addEventListener("click", function () {
      body.hidden = !body.hidden;
      head.setAttribute("aria-expanded", String(!body.hidden));
    });
    box.appendChild(head);
    box.appendChild(body);
    log.appendChild(box);
    var saved = log;
    log = body;
    goneDepth++;
    try { drawItems(g.messages || []); }
    finally { goneDepth--; log = saved; }
  }
  // the button at the top of a chat that has earlier messages
  function makeEarlier() {
    var b = el("button");
    b.type = "button";
    b.className = "earlier";
    b.textContent = "show earlier messages";
    b.title = "the messages before the ones shown, from the archive too";
    b.addEventListener("click", function () { loadEarlier(b); });
    return b;
  }
  // GET /history for the page before the first item shown. A reply for a session that is not shown any more, or for a chat
  // drawn again since the request, is dropped (historyDropped counts them).
  function loadEarlier(b) {
    if (b.disabled) { return; }
    var sess = historySession, before = historyBefore, seq = historySeq;
    b.disabled = true;
    b.textContent = "loading ...";
    fetch("/history?session=" + encodeURIComponent(sess) + "&before=" + before, {credentials: "same-origin", cache: "no-store"})
      .then(function (r) {
        if (!r.ok) { throw new Error("the server said " + r.status); }
        return r.json();
      })
      .then(function (p) {
        if (seq !== historySeq || sess !== historySession) { historyDropped++; return; }
        insertEarlier(b, p);
      })
      .catch(function (err) {
        if (seq !== historySeq || sess !== historySession) { historyDropped++; return; }
        b.disabled = false;
        b.textContent = "show earlier messages (" + (err && err.message ? err.message : "not loaded") + ")";
      });
  }
  // The page's items go in above the ones shown, below the button, in one step, and the reader's place does not move.
  // The live state (log, building, current, think) is saved and put back, so an answer that streams goes on.
  function insertEarlier(b, p) {
    var sLog = log, sBuilding = building, sCurrent = current, sThink = think;
    var anchor = b.nextElementSibling; // a message on the screen: where the reader is
    var top = anchor ? anchor.getBoundingClientRect().top : 0;
    var frag = document.createElement("div");
    try {
      log = frag;
      building = true;
      drawItems(p.messages || []);
    } finally {
      log = sLog;
      building = sBuilding;
      current = sCurrent;
      think = sThink;
    }
    var ref = b.nextSibling;
    while (frag.firstChild) { log.insertBefore(frag.firstChild, ref); }
    historyBefore = p.before;
    if (p.more) {
      b.disabled = false;
      b.textContent = "show earlier messages";
    } else if (b.parentNode) {
      b.parentNode.removeChild(b);
    }
    refreshReverts();
    if (anchor) { window.scrollBy(0, anchor.getBoundingClientRect().top - top); }
  }
  // thinking: a block with a spinner and the count of characters while it
  // comes; a click on it shows the text. It stops when the answer starts.
  var FRAMES = ["\u280b", "\u2819", "\u2839", "\u2838", "\u283c", "\u2834", "\u2826", "\u2827", "\u2807", "\u280f"];
  var think = null; // {box, spin, label, count, body, chars, started, timer}
  function thinkStart() {
    var box = document.createElement("div");
    box.className = "msg thinking";
    var head = document.createElement("button");
    head.type = "button";
    head.className = "think-head";
    head.setAttribute("aria-expanded", "false");
    var spin = document.createElement("span");
    spin.className = "think-spin";
    var label = document.createElement("span");
    label.textContent = "thinking";
    var count = document.createElement("span");
    count.textContent = " \u00b7 0 chars";
    head.appendChild(spin);
    head.appendChild(label);
    head.appendChild(count);
    var body = document.createElement("div");
    body.className = "think-body";
    body.hidden = true;
    // the text is drawn while it is open only (it is markdown too); a click draws what came
    var me, drawn = 0;
    function draw() {
      count.textContent = " \u00b7 " + me.chars + " chars";
      if (body.hidden || drawn === me.chars) { return; }
      drawn = me.chars;
      var top = body.scrollTop;
      body.textContent = "";
      blocks(me.raw || "", body);
      body.scrollTop = top;
      scrollEnd();
    }
    head.addEventListener("click", function () {
      body.hidden = !body.hidden;
      head.setAttribute("aria-expanded", String(!body.hidden));
      draw();
    });
    box.appendChild(head);
    box.appendChild(body);
    log.appendChild(box);
    scrollEnd();
    var i = 0;
    spin.textContent = FRAMES[0];
    var timer = setInterval(function () { i = (i + 1) % FRAMES.length; spin.textContent = FRAMES[i]; }, 90);
    think = {box: box, spin: spin, label: label, count: count, body: body, chars: 0, started: Date.now(), timer: timer, draw: draw};
    me = think;
  }
  // waiting: shown while a request has no answer yet (a model can take a while);
  // it stops at the first text, thinking or tool line, or when the turn ends
  var waitEl = document.getElementById("wait");
  var waitSpin = document.getElementById("wait-spin");
  var waitLabel = document.getElementById("wait-label");
  var waitTimer = null, waitI = 0, waitFrom = 0, waitBase = "";
  function waitTick() {
    waitI = (waitI + 1) % FRAMES.length;
    waitSpin.textContent = FRAMES[waitI];
    waitLabel.textContent = waitBase + " · " + Math.floor((Date.now() - waitFrom) / 1000) + "s";
  }
  function waitShow(label) {
    waitBase = label;
    waitFrom = Date.now();
    waitEl.hidden = false;
    if (!waitTimer) { waitTimer = setInterval(waitTick, 90); }
    waitTick();
    scrollEnd(); // the line sits below the chat, above the box: it grows the page, so the page goes to the end with it
  }
  function waitHide() {
    if (waitTimer) { clearInterval(waitTimer); waitTimer = null; }
    waitEl.hidden = true;
  }
  function thinkAdd(t) {
    waitHide();
    if (!think) { thinkStart(); }
    think.raw = (think.raw || "") + t;
    think.chars += t.length;
    drawSoon(think.draw);
  }
  // a thinking block that is over already (the history): its label, no timing
  function thinkDone(label) {
    if (!think) { return; }
    clearInterval(think.timer);
    think.spin.textContent = "\u2713";
    think.label.textContent = label;
    think = null;
  }
  function thinkEnd() {
    if (!think) { return; }
    clearInterval(think.timer);
    think.spin.textContent = "\u2713";
    think.label.textContent = "thought for " + ((Date.now() - think.started) / 1000).toFixed(1) + "s";
    think = null;
  }

  es.addEventListener("wait", function (e) {
    waitShow(JSON.parse(e.data).text);
  });
  es.addEventListener("text", function (e) {
    var t = JSON.parse(e.data).text;
    // only whitespace before the first word: nothing yet (an empty answer would take the place of the revert of its question)
    if (!current && !/\S/.test(t || "")) { return; }
    waitHide();
    if (think) { flushDraw(); thinkEnd(); }
    // the first piece at once (an answer with no text is not one yet), the rest a few times a second
    if (!current) { current = add("answer", ""); current.raw = t; drawAnswer(current); scrollEnd(); return; }
    var node = current;
    node.raw += t;
    if (!node.draw) { node.draw = function () { drawAnswer(node); scrollEnd(); }; }
    drawSoon(node.draw);
  });
  es.addEventListener("think", function (e) {
    thinkAdd(JSON.parse(e.data).text);
  });
  // what the recognizer heard: the message as the chat gets it
  es.addEventListener("heard", function (e) {
    add("user", JSON.parse(e.data).text);
  });
  // the usage of an answer is a tag on it, with a revert; without an answer of this turn, a line
  function turnAnswer() {
    for (var i = log.children.length - 1; i >= 0; i--) {
      var c = log.children[i];
      if (c.classList.contains("user")) { return null; }
      if (c.classList.contains("answer")) { return c; }
    }
    return null;
  }
  function exchangesFrom(answer) {
    // the exchange of the answer: its user message and what follows, to the end of the chat
    var kids = Array.prototype.slice.call(log.children), i = kids.indexOf(answer), u = -1;
    for (var k = i; k >= 0; k--) { if (kids[k].classList.contains("user")) { u = k; break; } }
    var from = u < 0 ? 0 : u;
    return kids.slice(from).filter(function (c) { return c.classList.contains("user"); }).length;
  }
  function revertFrom(answer) {
    var n = exchangesFrom(answer);
    fetch("/rewind", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ n: n }) }).then(function (r) {
        if (!r.ok) { return r.json().catch(function () { return {}; }).then(function (d) { add("error", d.error || "not taken out"); }); }
      }).catch(function () { add("error", "the chat does not answer"); });
  }
  // the element that holds the revert of the last exchange: the last one of it with a revert button
  function lastOwner() {
    var kids = log.children, j, lastUser = -1;
    for (j = kids.length - 1; j >= 0; j--) { if (kids[j].classList.contains("user")) { lastUser = j; break; } }
    if (lastUser < 0) { return null; }
    for (j = kids.length - 1; j >= lastUser; j--) { if (kids[j].querySelector(":scope > .tag > button.revert")) { return kids[j]; } }
    return null;
  }
  // a two-click action without a dialog: the first click says "sure?" (red) and shows a blue
  // "cancel"; the second within 4 s runs act; cancel or the time out takes the question back
  function twoClick(btn, cancel, label, act) {
    var timer = null;
    function disarm() {
      clearTimeout(timer); timer = null;
      btn.textContent = label; btn.classList.remove("armed");
      cancel.hidden = true;
    }
    btn.addEventListener("click", function () {
      if (!timer) {
        btn.textContent = "sure?"; btn.classList.add("armed");
        cancel.hidden = false;
        timer = setTimeout(disarm, 4000);
        return;
      }
      disarm();
      act();
    });
    cancel.addEventListener("click", disarm);
  }
  function makeRevert(answer, text) {
    var tag = el("div"), span = el("span"), btn = el("button");
    tag.className = "tag";
    span.textContent = text;
    btn.type = "button";
    btn.className = "revert";
    btn.textContent = "revert";
    btn.title = "take this exchange out of the chat (only the last exchange can be reverted)";
    // two clicks, no dialog: the first asks ("sure?" on the button, and a blue "cancel" next to
    // it), the second within 4 s reverts; cancel or the time out takes the question back
    var armed = null, cancel = el("button");
    cancel.type = "button";
    cancel.className = "cancel";
    cancel.textContent = "cancel";
    cancel.hidden = true;
    function disarm() {
      clearTimeout(armed); armed = null;
      btn.textContent = "revert"; btn.classList.remove("armed");
      cancel.hidden = true;
    }
    btn.addEventListener("click", function () {
      if (!armed) {
        btn.textContent = "sure?";
        btn.classList.add("armed");
        cancel.hidden = false;
        armed = setTimeout(disarm, 4000);
        return;
      }
      disarm();
      // a running answer is cancelled first: the server does that, and takes the exchange out when the turn has stopped
      if (send.disabled) { add("note", "the answer is cancelled: this exchange is taken out when it has stopped"); }
      try { revertFrom(answer); }
      catch (err) { add("error", "revert failed: " + (err && err.message ? err.message : String(err))); }
    });
    cancel.addEventListener("click", disarm);
    // redo: the same question again, a new answer. The first click shows "ok" and a "cancel"; ok takes the answer off the chat
    // and asks again (the server makes the request again on the chat as it is)
    var redo = el("button"), redoCancel = el("button"), redoArmed = null;
    redo.type = "button";
    redo.className = "redo";
    redo.textContent = "redo";
    redo.title = "take the answer out and ask the same question again (only the last exchange can be redone)";
    redoCancel.type = "button";
    redoCancel.className = "cancel";
    redoCancel.textContent = "cancel";
    redoCancel.hidden = true;
    function redoDisarm() {
      clearTimeout(redoArmed); redoArmed = null;
      redo.textContent = "redo"; redo.classList.remove("armed");
      redoCancel.hidden = true;
    }
    redo.addEventListener("click", function () {
      if (!redoArmed) {
        redo.textContent = "ok";
        redo.classList.add("armed");
        redoCancel.hidden = false;
        redoArmed = setTimeout(redoDisarm, 4000);
        return;
      }
      redoDisarm();
      try { redoFrom(answer); }
      catch (err) { add("error", "redo failed: " + (err && err.message ? err.message : String(err))); }
    });
    redoCancel.addEventListener("click", redoDisarm);
    tag.appendChild(span);
    tag.appendChild(btn);
    tag.appendChild(cancel);
    tag.appendChild(redo);
    tag.appendChild(redoCancel);
    answer.appendChild(tag);
  }
  // the redo of the last exchange: the question stays on the page, the answer (and what came after the question) goes off it,
  // and the server makes the request again
  function redoFrom(answer) {
    fetch("/redo", { method: "POST", credentials: "same-origin" }).then(function (r) {
      if (!r.ok) { return r.json().catch(function () { return {}; }).then(function (d) { add("error", d.error || "not redone"); }); }
    }).catch(function () { add("error", "the chat does not answer"); });
  }
  function addTag(answer, text) {
    makeRevert(answer, text);
    refreshReverts();
  }
  // only the last exchange of the chat can be reverted: its button is the only one enabled (not while a
  // turn runs). It is on the answer, or, when no answer follows its question (a cancelled question, or calls
  // that gave no text), on the question. A revert takes the exchange out, so the one before becomes the last.
  // The last exchange is the one a revert takes out. Its revert sits at its end: the last thing that came in
  // for it (its answer, or after a tool call the last result, a picture, or its question when nothing else
  // came). A usage line and an answer with no text do not count.
  function lastExchange() {
    var kids = log.children, j, lastUser = -1;
    for (j = kids.length - 1; j >= 0; j--) {
      if (kids[j].classList.contains("user")) { lastUser = j; break; }
    }
    if (lastUser < 0) { return null; }
    for (j = kids.length - 1; j > lastUser; j--) {
      if (kids[j].classList.contains("usage") || (kids[j].classList.contains("answer") && kids[j].textContent === "") || kids[j].classList.contains("gone")) { continue; }
      return kids[j];
    }
    return kids[lastUser];
  }
  function refreshReverts() {
    var last = lastExchange();
    var busy = send.disabled;
    // the revert of an exchange that has no answer sits at its end: the other exchanges lose theirs
    Array.prototype.forEach.call(log.children, function (kid) {
      if (kid.classList.contains("answer")) { return; } // an answer keeps its tag (with its usage)
      var tag = kid.querySelector(":scope > .tag");
      if (tag && (kid !== last || busy)) { kid.removeChild(tag); }
    });
    if (last && !busy && !last.classList.contains("answer") && !last.querySelector(":scope > .tag")) {
      makeRevert(last, "");
    }
    // enabled on the last exchange's revert, also while its answer runs (a revert asked then cancels the answer first)
    var owner = lastOwner();
    Array.prototype.forEach.call(log.querySelectorAll(".tag > button.revert, .tag > button.redo"), function (b) {
      // a redo waits for the running answer to end (a revert cancels it first)
      b.disabled = !owner || b.parentNode.parentNode !== owner || (busy && b.classList.contains("redo"));
    });
    // a restart: next to the revert of the last exchange, while a request of its turn failed (not while a turn runs)
    Array.prototype.forEach.call(log.querySelectorAll(".tag > button.restart"), function (b) { b.parentNode.removeChild(b); });
    var lastTag = last ? last.querySelector(":scope > .tag") : null;
    if (restartable && !busy && lastTag) {
      var rs = el("button");
      rs.type = "button";
      rs.className = "restart";
      rs.textContent = "restart";
      rs.title = "make the request that failed again, on the chat as it is (the tool runs before it stay)";
      rs.addEventListener("click", restartTurn);
      var rv = lastTag.querySelector("button.revert");
      lastTag.insertBefore(rs, rv ? rv.nextSibling : null);
    }
  }
  function restartTurn() {
    fetch("/restart", { method: "POST", credentials: "same-origin" }).then(function (r) {
      if (!r.ok) { return r.json().catch(function () { return {}; }).then(function (d) { add("error", d.error || "not restarted"); }); }
    }).catch(function () { add("error", "the chat does not answer"); });
  }
  es.addEventListener("usage", function (e) {
    var text = JSON.parse(e.data).text;
    var answer = turnAnswer();
    if (!answer) { add("usage", text); return; }
    addTag(answer, text);
    // the usage line comes after the answer's last text and grows the chat: the page follows it to the end, as it
    // follows the text (the scroll events come a frame late, so stick is not used here)
    scrollEnd();
  });
  // a tool line or its result is a block of its own: the next text starts a new one
  es.addEventListener("tool", function (e) {
    var d = JSON.parse(e.data);
    waitHide();
    thinkEnd();
    toolLine(d.text, d.full);
    current = null;
  });
  es.addEventListener("result", function (e) {
    waitHide();
    thinkEnd();
    var d = JSON.parse(e.data);
    if (d.output || d.full !== undefined) { resultBlock(d.text, d.full, d.output, currentSession); }
    else { add("result", d.text); }
    current = null;
  });
  // the diff of a file a tool changed: its rows (ui.pm sends them as ai::diff_rows made them)
  es.addEventListener("diff", function (e) {
    waitHide();
    thinkEnd();
    diffView(JSON.parse(e.data));
    current = null;
  });
  // a file a tool wrote: its picture or download, after the result (the session is in the event)
  es.addEventListener("file", function (e) {
    var d = JSON.parse(e.data);
    waitHide();
    thinkEnd();
    fileBlock(d.session, d.path, d.v);
    current = null;
  });
  // the text of an OCR read: its block (the text, not the note for the model), after the tool's result
  es.addEventListener("ocr", function (e) {
    var d = JSON.parse(e.data);
    waitHide();
    thinkEnd();
    ocrBlock(d.name, d.engine, d.text);
    current = null;
  });
  es.addEventListener("status", function (e) {
    add("usage", JSON.parse(e.data).text);
  });
  es.addEventListener("failed", function (e) {
    waitHide();
    if (e.data) { add("error", JSON.parse(e.data).text); }
  });
  es.addEventListener("turn", function (e) {
    var st = JSON.parse(e.data).state;
    send.disabled = st === "start";
    abort.disabled = st !== "start";
    refreshReverts();
    scrollEnd(); // the buttons of the last exchange can make its tag taller
    waitHide();
    thinkEnd();
    current = null;
  });

  // the message box starts at its two rows and grows with its text (typed, pasted or spoken), up to about ten lines or a
  // third of the visible screen; past that it scrolls. A height the user dragged stays until the box is empty again
  var TEXT_MAX = 240;
  // The text is measured in a copy nobody sees, and the box is touched only when its height is another one: a box that is
  // made small and tall again at each key makes a phone's page jump.
  var fitted = "", fitCopy = null, fitSeen = 0;
  function fitText() {
    if (text.style.height !== fitted && text.value) { return; }
    if (!fitCopy) {
      fitCopy = el("textarea");
      fitCopy.rows = text.rows;
      fitCopy.tabIndex = -1;
      fitCopy.disabled = true;
      fitCopy.setAttribute("aria-hidden", "true");
      fitCopy.style.cssText = "position:absolute;left:0;top:0;height:auto;visibility:hidden;pointer-events:none;z-index:-1";
      form.appendChild(fitCopy);
    }
    fitCopy.style.width = text.offsetWidth + "px";
    if (fitCopy.value !== text.value) { fitCopy.value = text.value; }
    // the visible screen: a small change (the keyboard's row of words) does not change the limit
    var seen = window.visualViewport ? window.visualViewport.height : window.innerHeight;
    if (Math.abs(seen - fitSeen) > 100) { fitSeen = seen; }
    var rows = fitCopy.offsetHeight;
    var need = fitCopy.scrollHeight + fitCopy.offsetHeight - fitCopy.clientHeight;
    var h = Math.min(need, Math.max(rows, Math.min(TEXT_MAX, Math.round(fitSeen / 3))));
    var want = text.value && h > rows ? h + "px" : "";
    if (want === text.style.height) { return; }
    text.style.height = want;
    fitted = text.style.height;
    scrollEnd(); // a reader at the end of the chat stays there, one that scrolled up keeps the place
  }
  text.addEventListener("input", fitText);
  var fitTimer = null;
  function fitSoon() { clearTimeout(fitTimer); fitTimer = setTimeout(fitText, 150); }
  window.addEventListener("resize", function () { scrollEnd(); }); // the keyboard made the page smaller: its end stays in view
  window.addEventListener("resize", fitSoon);
  if (window.visualViewport) { window.visualViewport.addEventListener("resize", fitSoon); }

  // Enter sends, Shift+Enter is a new line (not while an IME is composing)
  text.addEventListener("keydown", function (ev) {
    if (ev.key === "Enter" && !ev.shiftKey && !ev.isComposing) {
      ev.preventDefault();
      form.requestSubmit();
    }
  });

  form.addEventListener("submit", function (ev) {
    ev.preventDefault();
    // the mic is on, or still giving its last words: the message goes once they are in (the mic stops if it is on), as the
    // mic's own stop sends it. No error: the send is taken
    if (liveCur && !micSending) {
      if (rec) { stopRec(); } else { liveCur.sendWhenDone = true; }
      return;
    }
    if (pending.some(function (p) { return !p.path && !p.error; })) { add("error", "wait for the upload to finish"); return; }
    var files = pending.filter(function (p) { return p.path; }).map(function (p) { return p.path; });
    var s = text.value.trim();
    if (!s && !files.length) { return; }
    // the uploaded files are named in the message: the model reads them from the project
    var msg = files.length ? "Uploaded: " + files.join(", ") + (s ? "\n\n" + s : "") : s;
    stick = true; // the reader sent it: the page goes to it
    add("user", msg);
    text.value = "";
    fitText();
    pending = [];
    renderChips();
    fetch("/message", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text: msg })
    }).then(function (r) {
      if (!r.ok) { return r.json().then(function (j) { add("error", j.error || r.statusText); }); }
    }).catch(function (err) { add("error", String(err)); });
  });

  // files: "+" uploads what is picked, any kind of file, into the project's uploads/. Each shows as a chip
  // until the next message, which names the files that came through.
  var pending = [];
  var fileIn = document.getElementById("file");
  var chips = document.getElementById("chips");
  document.getElementById("attach").addEventListener("click", function () { fileIn.click(); });
  fileIn.addEventListener("change", function () {
    Array.prototype.forEach.call(fileIn.files, uploadFile);
    fileIn.value = "";
  });
  // a photo from the camera: its listener redraws it first (see photoFile), then it is uploaded like any file
  var camIn = document.getElementById("camera");
  document.getElementById("snap").addEventListener("click", function () { camIn.click(); });
  camIn.addEventListener("change", function () {
    var files = Array.prototype.slice.call(camIn.files);
    camIn.value = "";
    files.forEach(function (f) { photoFile(f).then(uploadFile); });
  });
  // A photo is drawn again in the browser, which turns it upright (the photo's rotation is applied when it is drawn), makes it at
  // most 3072 pixels on its longer side, and writes it as a JPEG: the picture a model or OCR reads, the size a phone sends it at,
  // and no location (the canvas keeps none of the photo's data). A photo the browser can not draw is sent as it is.
  function photoFile(f) {
    return new Promise(function (resolve) {
      if (typeof createImageBitmap !== "function") { resolve(f); return; }
      createImageBitmap(f, { imageOrientation: "from-image" }).then(function (bmp) {
        var k = Math.min(1, 3072 / Math.max(bmp.width, bmp.height));
        var c = document.createElement("canvas");
        c.width = Math.max(1, Math.round(bmp.width * k));
        c.height = Math.max(1, Math.round(bmp.height * k));
        c.getContext("2d").drawImage(bmp, 0, 0, c.width, c.height);
        if (bmp.close) { bmp.close(); }
        c.toBlob(function (blob) {
          if (!blob) { resolve(f); return; }
          resolve(new File([blob], f.name.replace(/\.[^.]*$/, "") + ".jpg", { type: "image/jpeg" }));
        }, "image/jpeg", 0.9);
      }).catch(function () { resolve(f); });
    });
  }
  function renderChips() {
    chips.textContent = "";
    pending.forEach(function (p) {
      var chip = document.createElement("span");
      chip.className = "chip" + (p.error ? " bad" : "");
      var name = document.createElement(p.path ? "a" : "span");
      name.textContent = p.error ? p.name + ": " + p.error : (p.path || p.name + " ...");
      if (p.path) { name.href = "/file?session=" + encodeURIComponent(p.session) + "&path=" + encodeURIComponent(p.path); name.target = "_blank"; }
      chip.appendChild(name);
      var x = document.createElement("button");
      x.type = "button";
      x.textContent = "×";
      x.title = "remove";
      x.setAttribute("aria-label", "remove " + p.name);
      x.addEventListener("click", function () { pending = pending.filter(function (q) { return q !== p; }); renderChips(); });
      chip.appendChild(x);
      chips.appendChild(chip);
    });
  }
  function uploadFile(f) {
    var p = { name: f.name, path: null, session: null, error: null };
    pending.push(p);
    renderChips();
    fetch("/upload?name=" + encodeURIComponent(f.name), {
      method: "POST",
      headers: { "Content-Type": "application/octet-stream" },
      body: f
    }).then(function (r) {
      return r.json().catch(function () { return {}; }).then(function (j) {
        if (!r.ok) { p.error = j.error || r.statusText; return; }
        p.path = j.path;
        p.session = j.session;
      });
    }).catch(function (err) { p.error = String(err); })
      .then(renderChips);
  }

  // speech: the browser records 16 kHz mono. With a recognizer that streams (the live socket of the server: rocm-inference
  // --nemotron), the words go into the message box as they are said, and the box is read-only while the mic is on; the
  // message is sent once the mic is off and its last words are in (as Enter would send it, see liveEnd). A pause while the
  // mic is on sends the message too (see listen): the mic stays on, and the next words go into a new stream. Without a
  // streaming recognizer, the recording is sent as WAV when the mic stops and the server's text goes to the chat, as before.

  // the pause that ends an utterance: a level of PAUSE_RMS or more is speech, and PAUSE_SECONDS of quiet after it ends the
  // utterance; a stream is also ended after CUT_SECONDS of audio (the server takes 120 s a stream, and the quiet counts)
  var PAUSE_SECONDS = 1.2, PAUSE_RMS = 0.01, CUT_SECONDS = 100;
  // a pause ends an utterance only after MIN_SPEECH seconds of speech (shorter sound is noise: its words are dropped). The last
  // words have LAST_WORDS seconds and twice the stream's audio. A stream that does not open in OPEN_WAIT seconds is tried once
  // more (FIRST_OPEN_WAIT for the first one, which may load the model)
  var MIN_SPEECH = 1, LAST_WORDS = 20, OPEN_WAIT = 10, FIRST_OPEN_WAIT = 30;
  // the mic's line says "transcribing, N s behind" when the speech server has LAG_SHOW seconds or more of the audio still to take
  var LAG_SHOW = 2;

  // the mic's line, under the chat: what the speech is doing (listening, or how far the transcription is behind the mic: the GPU
  // may be busy with a reply), with a cancel (cancelRec). Shown while a recording is on, or while its last words are still coming
  var micEl = document.getElementById("micstate");
  var micSpin = document.getElementById("mic-spin");
  var micLabel = document.getElementById("mic-label");
  var micTimer = null, micI = 0;
  function micLine() {
    var r = liveCur;
    if (!r || r.done) {
      if (micTimer) { clearInterval(micTimer); micTimer = null; }
      micEl.hidden = true;
      return;
    }
    var lag = r.lag >= 1 ? ", " + r.lag + " s behind" : "";
    var label;
    if (r.live === false) { label = "recording (it goes when the mic stops)"; }
    else if (r.stopping || r.ending) { label = "transcribing the last words" + lag; }
    else if (r.live === null && !r.reopened) { label = "starting the speech recognizer"; }
    else if (r.lag >= LAG_SHOW) { label = "transcribing" + lag; }
    else { label = "listening"; }
    micLabel.textContent = label;
    if (!micTimer) {
      micTimer = setInterval(function () { micI = (micI + 1) % FRAMES.length; micSpin.textContent = FRAMES[micI]; }, 90);
    }
    if (micEl.hidden) { micEl.hidden = false; scrollEnd(); }
  }
  document.getElementById("miccancel").addEventListener("click", cancelRec);

  function startRec() {
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
      add("error", "no microphone here: the page must be on localhost or https");
      return;
    }
    // the context is made by the click (a browser runs a context made on a user's gesture; one made after the permission stays
    // suspended), at the device's own rate: Firefox does not connect a stream to a context of another rate (resampled here)
    var AC = window.AudioContext || window.webkitAudioContext;
    var ctx = new AC();
    ctx.resume();
    navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: true } }).then(function (stream) {
      var src = ctx.createMediaStreamSource(stream);
      var proc = ctx.createScriptProcessor(4096, 1, 1);
      var r = {
        stream: stream, ctx: ctx, src: src, proc: proc, rate: ctx.sampleRate,
        chunks: [],                // the audio until the stream is open; the whole recording when there is no live stream
        pending: [],               // live: the audio not yet converted and sent
        live: null,                // null: opening; true: a live stream; false: none
        ws: null, endSent: false,  // live: the socket, and whether its end is sent
        stopping: false, stopTimer: 0,
        prefix: "", words: "", done: false,
        sendWhenDone: false,       // the mic was turned off by the user: the message goes when its last words are in
        ending: false,             // live: the utterance's stream is ending (its end sent, its done message not yet in)
        reopened: false,           // a stream after the first: an utterance has been sent
        voiced: false, quiet: 0,   // the sound since the last utterance: speech seen, and the samples of quiet after it
        spoken: 0,                 // the samples of speech in the utterance (a pause after less than MIN_SPEECH drops it)
        keep: true,                // the utterance of the pause just taken is sent; false: it was noise, its words go
        heard: 0,                  // the samples the current stream has taken (its limit is CUT_SECONDS)
        retries: 0, openTimer: 0,  // the opens of the stream: one more try when it does not answer in time (see openFailed)
        lag: 0                     // the seconds of audio the speech server has not taken yet (its lag message; see micLine)
      };
      proc.onaudioprocess = function (ev) {
        var data = new Float32Array(ev.inputBuffer.getChannelData(0));
        if (r.live) { r.pending.push(data); liveFlush(r, false); } else { r.chunks.push(data); }
        listen(r, data);
      };
      src.connect(proc);
      proc.connect(ctx.destination);
      rec = r;
      liveCur = r;
      mic.classList.add("rec");
      mic.setAttribute("aria-pressed", "true");
      liveOpen(r);
      micLine();
    }).catch(function (err) { ctx.close(); add("error", "microphone: " + err.message); });
  }

  function stopRec() {
    var r = rec;
    micOff(r);
    if (r.live === false) { legacySend(r); return; }
    r.stopping = true;
    r.sendWhenDone = true;
    if (r.live === true) { liveFlush(r, true); }  // (while opening, the open answer does it)
    liveStopWait(r);
    micLine();
  }

  // the microphone is off: its tracks stop, and the button is as before
  function micOff(r) {
    rec = null;
    mic.classList.remove("rec");
    mic.setAttribute("aria-pressed", "false");
    r.proc.disconnect();
    r.src.disconnect();
    r.stream.getTracks().forEach(function (t) { t.stop(); });
    r.ctx.close();
  }

  // the cancel of the mic's line: the mic goes off, the words of this utterance leave the box (it is as it was before them),
  // nothing is sent, and the socket closes, which drops the stream on the server with the audio it has not taken yet (ui.pm's
  // _live_drop). The messages the mic sent before stay sent
  function cancelRec() {
    var r = liveCur || rec;
    micAgain = false;
    if (!r) { return; }
    if (rec === r) { micOff(r); }
    r.sendWhenDone = false;
    r.chunks = [];
    r.pending = [];
    if (r.words) { dropWords(r); }
    liveEnd(r, null);
  }

  // the whole recording, as WAV, to the server (the path without a live stream)
  function legacySend(r) {
    clearTimeout(r.stopTimer);
    if (liveCur === r) { liveCur = null; }
    micLine();
    var wav = encodeWav(r.chunks.map(function (c) { return resample(c, r.rate); }), 16000);
    r.chunks = [];
    fetch("/voice", { method: "POST", headers: { "Content-Type": "audio/wav" }, body: wav }).then(function (resp) {
      if (!resp.ok) { return resp.json().then(function (j) { add("error", j.error || resp.statusText); }); }
    }).catch(function (err) { add("error", String(err)); });
  }

  // the live stream: one WebSocket for the recording (ui.pm's _ws_open). The audio goes up as binary messages in the order it
  // came; the server's messages come down: the open answer (live or not), the words as they are committed, the done message
  function liveOpen(r) {
    var ws = new WebSocket((location.protocol === "https:" ? "wss://" : "ws://") + location.host + "/voice/live");
    r.ws = ws;
    // no open answer in time: this socket is given up, and the stream is tried once more (see openFailed)
    clearTimeout(r.openTimer);
    r.openTimer = setTimeout(function () {
      if (r.ws !== ws || r.live !== null) { return; }
      r.ws = null;
      ws.close();
      openFailed(r, "the speech server did not answer");
    }, (r.reopened ? OPEN_WAIT : FIRST_OPEN_WAIT) * 1000);
    ws.onmessage = function (ev) {
      if (r.ws !== ws) { return; }  // a stream the recording has finished with (see utterDone)
      var j = null;
      try { j = JSON.parse(ev.data); } catch (err) { j = null; }
      if (!j) { liveEnd(r, "a bad message from the server"); return; }
      liveMessage(r, j);
    };
    ws.onclose = function () {
      if (r.done || r.ws !== ws || r.live === false) { return; }
      if (r.ending) { lateWords(r); return; }  // the socket closed while its last words were due
      if (r.live === null && !r.reopened) {
        // refused before its open message (the browser does not say why): the recording goes whole, as without a live stream
        clearTimeout(r.openTimer);
        r.live = false;
        add("error", "live speech: the connection failed");
        if (r.stopping) { legacySend(r); } else { micLine(); }
        return;
      }
      if (r.live === null) { openFailed(r, "the connection failed"); return; }
      liveEnd(r, "the connection closed");
    };
  }

  // the server's messages: the open answer (the audio waiting goes out with it), the words, the done message
  function liveMessage(r, j) {
    if (r.done) { return; }
    if (j.type === "open") {
      clearTimeout(r.openTimer);
      if (!j.live) {
        if (r.reopened) { liveEnd(r, j.error || "the speech server refused the stream"); return; }
        r.live = false;
        // no live stream (the server has none, 501; AI_ASR_URL is not set, 503): the recording goes whole, with no error
        if (j.code !== 501 && j.code !== 503) { add("error", "live speech: " + j.error); }
        if (r.stopping) { legacySend(r); } else { micLine(); }
        return;
      }
      r.live = true;
      r.retries = 0;
      if (liveCur === r) { r.prefix = text.value; text.readOnly = true; }
      r.pending = r.chunks;
      r.chunks = [];
      liveFlush(r, r.stopping);
      micLine();
      return;
    }
    if (j.type === "lag") {
      r.lag = j.seconds || 0;
      micLine();
      return;
    }
    if (j.type === "words" || j.type === "done") {
      r.words = j.text || "";
      if (liveCur === r) { setMessage(r); }
      if (j.type === "done") {
        if (r.ending) { utterDone(r, j.error || null); } else { liveEnd(r, j.error || null); }
      }
    }
  }

  // the audio waiting goes out as binary messages, in order; the end follows the last of it, once
  function liveFlush(r, final) {
    if (r.live !== true) { return; }
    while (r.pending.length) {
      var block = r.pending.shift();
      r.heard += block.length;
      r.ws.send(pcm16(resample(block, r.rate)));
    }
    if (final && !r.endSent) {
      r.endSent = true;
      r.ws.send(JSON.stringify({ type: "end" }));
    }
  }

  // the last words have LAST_WORDS seconds and twice the stream's audio (the speech server can run slower than the audio): its done
  // message ends the wait. Past it, lateWords
  function liveStopWait(r) {
    if (r.done) { return; }
    clearTimeout(r.stopTimer);
    r.stopTimer = setTimeout(function () { lateWords(r); }, (LAST_WORDS + 2 * r.heard / r.rate) * 1000);
  }

  // the last words did not come in time: the message goes with the words so far (a pause keeps the mic going, a stop ends it),
  // and the error says so
  function lateWords(r) {
    if (r.done) { return; }
    add("error", "live speech: the last words did not come, the message has the words so far");
    if (r.ending && !r.stopping) { utterDone(r, null); } else { liveEnd(r, null); }
  }

  // a stream that did not open (its socket closed, or no answer in time) is tried once more; then the session ends
  function openFailed(r, why) {
    clearTimeout(r.openTimer);
    if (r.done) { return; }
    if (r.retries < 1) {
      r.retries++;
      r.heard = 0;
      r.lag = 0;
      liveOpen(r);  // the audio waiting stays in the chunks, and goes out with the open answer
      return;
    }
    liveEnd(r, why);
  }

  // the pause: speech (a level of PAUSE_RMS or more), then PAUSE_SECONDS of quiet, ends the utterance; so does a stream that
  // has taken CUT_SECONDS of audio (see startRec). The mic stays on.
  function listen(r, data) {
    var i, sum = 0;
    for (i = 0; i < data.length; i++) { sum += data[i] * data[i]; }
    if (Math.sqrt(sum / data.length) >= PAUSE_RMS) { r.voiced = true; r.quiet = 0; r.spoken += data.length; } else { r.quiet += data.length; }
    if (r.live !== true || r.ending || r.stopping || r.done) { return; }
    if (r.voiced && r.quiet >= PAUSE_SECONDS * r.rate) { pauseUtter(r, r.spoken >= MIN_SPEECH * r.rate); }
    else if (r.heard >= CUT_SECONDS * r.rate) { pauseUtter(r, true); }
  }

  // the utterance ends on the server: its end goes out, and its done message (utterDone) sends the message. The audio until
  // the next stream is open waits in the chunks, and goes to that stream
  function pauseUtter(r, keep) {
    r.ending = true;
    r.keep = keep;
    liveFlush(r, true);
    r.live = null;
    liveStopWait(r);
    micLine();
  }

  // the utterance's last words are in: the message goes to the chat (as Enter sends it), and the next stream opens for the
  // words after the pause. If the mic was turned off meanwhile, the audio waiting goes with the next stream, which ends the session
  function utterDone(r, err) {
    clearTimeout(r.stopTimer);
    r.ending = false;
    var ws = r.ws;
    r.ws = null;
    if (ws) { ws.close(); }
    if (err) { liveEnd(r, err); return; }
    if (r.stopping && !r.chunks.length) { liveEnd(r, null); return; }
    if (!r.stopping) {
      if (r.keep) { sendUtter(); } else { dropWords(r); }  // too little speech for a message: noise
    }
    r.prefix = text.value;
    r.words = "";
    r.voiced = false; r.quiet = 0; r.spoken = 0; r.heard = 0; r.endSent = false; r.lag = 0;
    r.live = null;
    r.reopened = true;
    liveOpen(r);
    micLine();
  }

  // the message as the mic sends it: the submit takes it while the mic is on, and the server queues it if a reply is running
  function sendUtter() {
    if (!text.value.trim()) { return; }
    micSending = true;
    try { form.requestSubmit(); } finally { micSending = false; }
  }

  // an utterance that was only noise: its words leave the box, which is as it was before them
  function dropWords(r) {
    if (liveCur !== r) { return; }
    text.value = r.prefix;
    text.dispatchEvent(new Event("input"));
  }

  function setMessage(r) {
    var sep = r.prefix && !/\s$/.test(r.prefix) && r.words ? " " : "";
    var next = r.prefix + sep + r.words;
    if (text.value === next) { return; }
    text.value = next;
    text.dispatchEvent(new Event("input"));
  }

  // the session is over: the box is editable again, the socket is closed (an error is said here)
  function liveEnd(r, err) {
    if (r.done) { return; }
    r.done = true;
    clearTimeout(r.stopTimer);
    clearTimeout(r.openTimer);
    if (err) { add("error", "live speech: " + err); }
    if (liveCur === r) { liveCur = null; text.readOnly = false; }
    if (rec === r) { stopRec(); }
    if (r.ws) { r.ws.close(); }
    micLine();
    // the mic was turned off and its last words are in the box: the message goes, as Enter would send it (not after an error,
    // and not with an empty box)
    if (r.sendWhenDone && !err && text.value.trim()) { form.requestSubmit(); }
    // the mic was pressed while this recording was still giving its last words: the next recording starts now
    if (micAgain) { micAgain = false; startRec(); }
  }

  // to 16 kHz, per block: a whole-number ratio (48 kHz) averages each group of samples, a low-pass before the cut; another ratio is
  // interpolated linearly
  function resample(d, from) {
    if (from === 16000) { return d; }
    var k = from / 16000, i, j;
    if (Number.isInteger(k)) {
      var m = Math.floor(d.length / k), o = new Float32Array(m);
      for (i = 0; i < m; i++) {
        var s = 0;
        for (j = 0; j < k; j++) { s += d[i * k + j]; }
        o[i] = s / k;
      }
      return o;
    }
    var n = Math.floor(d.length / k), out = new Float32Array(n);
    for (i = 0; i < n; i++) {
      var x = i * k;
      j = Math.floor(x);
      var f = x - j;
      var b = j + 1 < d.length ? d[j + 1] : d[j];
      out[i] = d[j] * (1 - f) + b * f;
    }
    return out;
  }

  // 16-bit little-endian PCM of floats
  function pcm16(f) {
    var buf = new ArrayBuffer(f.length * 2), v = new DataView(buf);
    for (var i = 0; i < f.length; i++) {
      var x = Math.max(-1, Math.min(1, f[i]));
      v.setInt16(i * 2, x < 0 ? x * 0x8000 : x * 0x7fff, true);
    }
    return new Uint8Array(buf);
  }

  function joinBytes(a, b) {
    var out = new Uint8Array(a.length + b.length);
    out.set(a, 0);
    out.set(b, a.length);
    return out;
  }

  // 16-bit PCM WAV, mono
  function encodeWav(chunks, rate) {
    var n = 0;
    chunks.forEach(function (c) { n += c.length; });
    var buf = new ArrayBuffer(44 + n * 2);
    var v = new DataView(buf);
    function str(off, s) { for (var i = 0; i < s.length; i++) { v.setUint8(off + i, s.charCodeAt(i)); } }
    str(0, "RIFF"); v.setUint32(4, 36 + n * 2, true); str(8, "WAVE");
    str(12, "fmt "); v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 1, true);
    v.setUint32(24, rate, true); v.setUint32(28, rate * 2, true); v.setUint16(32, 2, true); v.setUint16(34, 16, true);
    str(36, "data"); v.setUint32(40, n * 2, true);
    var off = 44;
    chunks.forEach(function (c) {
      for (var i = 0; i < c.length; i++) {
        var x = Math.max(-1, Math.min(1, c[i]));
        v.setInt16(off, x < 0 ? x * 0x8000 : x * 0x7fff, true);
        off += 2;
      }
    });
    return new Blob([buf], { type: "audio/wav" });
  }

  // the refresh button loads the page again: the server keeps the sessions, so the chat comes back as it is
  document.getElementById("reload-btn").addEventListener("click", function () { location.reload(); });

  // --- the health panel: the figures of the machine and of the inference server (health.pm, GET /health/...). The page asks
  // the figures once a second and the history every 10 s, only while the panel is open and the tab is visible; the server
  // answers from a cache shared by the pages. The graphs are SVG drawn here (DOM nodes, no innerHTML), one time axis.
  var HNS = "http://www.w3.org/2000/svg";
  var hPanel = document.getElementById("health"), hGroup = document.getElementById("healthgroup");
  var hNote = document.getElementById("hnote"), hSpan = {"10m": 600, "day": 86400, "week": 604800}, hStepOf = {"10m": 1, "day": 60, "week": 600};
  var hOn = false, hRange = "10m", hRows = [], hModels = [], hCrashes = [], hView = null, hSkew = 0, hNowRow = null;
  var hNowAt = 0, hHistAt = 0, hNowBusy = false, hHistBusy = false, hTimer = 0, hWin = {t0: 0, t1: 1}, hCursor = null;
  var hCrashKey = "";
  var hHistEvery = {"10m": 10000, "day": 60000, "week": 300000}; // ms between two asks of the history, per range
  var HGRAPHS = {
    temp: {id: "hg-temp", lines: [["cpu_c", "CPU", "#d95f02"], ["gpu_c", "GPU", "#1b9e77"]], lo: 30, hi: 90, fmt: 1, extend: true, heat: true},
    power: {id: "hg-power", lines: [["power_w", "socket", "#d95f02"], ["gpu_w", "GPU", "#1b9e77"]], lo: 0, hi: null, fmt: 0, limit: true},
    load: {id: "hg-load", lines: [["gpu_busy", "GPU", "#1b9e77"], ["cpu_busy", "CPU", "#d95f02"]], lo: 0, hi: 100, fmt: 0},
    mem: {id: "hg-mem", lines: [["used_gb", "used", "#1b9e77"], ["total_gb", "total", "#d95f02"]], lo: 0, hi: "total", fmt: 1, dashed: "total_gb"}
  };
  var HMODEL_COLORS = ["#7570b3", "#d95f02", "#1b9e77", "#e7298a"];
  // the throttle counters (the bit mask of a row): heat is a warning, the power limit is normal under load and drawn quietly
  var H_HEAT = 1 | 16 | 32 | 64, H_LIMIT = 2 | 4 | 8;
  var H_BIT_NAMES = {1: "prochot (heat)", 2: "SPL (power limit)", 4: "fast PPT (power limit)", 8: "slow PPT (power limit)",
    16: "core heat", 32: "GPU heat", 64: "SoC heat"};
  function hBitsWords(bits, mask) {
    var out = [], b;
    for (b = 1; b <= 64; b *= 2) { if ((bits & b) && (mask & b)) out.push(H_BIT_NAMES[b]); }
    return out.join(", ");
  }

  // a row of the figures as an object by its field names, with the memory in GB (used, total); a min or max row likewise
  function hObj(fields, row) {
    var o = {}, i, v;
    if (!row) return null;
    for (i = 0; i < fields.length; i++) {
      v = row[i];
      // a figure is a number, whatever the server wrote (a string "0" is true in a test)
      if (v == null) v = null;
      else if (fields[i] !== "activity" && typeof v === "string" && v !== "" && isFinite(v)) v = Number(v);
      o[fields[i]] = v;
    }
    o.used_gb = o.mem_total != null && o.mem_avail != null ? (o.mem_total - o.mem_avail) / 1073741824 : null;
    o.total_gb = o.mem_total != null ? o.mem_total / 1073741824 : null;
    return o;
  }
  function hNum(v, d) { return v == null || !isFinite(v) ? "–" : v.toFixed(d); }
  function hNowSec() { return Date.now() / 1000 + hSkew; }
  function hClock(t, withSecs) {
    var d = new Date(t * 1000), p = function (n) { return (n < 10 ? "0" : "") + n; };
    return p(d.getHours()) + ":" + p(d.getMinutes()) + (withSecs ? ":" + p(d.getSeconds()) : "");
  }
  function hDay(t) {
    var d = new Date(t * 1000), names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
    return names[d.getDay()] + " " + d.getDate();
  }
  function hSvg(tag, attrs, parent) {
    var el = document.createElementNS(HNS, tag), k;
    for (k in attrs) { if (attrs[k] != null) el.setAttribute(k, attrs[k]); }
    if (parent) parent.appendChild(el);
    return el;
  }
  function hSvgText(x, y, s, anchor, parent) {
    var el = hSvg("text", {x: x, y: y, "text-anchor": anchor || "start"}, parent);
    el.textContent = s;
    return el;
  }

  // the rows in the window [t0, t1] as objects, sorted by time (the history is in time order already)
  function hInWindow(rows, t0, t1) {
    return rows.filter(function (o) { return o.t >= t0 && o.t <= t1; });
  }

  // the value of a line at a row, or the band's min and max (day and week)
  function hValue(o, key) { return o && o[key] != null && isFinite(o[key]) ? o[key] : null; }

  // the y domain of a graph over the window's rows (a band's min and max too): the fixed bounds, widened by the data; the
  // auto top is a round number, the memory's is its total
  function hDomain(g, rows, band) {
    var top = -Infinity, bot = Infinity, i, j, v, lo = g.lo, hi = g.hi;
    for (i = 0; i < rows.length; i++) {
      for (j = 0; j < g.lines.length; j++) {
        var key = g.lines[j][0], cands = [rows[i][key]];
        if (band && rows[i]._max) cands.push(rows[i]._max[key]);
        if (band && rows[i]._min) cands.push(rows[i]._min[key]);
        for (var c = 0; c < cands.length; c++) {
          v = cands[c];
          if (v == null || !isFinite(v)) continue;
          if (v > top) top = v;
          if (v < bot) bot = v;
        }
      }
    }
    if (top === -Infinity) top = lo + 1;
    if (g.extend && bot < lo) lo = Math.floor(bot / 10) * 10; // a temperature may go under its floor; a load or a power does not
    if (hi === "total") {
      hi = top;
    } else if (hi == null || top > hi) {
      var m = Math.pow(10, Math.floor(Math.log10(Math.max(top, 1))));
      hi = Math.ceil(top / m) * m;
      if (hi <= top) hi += m;
    }
    if (!(hi > lo)) hi = lo + 1;
    return {lo: lo, hi: hi};
  }

  // the path of a line: a gap (no value, or no sample for longer than gap seconds) starts a new run
  function hPath(rows, key, x, y, gap) {
    var d = "", prev = null, i, o, v;
    for (i = 0; i < rows.length; i++) {
      o = rows[i];
      v = hValue(o, key);
      if (v == null) { prev = null; continue; }
      if (prev && o.t - prev.t > gap) prev = null;
      d += (prev ? "L" : "M") + x(o.t).toFixed(1) + " " + y(v).toFixed(1);
      prev = o;
    }
    return d;
  }

  // the min-max band of a line: one closed shape per run, the max forward, the min back
  function hBand(rows, key, x, y, gap) {
    var d = "", run = [], i, o, a, b;
    function flush() {
      if (run.length < 2) { run = []; return; }
      var k;
      d += "M" + x(run[0].t).toFixed(1) + " " + y(run[0].mx).toFixed(1);
      for (k = 1; k < run.length; k++) d += "L" + x(run[k].t).toFixed(1) + " " + y(run[k].mx).toFixed(1);
      for (k = run.length - 1; k >= 0; k--) d += "L" + x(run[k].t).toFixed(1) + " " + y(run[k].mn).toFixed(1);
      d += "Z";
      run = [];
    }
    for (i = 0; i < rows.length; i++) {
      o = rows[i];
      a = hValue(o._max, key); b = hValue(o._min, key);
      if (a == null || b == null) { flush(); continue; }
      if (run.length && o.t - run[run.length - 1].t > gap) flush();
      run.push({t: o.t, mx: a, mn: b});
    }
    flush();
    return d;
  }

  // one graph: the axes (the time axis on the last), the bands, the lines, the crash marks and the throttle marks
  function hDrawGraph(g, rows, t0, t1, gap, showAxis) {
    var box = document.getElementById(g.id), svg = box.querySelector("svg");
    var W = Math.max(220, box.clientWidth), H = showAxis ? 132 : 108;
    var ML = 40, MR = 6, MT = 6, MB = showAxis ? 20 : 4, pw = W - ML - MR, ph = H - MT - MB;
    var dom = hDomain(g, rows, hStepOf[hRange] > 1 && !hView);
    var x = function (t) { return ML + (t - t0) / (t1 - t0) * pw; };
    var y = function (v) { return MT + (1 - (v - dom.lo) / (dom.hi - dom.lo)) * ph; };
    var i, k, v, lines = g.lines, el, tick, nl = Math.max(1, Math.min(4, Math.floor(pw / 100)));
    svg.textContent = "";
    svg.setAttribute("width", W);
    svg.setAttribute("height", H);
    // grid: three levels, the left axis only; the vertical lines of the time axis go through all graphs
    for (k = 0; k <= 2; k++) {
      v = dom.lo + (dom.hi - dom.lo) * k / 2;
      hSvg("line", {x1: ML, x2: W - MR, y1: y(v), y2: y(v), "class": "hgrid"}, svg);
      hSvgText(ML - 6, y(v) + 4, String(Math.round(v)), "end", svg);
    }
    for (k = 0; k <= nl; k++) {
      tick = ML + pw * k / nl;
      hSvg("line", {x1: tick, x2: tick, y1: MT, y2: MT + ph, "class": "hgrid", opacity: ".5"}, svg);
    }
    // the bands behind the means (day and week)
    if (hStepOf[hRange] > 1 && !hView) {
      for (i = 0; i < lines.length; i++) {
        var bd = hBand(rows, lines[i][0], x, y, gap);
        if (bd) hSvg("path", {d: bd, fill: lines[i][2], "fill-opacity": ".18", stroke: "none"}, svg);
      }
    }
    for (i = 0; i < lines.length; i++) {
      var d = hPath(rows, lines[i][0], x, y, gap);
      if (d) hSvg("path", {d: d, fill: "none", stroke: lines[i][2], "stroke-width": "1.6", "stroke-linejoin": "round",
        "stroke-dasharray": g.dashed === lines[i][0] ? "5 4" : null}, svg);
    }
    // the crashes in the window: a dashed red mark at the time of the crash's last sample
    hCrashes.forEach(function (c) {
      if (c.t >= t0 && c.t <= t1) hSvg("line", {x1: x(c.t), x2: x(c.t), y1: MT, y2: MT + ph, "class": "hcrash"}, svg);
    });
    // the throttling: a mark on the top edge where a throttle counter grew
    // heat on the temperature graph (a warning red), the power limit on the power graph (grey, small)
    if (g.heat || g.limit) {
      var mask = g.heat ? H_HEAT : H_LIMIT;
      rows.forEach(function (o) {
        var bits = Number(o.throttle) || 0;
        if (!(bits & mask)) return;
        var cx = x(o.t), big = g.heat ? 3.5 : 2.5, mark = hSvg("path", {d: "M" + (cx - big).toFixed(1) + " " + (MT + 2 * big)
          + "L" + cx.toFixed(1) + " " + MT + "L" + (cx + big).toFixed(1) + " " + (MT + 2 * big) + "Z",
          "class": g.heat ? "hheat" : "hlimit"}, svg);
        hSvg("title", {}, mark).textContent = (g.heat ? "heat throttling: " : "power limit (normal under load): ")
          + hBitsWords(bits, mask) + " at " + hClock(o.t, true);
      });
    }
    // the time axis under the last graph: five labels
    if (showAxis) {
      for (k = 0; k <= nl; k++) {
        var tt = t0 + (t1 - t0) * k / nl, anchor = k === 0 ? "start" : k === nl ? "end" : "middle";
        var lab = hSpan[hRange] > 86400 && !hView ? hDay(tt) : hClock(tt, !!hView || hRange === "10m");
        hSvgText(ML + pw * k / nl, H - 5, lab, anchor, svg);
      }
    }
    // the cursor (moved by the pointer, hidden until it is over the graph)
    hSvg("line", {x1: 0, x2: 0, y1: MT, y2: MT + ph, "class": "hcur", visibility: "hidden"}, svg).setAttribute("data-cur", "1");
  }

  // the readout of a graph: the values at a row (the latest, or the one under the pointer)
  function hReadout(g, o) {
    var box = document.getElementById(g.id), out = box.querySelector(".gread"), parts = [], i;
    for (i = 0; i < g.lines.length; i++) {
      var v = o ? hValue(o, g.lines[i][0]) : null;
      parts.push(g.lines[i][1] + " " + hNum(v, g.fmt));
    }
    var mask = g.heat ? H_HEAT : g.limit ? H_LIMIT : 0;
    if (mask && o && (Number(o.throttle) & mask)) parts.push(g.heat ? "heat throttled" : "power limit");
    out.textContent = parts.join(" · ");
  }

  // the models that ran (operator only: the page gets none otherwise): a strip under the graphs, the names listed below
  function hDrawModels(t0, t1) {
    var box = document.getElementById("hg-models"), svg = box.querySelector("svg"), names = {}, n = 0, i;
    var list = hModels.filter(function (m) { return m && m.to >= t0 && m.from <= t1; });
    box.hidden = !list.length;
    if (!list.length) return;
    var W = Math.max(220, box.clientWidth), ML = 40, MR = 6, pw = W - ML - MR;
    svg.textContent = "";
    svg.setAttribute("width", W);
    svg.setAttribute("height", 20);
    var x = function (t) { return ML + (Math.max(t0, Math.min(t1, t)) - t0) / (t1 - t0) * pw; };
    var sums = [], sumOf = {};
    list.forEach(function (m) {
      var name = m.activity || "";
      if (!(name in names)) names[name] = HMODEL_COLORS[n++ % HMODEL_COLORS.length];
      var a = x(m.from), b = x(m.to);
      hSvg("rect", {x: a.toFixed(1), y: 2, width: Math.max(1, b - a).toFixed(1), height: 16, rx: 2, fill: names[name], "fill-opacity": ".55"}, svg);
      if (b - a > 60) hSvgText(a + 4, 14, name.length > 24 ? name.slice(0, 23) + "…" : name, "start", svg).setAttribute("class", "hmodeltxt");
      if (!sumOf[name]) sums.push(sumOf[name] = {name: name, secs: 0});
      sumOf[name].secs += Math.max(0, Math.min(t1, m.to) - Math.max(t0, m.from));
    });
    // each model once, with the time it ran, the longest first: a week has hundreds of runs
    sums.sort(function (a, b) { return b.secs - a.secs; });
    document.getElementById("hmodels").textContent = sums.map(function (s) {
      return s.name + " " + (s.secs < 90 ? Math.max(1, Math.round(s.secs)) + " s" : s.secs < 5400 ? Math.round(s.secs / 60) + " min" : (s.secs / 3600).toFixed(1) + " h");
    }).join(" · ");
  }

  // the whole panel's graphs for the window: the live one (the last 10 min, day or week) or the crash's 10 s
  function hDrawAll() {
    var t0, t1, rows, gap, step = hView ? 0.2 : hStepOf[hRange];
    if (hView) { t0 = hView.t0; t1 = hView.t1; rows = hView.rows; }
    else { t1 = hNowSec(); t0 = t1 - hSpan[hRange]; rows = hInWindow(hRows, t0, t1); }
    gap = Math.max(1.5, 3 * step);
    hWin = {t0: t0, t1: t1};
    var order = ["temp", "power", "load", "mem"];
    order.forEach(function (k, i) {
      var g = HGRAPHS[k];
      hDrawGraph(g, rows, t0, t1, gap, i === order.length - 1);
      hReadout(g, hCursor == null ? hLatestIn(rows) : hAt(rows, hCursor));
    });
    hDrawModels(t0, t1);
    if (hCursorRow) hCurDraw(hCursorRow, (hCursorRow.t - t0) / (t1 - t0));
  }

  // the latest row of a window, and the row at or before time t (binary search)
  function hLatestIn(rows) { return rows.length ? rows[rows.length - 1] : null; }
  function hAt(rows, t) {
    if (!rows.length) return null;
    var lo = 0, hi = rows.length - 1;
    while (lo < hi) { var mid = (lo + hi + 1) >> 1; if (rows[mid].t <= t) lo = mid; else hi = mid - 1; }
    return rows[lo];
  }

  // the tiles: the figures now (the latest row of the server's now)
  function hTiles(o) {
    var set = function (id, v, d) { document.getElementById(id).textContent = hNum(v, d); };
    set("t-cpu", o && o.cpu_c, 1); set("t-gpu", o && o.gpu_c, 1); set("t-power", o && o.power_w, 0);
    set("t-gpuload", o && o.gpu_busy, 0); set("t-cpuload", o && o.cpu_busy, 0); set("t-mem", o && o.used_gb, 1);
    document.getElementById("s-cpu").textContent = "";
    document.getElementById("s-gpu").textContent = "";
    document.getElementById("s-power").textContent = o && o.gpu_w != null ? "GPU " + hNum(o.gpu_w, 0) + " W" : "";
    document.getElementById("s-gpuload").textContent = o && o.gpu_mhz != null ? hNum(o.gpu_mhz, 0) + " MHz" : "";
    document.getElementById("s-cpuload").textContent = o && o.cpu_busy != null ? "all cores" : "";
    document.getElementById("s-mem").textContent = o && o.total_gb != null ? "of " + hNum(o.total_gb, 0) + " GB" : "";
  }

  // the crashes: the newest first, each with its time, kind, its last figures and (operator) its activity; a click shows its last 10 s
  function hCrashList() {
    var ul = document.getElementById("hcrashes"), key = JSON.stringify(hCrashes.map(function (c) { return c.id; }));
    document.getElementById("hnocrash").hidden = hCrashes.length > 0;
    if (key === hCrashKey) return;
    hCrashKey = key;
    ul.textContent = "";
    hCrashes.forEach(function (c) {
      var li = document.createElement("li"), btn = document.createElement("button"), last = null, fl = c.last || {fields: [], rows: []};
      var rows = fl.rows || [];
      if (rows.length) last = hObj(fl.fields, rows[rows.length - 1]);
      btn.type = "button";
      btn.className = "hcrash";
      btn.setAttribute("aria-label", "show the 10 seconds before the crash at " + hClock(c.t, true));
      btn.addEventListener("click", function () { hShowCrash(c); });
      var row = document.createElement("span");
      row.className = "hcrash-row";
      var when = document.createElement("span"); when.className = "hwhen"; when.textContent = hDay(c.t) + " " + hClock(c.t, true);
      var kind = document.createElement("span"); kind.textContent = c.kind === "server" ? "server stopped" : "machine stopped";
      var fig = document.createElement("span"); fig.className = "hfig";
      fig.textContent = last ? "CPU " + hNum(last.cpu_c, 0) + " °C · GPU " + hNum(last.gpu_c, 0) + " °C · " + hNum(last.power_w, 0) + " W" : "";
      row.appendChild(when); row.appendChild(document.createTextNode(" ")); row.appendChild(kind);
      row.appendChild(document.createTextNode(" ")); row.appendChild(fig);
      if (c.activity != null && c.activity !== "") {
        var act = document.createElement("span"); act.className = "hact"; act.textContent = c.activity; row.appendChild(act);
      }
      btn.appendChild(row);
      li.appendChild(btn);
      ul.appendChild(li);
    });
  }

  function hShowCrash(c) {
    var fl = c.last || {fields: [], rows: []};
    var objs = (fl.rows || []).map(function (r) { return hObj(fl.fields, r); }).filter(Boolean);
    if (!objs.length) return;
    hView = {t0: objs[0].t, t1: Math.max(objs[objs.length - 1].t, objs[0].t + 1), rows: objs, crash: c};
    document.getElementById("hviewtext").textContent = "the 10 seconds before the " + (c.kind === "server" ? "server" : "machine") + " stopped at "
      + hClock(c.t, true);
    document.getElementById("hview").hidden = false;
    hCursor = null;
    hDrawAll();
  }
  function hBackToLive() {
    hView = null;
    document.getElementById("hview").hidden = true;
    hDrawAll();
  }

  // the note under the header: the server's reason, and the age of the figures when they are old; the time under the pointer
  // replaces it while the pointer is over a graph
  var hBaseNote = "", hBaseWarn = false, hCursorRow = null;
  function hSetNote(text, warn) { hBaseNote = text; hBaseWarn = warn; hShowNote(); }
  function hShowNote() {
    hNote.textContent = hCursorRow ? "at " + hClock(hCursorRow.t, true) : hBaseNote;
    hNote.className = !hCursorRow && hBaseWarn ? "hwarn" : "";
  }

  function hGet(path, ok, fail) {
    return fetch(path, {credentials: "same-origin", cache: "no-store"}).then(function (r) {
      return r.ok ? r.json() : Promise.reject(r.status);
    }).then(ok, fail);
  }

  function hAskNow() {
    if (hNowBusy) return;
    hNowBusy = true;
    hNowAt = Date.now();
    hGet("/health/now", function (d) { hNowBusy = false; hApplyNow(d); }, function () { hNowBusy = false; });
  }

  function hApplyNow(d) {
    if (!d.available) {
      hGroup.hidden = !!d.none; // (a server that is late, a picture's step, or being replaced: the entry stays)
      hNowRow = null;
      hSetNote(d.why || "the inference server answers no figures", true);
      if (hOn) hTiles(null);
      return;
    }
    hGroup.hidden = false;
    var row = hObj(d.fields, d.now);
    if (!row) return;
    hNowRow = row;
    hSkew = row.t - Date.now() / 1000;
    if (hRange === "10m" && (!hRows.length || row.t > hRows[hRows.length - 1].t)) hRows.push(row);
    while (hRows.length && hRows[0].t < row.t - hSpan[hRange]) hRows.shift();
    var note = d.why || "";
    if (d.age > 3) note = (note ? note + " · " : "") + "the figures are " + Math.round(d.age) + " s old";
    hSetNote(note, !!d.why || d.age > 3);
    hTiles(row);
    if (hOn) hDrawAll();
  }

  function hAskHist() {
    if (hHistBusy) return;
    hHistBusy = true;
    hHistAt = Date.now();
    var range = hRange;
    hGet("/health/history?range=" + range, function (d) {
      hHistBusy = false;
      if (range !== hRange || !d.available) return;
      var fields = d.fields || [], rows = (d.rows || []).map(function (r, i) {
        var o = hObj(fields, r);
        if (d.min && d.min[i]) o._min = hObj(fields, d.min[i]);
        if (d.max && d.max[i]) o._max = hObj(fields, d.max[i]);
        return o;
      });
      var last = rows.length ? rows[rows.length - 1].t : -Infinity;
      // the 10 minutes keep the samples of the last seconds, which the history does not have yet
      hRows = rows.concat(range === "10m" ? hRows.filter(function (o) { return o.t > last; }) : []);
      hModels = d.models || [];
      if (hOn) hDrawAll();
    }, function () { hHistBusy = false; });
    hGet("/health/crashes", function (d) {
      if (!d || !d.crashes) return;
      hCrashes = d.crashes.slice(0, 50);
      hCrashList();
    }, function () {});
  }

  // the share of the GPU the inference server may use (the operator's: everybody else gets a 403, and no slider). Asked when the
  // panel opens and every 10 s, set when the slider is let go; of several changes while one is on its way the last one is sent
  var hShareBox = document.getElementById("hshare"), hShareIn = document.getElementById("hsharein");
  var hShareOut = document.getElementById("hshareout"), hShareNote = document.getElementById("hsharenote");
  var hShareAt = 0, hShareHeld = false, hShareBusy = false, hShareNext = null, hShareSeq = 0, hShareOff = false;
  var H_SHARE_TEXT = "Less than 100% leaves compute units to other programs; the replies and pictures here get slower.";
  function hShareShow(percent) { hShareIn.value = percent; hShareOut.textContent = percent + "%"; }
  function hShareSay(text, warn) { hShareNote.textContent = text; hShareNote.className = warn ? "hsmall hwarn" : "hsmall"; }
  function hShareAsk() {
    if (hShareOff) return;
    hShareAt = Date.now();
    var seq = hShareSeq;
    hGet("/health/share", function (d) {
      if (seq !== hShareSeq || hShareHeld || hShareBusy) return; // (changed meanwhile: an old value)
      hShareBox.hidden = !d.available;
      if (d.available) { hShareShow(d.percent); hShareSay(H_SHARE_TEXT, false); }
    }, function (e) { if (e === 403) { hShareOff = true; hShareBox.hidden = true; } });
  }
  function hShareSet(percent) {
    hShareSeq++;
    if (hShareBusy) { hShareNext = percent; return; }
    hShareBusy = true;
    hShareSay("setting " + percent + "% …", false);
    fetch("/health/share", {
      method: "POST", credentials: "same-origin", headers: {"Content-Type": "application/json"}, body: JSON.stringify({percent: percent})
    }).then(function (r) { return r.json(); }).then(function (d) {
      if (!d.available) throw new Error(d.why || d.error || "no answer");
      return d.percent;
    }).then(function (p) {
      hShareBusy = false;
      if (hShareNext === null && !hShareHeld) { hShareShow(p); hShareSay(H_SHARE_TEXT, false); }
    }, function (e) {
      hShareBusy = false;
      if (hShareNext === null) { hShareSay("not set: " + e.message, true); hShareAt = Date.now(); }
    }).then(function () {
      var n = hShareNext;
      hShareNext = null;
      if (n !== null) hShareSet(n);
    });
  }
  hShareIn.addEventListener("input", function () { hShareHeld = true; hShareOut.textContent = hShareIn.value + "%"; });
  hShareIn.addEventListener("change", function () { hShareHeld = false; hShareSet(parseInt(hShareIn.value, 10)); });

  // the timer: while the panel is open and the tab is visible, the figures (1 s), the history (10 s), the window moves
  function hTick() {
    if (!hOn || document.hidden) return;
    if (Date.now() - hNowAt >= 1000) hAskNow();
    if (Date.now() - hHistAt >= hHistEvery[hRange]) hAskHist();
    if (Date.now() - hShareAt >= 10000 && !hShareHeld && !hShareBusy) hShareAsk();
    if (!hView) hDrawAll();
  }

  function hOpen() {
    hOn = true;
    hPanel.hidden = false;
    document.documentElement.style.setProperty("--head-h", document.querySelector("header").offsetHeight + "px");
    hNowAt = 0; hHistAt = 0; hShareAt = 0;
    hTick();
    clearInterval(hTimer);
    hTimer = setInterval(hTick, 1000);
  }
  function hClose() {
    hOn = false;
    hPanel.hidden = true;
    clearInterval(hTimer);
    hTimer = 0;
  }

  function hRangeSet(r) {
    if (r === hRange) return;
    hRange = r;
    hRows = [];
    hModels = [];
    hView = null;
    document.getElementById("hview").hidden = true;
    hCursor = null;
    document.querySelectorAll("#health .hrange button").forEach(function (b) {
      b.setAttribute("aria-pressed", b.getAttribute("data-range") === r ? "true" : "false");
    });
    hNowAt = 0; hHistAt = 0;
    hTick();
  }

  // the pointer (a mouse or a touch) shows the values at its time in every graph; a touch lets go after a moment
  var hHide = 0;
  function hPointer(ev) {
    var svg = ev.target.closest ? ev.target.closest("svg") : null;
    if (!svg || !svg.closest(".hgraph")) return;
    var r = svg.getBoundingClientRect(), frac = (ev.clientX - r.left - 40) / Math.max(1, r.width - 46);
    frac = Math.max(0, Math.min(1, frac));
    var t = hWin.t0 + frac * (hWin.t1 - hWin.t0), o = hAt(hView ? hView.rows : hInWindow(hRows, hWin.t0, hWin.t1), t);
    if (!o) return;
    hCursor = o.t;
    hCursorRow = o;
    hCurDraw(o, frac);
  }
  // the cursor line in each graph, the readouts at its row, and the time in the note; the axes are not drawn again
  function hCurDraw(o, frac) {
    ["temp", "power", "load", "mem"].forEach(function (k) {
      var svg = document.getElementById(HGRAPHS[k].id).querySelector("svg"), cur = svg.querySelector(".hcur");
      if (!cur) return;
      var W = parseFloat(svg.getAttribute("width")) || 220, x = 40 + frac * (W - 46);
      cur.setAttribute("x1", x.toFixed(1)); cur.setAttribute("x2", x.toFixed(1));
      cur.setAttribute("visibility", "visible");
      hReadout(HGRAPHS[k], o);
    });
    hShowNote();
  }
  function hPointerEnd(ev) {
    if (hCursor == null) return;
    if (ev.pointerType === "touch") {
      clearTimeout(hHide);
      hHide = setTimeout(hPointerClear, 1500);
    } else {
      hPointerClear();
    }
  }
  // the pointer is gone: the graphs show the latest figures again (a redraw, which also hides the cursor)
  function hPointerClear() {
    clearTimeout(hHide);
    if (hCursor == null) return;
    hCursor = null;
    hCursorRow = null;
    hShowNote();
    hDrawAll();
  }

  // availability, once at the page's load: the menu entry is there when the server answers; without a server it is not
  function hCheck() {
    hGet("/health/now", function (d) { hApplyNow(d); }, function () { hGroup.hidden = true; });
  }

  // the legends: a colour chip and the name of each series, under each graph's title
  Object.keys(HGRAPHS).forEach(function (k) {
    var leg = document.getElementById(HGRAPHS[k].id).querySelector(".gleg");
    HGRAPHS[k].lines.forEach(function (ln) {
      var span = document.createElement("span"), chip = document.createElement("i");
      chip.style.background = ln[2];
      span.appendChild(chip);
      span.appendChild(document.createTextNode(ln[1]));
      leg.appendChild(span);
    });
  });

  (function () {
    var hbtn = document.getElementById("healthopen"), menu = document.getElementById("menu"), menuBtn = document.getElementById("menu-btn");
    hbtn.addEventListener("click", function () {
      menu.classList.remove("open");
      menuBtn.setAttribute("aria-expanded", "false");
      hOpen();
    });
    document.getElementById("healthclose").addEventListener("click", hClose);
    document.getElementById("hviewback").addEventListener("click", hBackToLive);
    document.querySelectorAll("#health .hrange button").forEach(function (b) {
      b.addEventListener("click", function () { hRangeSet(b.getAttribute("data-range")); });
    });
    var graphs = document.getElementById("health");
    graphs.addEventListener("pointerdown", hPointer);
    graphs.addEventListener("pointermove", function (ev) { if (ev.pointerType !== "touch" || ev.buttons) hPointer(ev); });
    graphs.addEventListener("pointerup", hPointerEnd);
    graphs.addEventListener("pointercancel", hPointerEnd);
    graphs.addEventListener("pointerleave", function (ev) { if (ev.pointerType !== "touch") hPointerClear(); });
    document.addEventListener("keydown", function (ev) { if (ev.key === "Escape" && hOn) hClose(); });
    document.addEventListener("visibilitychange", function () { if (!document.hidden && hOn) { hNowAt = 0; hHistAt = 0; hTick(); } });
    window.addEventListener("resize", function () {
      if (!hOn) return;
      document.documentElement.style.setProperty("--head-h", document.querySelector("header").offsetHeight + "px");
      hDrawAll();
    });
    hCheck();
  })();

  // --- the live line under the message box (health.pm: GET /health/live, and the "hw" events of the event stream): the GPU load of
  // the last 10 s as a braille graph of 10 cells (two points a cell, half a second apart, the newest at the right), then the GPU
  // load, temperature and power. One line; the whole line is a button that opens the health panel. A page with the line on asks
  // for its lease when the tab is visible, every 30 s (the server keeps it 45 s); a hidden tab asks for none.
  (function () {
    var HW_CELLS = 10, HW_STEP = 0.5, HW_OLD = 5, HW_ASK = 30000;
    var HW_L = [0x40, 0x04, 0x02, 0x01], HW_R = [0x80, 0x20, 0x10, 0x08]; // the dots of a column, from the bottom up
    var hwLine = document.getElementById("hwline"), hwGraph = hwLine.querySelector(".hwg"), hwText = hwLine.querySelector(".hwn");
    var hwSw = document.getElementById("liveline"), hwCells = [], hwPts = {}, hwOn = true, hwNone = false, hwAt = 0, c, span, saved = null;
    for (c = 0; c < HW_CELLS; c++) {
      span = document.createElement("span");
      span.className = "hwc";
      span.textContent = "\u2800";
      hwGraph.appendChild(span);
      hwCells.push(span);
    }
    try { saved = localStorage.getItem("aicli-liveline"); } catch (e) { /* no storage: on */ }
    hwOn = saved !== "off";
    hwSw.checked = hwOn;
    function hwKey(t) { return Math.round(t / HW_STEP); }
    function nowServer() { return Date.now() / 1000 + hSkew; }
    // the line is shown while the server has points for it, and hidden for a server with no health route or the switch off
    function hwShow() { hwLine.hidden = !hwOn || hwNone || Object.keys(hwPts).length === 0; }
    // the 20 buckets that end at the newest one (or the last complete one by the clock): the points, or null for a gap
    function hwSlots() {
      var clock = Math.floor(nowServer() / HW_STEP) * HW_STEP - HW_STEP, newest = clock, k, out = [], t;
      for (k in hwPts) { if (hwPts[k].t > newest) newest = hwPts[k].t; }
      for (k = 0; k < 2 * HW_CELLS; k++) {
        t = newest - (2 * HW_CELLS - 1 - k) * HW_STEP;
        out.push(hwPts[hwKey(t)] || null);
      }
      return out;
    }
    // a column of a cell: the load in four levels (ceil of a quarter), at least one dot for a value; none for a gap
    function hwColumn(p, dots) {
      var lvl, bits = 0, j;
      if (!p || p.load == null) return 0;
      lvl = Math.min(4, Math.max(1, Math.ceil(p.load / 25)));
      for (j = 0; j < lvl; j++) { bits |= dots[j]; }
      return bits;
    }
    function hwPad(v, n) {
      var s = v == null ? "-" : String(Math.round(v));
      while (s.length < n) { s = " " + s; }
      return s;
    }
    function hwPaint() {
      if (hwLine.hidden) { return; }
      var slots = hwSlots(), latest = null, heat = 0, now = nowServer(), k, c2, p, load, tc, pw, w, txt;
      for (k = 0; k < slots.length; k++) {
        p = slots[k];
        if (p) { latest = p; heat |= (p.throttle || 0) & H_HEAT; }
      }
      for (c2 = 0; c2 < HW_CELLS; c2++) {
        hwCells[c2].textContent = String.fromCharCode(0x2800 | hwColumn(slots[2 * c2], HW_L) | hwColumn(slots[2 * c2 + 1], HW_R));
      }
      hwLine.classList.toggle("hwold", !latest || now - (latest.t + HW_STEP) > HW_OLD);
      hwLine.classList.toggle("hwheat", heat !== 0);
      hwLine.title = heat ? "heat throttling in the last 10 s: " + hBitsWords(heat, H_HEAT)
        : "GPU load, temperature and power of the last 10 s";
      load = latest ? latest.load : null;
      tc = latest ? latest.gpu_c : null;
      pw = latest ? latest.power_w : null;
      w = window.innerWidth;
      if (w > 600) { txt = "GPU " + hwPad(load, 3) + "% " + hwPad(tc, 3) + "\u00b0C " + hwPad(pw, 3) + " W"; }
      else if (w > 340) { txt = hwPad(tc, 2) + "\u00b0 " + hwPad(pw, 3) + "W"; }
      else { txt = hwPad(tc, 2) + "\u00b0"; }
      hwText.textContent = txt;
    }
    function hwAsk() {
      if (!hwOn || document.hidden) { return; }
      hwAt = Date.now();
      hGet("/health/live", function (d) {
        hwNone = !d.available && !!d.none;
        if (typeof d.now === "number") { hSkew = d.now - Date.now() / 1000; } // the answer's own time (fresher than /health/now's)
        (d.points || []).forEach(function (p) { hwPts[hwKey(p.t)] = p; });
        hwShow();
        hwPaint();
      }, function () { /* a failed ask: the next one comes in 30 s */ });
    }
    function hwTick() {
      if (!hwOn || document.hidden) { return; }
      if (Date.now() - hwAt >= HW_ASK) { hwAsk(); }
      hwPaint();
    }
    // the samples the server pushes (half-second buckets, no id: a page that resumes gets no old ones)
    es.addEventListener("hw", function (e) {
      var p = JSON.parse(e.data), k, key = hwKey(p.t);
      hwPts[key] = p;
      for (k in hwPts) { if (Number(k) < key - 40) { delete hwPts[k]; } }
      hwNone = false;
      hwShow();
      hwPaint();
    });
    hwLine.addEventListener("click", function () { hOpen(); });
    hwSw.addEventListener("change", function () {
      hwOn = hwSw.checked;
      try { localStorage.setItem("aicli-liveline", hwOn ? "on" : "off"); } catch (e) { /* no storage: on */ }
      hwAt = 0;
      hwShow();
      hwTick();
    });
    document.addEventListener("visibilitychange", function () { if (!document.hidden) { hwAt = 0; hwTick(); } });
    setInterval(hwTick, 500);
    hwTick();
  })();

  // the menu: the ☰ button opens it; a click outside or Escape closes it
  var menuBtn = document.getElementById("menu-btn"), menu = document.getElementById("menu");
  var menuTimer = null;
  menuBtn.addEventListener("click", function (ev) {
    ev.stopPropagation();
    var open = !menu.classList.contains("open");
    menu.classList.toggle("open", open);
    menuBtn.setAttribute("aria-expanded", String(open));
    // the agents' state is kept fresh while the menu is open
    if (open) {
      agentsLoad();
      clearInterval(menuTimer);
      menuTimer = setInterval(function () {
        if (menu.classList.contains("open")) { agentsLoad(); return; }
        clearInterval(menuTimer); menuTimer = null; // closed another way (outside click, Escape)
      }, 10000);
    }
  });
  document.addEventListener("click", function (ev) {
    if (!menu.contains(ev.target)) { menu.classList.remove("open"); menuBtn.setAttribute("aria-expanded", "false"); }
  });
  document.addEventListener("keydown", function (ev) {
    if (ev.key === "Escape") { menu.classList.remove("open"); menuBtn.setAttribute("aria-expanded", "false"); }
  });

  mic.addEventListener("click", function () {
    if (rec) { stopRec(); return; }
    // the last words of the recording before are still coming: this one starts when they are in (see liveEnd)
    if (liveCur) { micAgain = true; return; }
    startRec();
  });
  mic.disabled = true; // until the state says the recognizer is there

  abort.addEventListener("click", function () {
    fetch("/abort", { method: "POST" });
  });
  // a login on another device: a QR code of a ticket (the server makes it for this session, two minutes, once). The same link is
  // copied, never shown: pasted into the other device's browser, it logs in the same way. Errors are shown in this box, where the
  // menu is open (the chat log is under the menu on a phone).
  var qrbox = document.getElementById("qrbox"), qrimg = document.getElementById("qrimg"), qrnote = document.getElementById("qrnote");
  var qrcopy = document.getElementById("qrcopy"), qrnew = document.getElementById("qrnew"), qrurl = "";
  var qrcount = document.getElementById("qrcount"), qrTimer = 0, qrExpires = 0;
  function qrShow(text) { qrnote.textContent = text; }
  // the box as it was before the request: no code, no link, no count; a new request starts over. Also when the ticket
  // has run out (the server's validity, counted here): the person has to ask for a new code.
  function qrClose() {
    clearInterval(qrTimer); qrTimer = 0; qrExpires = 0; qrcount.textContent = "";
    qrbox.hidden = true; qrimg.removeAttribute("src"); qrimg.hidden = true; qrnote.textContent = ""; qrcopy.hidden = true; qrurl = "";
  }
  // the seconds the ticket has left, counted from the answer's arrival; at zero the box is reverted
  function qrTick() {
    var left = Math.ceil((qrExpires - Date.now()) / 1000);
    if (left <= 0) { qrClose(); return; }
    qrcount.textContent = "valid for " + left + " s";
  }
  // a text to the clipboard: the clipboard API, else a hidden field and the copy command
  function copyText(s) {
    function fallback() {
      var ta = document.createElement("textarea");
      ta.value = s; ta.setAttribute("readonly", ""); ta.style.position = "fixed"; ta.style.top = "0"; ta.style.opacity = "0";
      document.body.appendChild(ta); ta.select(); ta.setSelectionRange(0, s.length);
      var ok = false;
      try { ok = document.execCommand("copy"); } catch (e) { ok = false; }
      document.body.removeChild(ta);
      return ok ? Promise.resolve() : Promise.reject(new Error("copy refused"));
    }
    if (navigator.clipboard && navigator.clipboard.writeText) { return navigator.clipboard.writeText(s).catch(fallback); }
    return fallback();
  }
  document.getElementById("qrclose").addEventListener("click", qrClose);
  qrcopy.addEventListener("click", function () {
    copyText(qrurl).then(function () {
      qrShow("link copied: paste it into the other device's browser, then confirm there");
    }, function () {
      qrShow("the link could not be copied here: scan the code with the phone instead");
    });
  });
  qrnew.addEventListener("click", function () {
    var btn = this;
    btn.disabled = true;
    clearInterval(qrTimer); qrTimer = 0; qrcount.textContent = "";
    qrimg.removeAttribute("src"); qrimg.hidden = true; qrcopy.hidden = true; qrurl = "";
    qrShow("making the code...");
    qrbox.hidden = false;
    qrbox.scrollIntoView({ block: "nearest" });
    fetch("/auth/qr/new", { method: "POST", credentials: "same-origin" }).then(function (r) {
      if (!r.ok) { return r.text().then(function (t) { qrShow(t.trim() || ("no code (" + r.status + ")")); }); }
      return r.json().then(function (d) {
        qrimg.src = "data:image/svg+xml;base64," + btoa(d.svg);
        qrimg.hidden = false;
        qrurl = d.url || "";
        qrShow("scan it with the phone, then confirm there");
        qrcopy.hidden = !qrurl;
        qrExpires = Date.now() + d.ttl * 1000;
        clearInterval(qrTimer); qrTimer = setInterval(qrTick, 500); qrTick();
      });
    }).catch(function () { qrShow("the chat does not answer"); }).then(function () {
      btn.disabled = false;
      qrbox.scrollIntoView({ block: "nearest" });
    });
  });
  // the two-step login of this account, set up on the page (no terminal, no e-mail): the other-device login
  // needs it, so without one that button is greyed out and the set-up is next to it. GET /auth/me tells the
  // state; the set-up needs a sign-in of the last few minutes (the server refuses an older one, and says so).
  var totpnew = document.getElementById("totpnew"), totpbox = document.getElementById("totpbox");
  var totpnote = document.getElementById("totpnote"), totpimg = document.getElementById("totpimg");
  var totpsecret = document.getElementById("totpsecret"), totpform = document.getElementById("totpform");
  var totpcode = document.getElementById("totpcode"), totpconfirm = document.getElementById("totpconfirm");
  var twofanote = document.getElementById("twofanote");
  function twoFactorState(on) {
    qrnew.disabled = !on;
    totpnew.hidden = on;
    twofanote.hidden = on;
  }
  function totpShow(text) { totpnote.textContent = text; }
  // the set-up box as it was before: no code, no secret, no form
  function totpBoxClose() {
    totpbox.hidden = true; totpimg.removeAttribute("src"); totpimg.hidden = true;
    totpsecret.textContent = ""; totpsecret.hidden = true; totpform.hidden = true; totpcode.value = ""; totpnote.textContent = "";
  }
  document.getElementById("totpclose").addEventListener("click", totpBoxClose);
  fetch("/auth/me", { credentials: "same-origin" }).then(function (r) {
    return r.ok ? r.json() : null;
  }).then(function (me) {
    // no answer leaves the other-device button greyed out: the server refuses it without the second step anyway
    if (me) { twoFactorState(me.totp === true); }
  }).catch(function () { /* no answer: greyed out */ });
  totpnew.addEventListener("click", function () {
    var btn = this;
    btn.disabled = true;
    totpBoxClose();
    totpbox.hidden = false;
    totpShow("making the set-up...");
    totpbox.scrollIntoView({ block: "nearest" });
    fetch("/auth/totp/setup", { method: "POST", credentials: "same-origin" }).then(function (r) {
      if (!r.ok) {
        return r.text().then(function (t) {
          var text = t.trim() || ("no set-up (" + r.status + ")");
          if (r.status === 403) {
            text = "your sign-in is too old for the set-up, which needs one from the last few minutes: sign in again, then press set up two-step login";
          }
          totpShow(text);
        });
      }
      return r.json().then(function (d) {
        totpimg.src = "data:image/svg+xml;base64," + btoa(d.svg);
        totpimg.hidden = false;
        totpsecret.textContent = d.secret; totpsecret.hidden = false;
        totpform.hidden = false;
        totpShow("scan the code with the authenticator app (or type the secret), then type the 6 digits it shows");
        totpcode.focus();
      });
    }).catch(function () { totpShow("the chat does not answer"); }).then(function () {
      btn.disabled = false;
      totpbox.scrollIntoView({ block: "nearest" });
    });
  });
  function totpConfirm() {
    var code = totpcode.value.trim();
    if (!/^[0-9]{6}$/.test(code)) { totpShow("type the 6 digits the app shows"); totpcode.focus(); return; }
    totpconfirm.disabled = true;
    fetch("/auth/totp/confirm", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ code: code }) }).then(function (r) {
      if (r.ok) {
        twoFactorState(true);
        totpform.hidden = true; totpsecret.hidden = true; totpimg.hidden = true;
        totpShow("two-step login is on for this account: another device can log in now");
        return;
      }
      return r.text().then(function (t) {
        totpShow(t.trim() || ("no answer (" + r.status + ")"));
        if (r.status === 400 || r.status === 403 || r.status === 409) { totpform.hidden = true; }
        else { totpcode.select(); }
      });
    }).catch(function () { totpShow("the chat does not answer"); }).then(function () {
      totpconfirm.disabled = false;
    });
  }
  totpconfirm.addEventListener("click", totpConfirm);
  totpcode.addEventListener("keydown", function (e) { if (e.key === "Enter") { e.preventDefault(); totpConfirm(); } });
  // the current session gets another name (letters, digits, . _ -); the page follows the server's events
  // rename: the new name is in the box of the session row (no dialog), then rename
  document.getElementById("renamesession").addEventListener("click", function () {
    if (!sessCur) { add("error", "there is no session to rename: make one first"); return; }
    var to = newsession.value.trim();
    if (!to) { add("error", "type the new name in the box above, then rename"); return; }
    if (to === sessCur) { add("error", "that is its name already"); return; }
    fetch("/session/rename", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name: sessCur, to: to }) }).then(function (r) {
        if (r.ok) { newsession.value = ""; return; }
        return r.json().catch(function () { return {}; }).then(function (d) { add("error", d.error || "not renamed"); });
      }).catch(function () { add("error", "the chat does not answer"); });
  });
  // delete: "sure?" (red) and a blue "cancel" beside it, no dialog; the second click within 4 s goes
  twoClick(document.getElementById("delsession"), document.getElementById("delsession-cancel"), "delete", function () {
    if (!sessCur) { add("error", "there is no session to delete"); return; }
    fetch("/session/delete", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name: sessCur }) }).then(function (r) {
        if (!r.ok) { return r.json().catch(function () { return {}; }).then(function (d) { add("error", d.error || "not deleted"); }); }
      }).catch(function () { add("error", "the chat does not answer"); });
  });
  // the login ends here (the session is revoked at the auth service); the login page after it. location.replace,
  // so the chat is not kept in the history: back after a logout does not show the chat again
  document.getElementById("logout").addEventListener("click", function () {
    fetch("/auth/logout", { method: "POST", credentials: "same-origin" })
      .catch(function () { /* the page goes to the login anyway */ })
      .then(function () { location.replace("/login.html"); });
  });
})();
