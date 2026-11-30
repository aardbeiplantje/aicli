// Syntax highlighting of the code blocks on the page. The rules are those of highlight.pm (the
// terminal and the diffs): t/160_highlight.t runs this file in node and checks that both give the
// same tokens. It is inlined into the page (ui.pm), and it only builds data: the page makes the
// DOM nodes. tokens(lang, text) gives [class, text] pairs whose texts join back to text; the classes
// are com, str, num, kw and var, '' is plain text.
var highlight = (function () {
  var ALIAS = {
    c: "c", h: "c", cc: "c", cpp: "c", cxx: "c", hpp: "c", hh: "c", hxx: "c", "c++": "c", cplusplus: "c",
    go: "go",
    rs: "rust", rust: "rust",
    js: "javascript", mjs: "javascript", cjs: "javascript", jsx: "javascript", ts: "javascript",
    tsx: "javascript", javascript: "javascript", typescript: "javascript",
    pl: "perl", pm: "perl", t: "perl", perl: "perl",
    py: "python", python: "python", py3: "python",
    sh: "shell", bash: "shell", zsh: "shell", shell: "shell",
    json: "json"
  };
  var WORDS = {
    c: "auto break case char const continue default do double else enum extern float for goto if inline int long " +
       "register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while " +
       "bool class namespace public private protected template typename using new delete nullptr true false NULL " +
       "virtual override constexpr try catch throw operator this const_cast static_cast dynamic_cast reinterpret_cast",
    go: "break case chan const continue default defer else fallthrough for func go goto if import interface map " +
        "package range return select struct switch type var nil true false iota",
    rust: "as break const continue crate else enum extern false fn for if impl in let loop match mod move mut pub " +
          "ref return self Self static struct super trait true type unsafe use where while async await dyn",
    javascript: "break case catch class const continue debugger default delete do else export extends finally for " +
                "function if import in instanceof let new return super switch this throw try typeof var void while with yield " +
                "async await of true false null undefined interface type enum implements readonly",
    perl: "my our local sub package use no require if elsif else unless while until for foreach return print printf " +
          "sprintf die eval do last next redo and or not defined undef ref bless wantarray __PACKAGE__ qw",
    python: "and as assert async await break class continue def del elif else except finally for from global if " +
            "import in is lambda nonlocal not or pass raise return try while with yield None True False self",
    shell: "if then else elif fi case esac for while until do done in function select return local export readonly " +
           "unset shift exit break continue",
    json: "true false null"
  };
  var SPEC = {
    c: {line: ["//"], block: ["/*", "*/"], quotes: ["\"", "'"]},
    go: {line: ["//"], block: ["/*", "*/"], quotes: ["\"", "'", "`"], multi: "`"},
    rust: {line: ["//"], block: ["/*", "*/"], quotes: ["\"", "'"]},
    javascript: {line: ["//"], block: ["/*", "*/"], quotes: ["\"", "'", "`"], multi: "`"},
    perl: {line: ["#"], quotes: ["\"", "'"], vr: /[$@%]#?[A-Za-z_][A-Za-z0-9_]*/y},
    python: {line: ["#"], quotes: ["\"", "'"], triple: true},
    shell: {line: ["#"], quotes: ["\"", "'"], vr: /\$[A-Za-z_][A-Za-z0-9_]*/y},
    json: {quotes: ["\""]}
  };
  var KW = {};
  Object.keys(WORDS).forEach(function (k) {
    var set = Object.create(null);
    WORDS[k].split(" ").forEach(function (w) { set[w] = true; });
    KW[k] = set;
  });
  var WORD = /[A-Za-z_][A-Za-z0-9_]*/y;
  var NUM = /0[xX][0-9a-fA-F_]+|[0-9][0-9_]*(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?/y;

  // the language of a name: a fence's tag (its first word), or an extension; null when unknown
  function language(name) {
    if (name == null) { return null; }
    var x = String(name).toLowerCase().replace(/\s[\s\S]*$/, "");
    if (Object.prototype.hasOwnProperty.call(ALIAS, x)) { return ALIAS[x]; }
    return null;
  }

  function tokens(lang, text) {
    text = text == null ? "" : String(text);
    var spec = (lang && Object.prototype.hasOwnProperty.call(SPEC, lang)) ? SPEC[lang] : null;
    if (!spec) { return text.length ? [["", text]] : []; }
    var out = [];
    function add(cls, t) {
      if (!t.length) { return; }
      if (out.length && out[out.length - 1][0] === cls) { out[out.length - 1][1] += t; }
      else { out.push([cls, t]); }
    }
    var len = text.length, p = 0, re, m;
    var kw = KW[lang];
    outer: while (p < len) {
      if (spec.block && text.substr(p, spec.block[0].length) === spec.block[0]) {
        var end = text.indexOf(spec.block[1], p + spec.block[0].length);
        end = end < 0 ? len : end + spec.block[1].length;
        add("com", text.slice(p, end));
        p = end;
        continue;
      }
      if (spec.line) {
        for (var k = 0; k < spec.line.length; k++) {
          var mark = spec.line[k];
          if (text.substr(p, mark.length) === mark) {
            var eol = text.indexOf("\n", p);
            eol = eol < 0 ? len : eol;
            add("com", text.slice(p, eol));
            p = eol;
            continue outer;
          }
        }
      }
      var c = text.charAt(p);
      if (spec.quotes.indexOf(c) >= 0) {
        var stop;
        if (spec.triple && text.substr(p, 3) === c + c + c) {
          var close = text.indexOf(c + c + c, p + 3);
          stop = close < 0 ? len : close + 3;
        } else {
          var multi = spec.multi === c, i = p + 1;
          while (i < len) {
            var d = text.charAt(i);
            if (d === "\\") { i += 2; continue; }
            if (d === c) { i++; break; }
            if (d === "\n" && !multi) { break; }
            i++;
          }
          stop = i > len ? len : i;
        }
        add("str", text.slice(p, stop));
        p = stop;
        continue;
      }
      if (spec.vr) {
        spec.vr.lastIndex = p;
        m = spec.vr.exec(text);
        if (m) { add("var", m[0]); p += m[0].length; continue; }
      }
      WORD.lastIndex = p;
      m = WORD.exec(text);
      if (m) {
        add(kw[m[0]] ? "kw" : "", m[0]);
        p += m[0].length;
        continue;
      }
      NUM.lastIndex = p;
      m = NUM.exec(text);
      if (m) { add("num", m[0]); p += m[0].length; continue; }
      add("", c);
      p++;
    }
    return out;
  }

  return {tokens: tokens, language: language};
})();
if (typeof module !== "undefined") { module.exports = highlight; }
