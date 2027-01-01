#!/usr/bin/perl
# syntax highlighting (highlight.pm): the tokens of the languages, the lines, the languages of the names
# and tags; the diffs of the changes as rows and as the terminal draws them (ai.pm diff_rows, format_diff),
# and the page's `diff` event (show_changes with an event sink). The page's copy of the rules
# (ai/ui/highlight.js) gives the same tokens as this one: checked in node when it is installed.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Page;
use File::Temp ();
use Cwd ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;
use highlight;

my $ui_js = Cwd::abs_path("$FindBin::Bin/../ai/ui/highlight.js"); # before the setup, which moves to its own directory
my $index_html = Cwd::abs_path("$FindBin::Bin/../ai/ui/index.html");
my $tmp = TestAI::setup();

sub texts { join '|', map { "[$_->[0]]$_->[1]" } @{$_[0]} }

# the languages: the tag of a fence, the extension of a file name
is(highlight::language('perl'), 'perl', 'language: a tag');
is(highlight::language('pm'), 'perl', 'language: an extension');
is(highlight::language('lib/Foo.pm'), 'perl', 'language: a file name');
is(highlight::language('Src/Main.C'), 'c', 'language: the extension, upper case');
is(highlight::language('c++'), 'c', 'language: c++ is c');
is(highlight::language('ts'), 'javascript', 'language: typescript is javascript');
is(highlight::language('python'), 'python', 'language: python');
is(highlight::language('bash extra words'), 'shell', 'language: the first word of a tag');
is(highlight::language('Makefile'), undef, 'language: a name with no known extension');
is(highlight::language(''), undef, 'language: none');
is(highlight::language(undef), undef, 'language: undef');

# the tokens: the classes of each language, and the texts join back to the text (nothing lost)
my @samples = (
    [perl => q{my $x = $#list + 0x1F; # note "hi"}],
    [perl => qq{print "a \\"q\\" b"; \@list = (\$_, %hash);}],
    [python => qq{def f(x):\n    """doc\n    more"""\n    return None  # c\nx = 'it'}],
    [javascript => qq{let s = `a\${b}\nc`; /* c\n d */ return 1.5e3; "q\\"x" // z\n}],
    [shell => qq{echo "\$HOME" \$x # x\nif true; then echo 'a'; fi}],
    [json => qq{{"a": true, "b": 2, "c": null}}],
    [c => qq{int x = 0; // y\nchar *p = "s\\n"; /* b */ unsigned long n = 0xFFu;}],
    [go => qq{x := `raw\nline`; func f() { return nil }}],
    [rust => qq{fn main() { let mut x: u8 = 3; 'a: loop { break 'a; } }}],
    [perl => "no code\nat all"],
    [nosuch => "plain text, not a language"],
);
for my $s (@samples) {
    my ($lang, $text) = @$s;
    my $toks = highlight::tokens($lang, $text);
    is(join('', map { $_->[1] } @$toks), $text, "tokens of $lang: the text back");
}

is(texts(highlight::tokens('perl', q{my $x = $#list + 0x1F; # note})),
    '[kw]my|[] |[var]$x|[] = |[var]$#list|[] + |[num]0x1F|[]; |[com]# note',
    'perl: keyword, variables, a hex number, a comment');
is(texts(highlight::tokens('python', qq{def f():\n    """a\n    b"""\n})),
    "[kw]def|[] f():\n    |[str]\"\"\"a\n    b\"\"\"|[]\n",
    'python: a triple-quoted string runs over its lines');
is(texts(highlight::tokens('javascript', q{let s = `a${b}`; /* c */ 1.5e3})),
    '[kw]let|[] s = |[str]`a${b}`|[]; |[com]/* c */|[] |[num]1.5e3',
    'javascript: template string, block comment, number');
is(texts(highlight::tokens('shell', q{echo "$HOME" # x})),
    '[]echo |[str]"$HOME"|[] |[com]# x',
    'shell: a string with a variable, a comment');
is(texts(highlight::tokens('json', q{{"a": true}})),
    '[]{|[str]"a"|[]: |[kw]true|[]}',
    'json: a key, a keyword');
is(texts(highlight::tokens('c', q{x = "a\"b" // y})),
    '[]x = |[str]"a\"b"|[] |[com]// y',
    'c: an escaped quote does not end the string');
is(texts(highlight::tokens('go', qq{x := `r\nq`})),
    '[]x := |[str]`r'."\n".'q`',
    'go: a raw string runs over lines');
is(texts(highlight::tokens('perl', q{'open quote})),
    "[str]'open quote",
    'an unclosed string runs to the end of the line only');
is_deeply(highlight::tokens('perl', ''), [], 'no text, no tokens');
is_deeply(highlight::tokens(undef, "x"), [['', 'x']], 'no language: the text, plain');

# the lines: the tokens split at the newlines, a token over lines in each of them
{
    my $lines = highlight::lines(highlight::tokens('python', qq{x = """a\nb"""\ny}));
    is(scalar(@$lines), 3, 'lines: three lines');
    is(texts($lines->[1]), '[str]b"""', 'lines: the rest of the string on the second line');
    is(texts($lines->[2]), '[]y', 'lines: the third line');
}

# the terminal colours: a class has its escape, plain text has none
like(highlight::ansi('kw'), qr/^\e\[/, 'ansi: a keyword has an escape');
is(highlight::ansi(''), '', 'ansi: plain text has none');
is(highlight::ansi('nosuch'), '', 'ansi: an unknown class has none');

# the diffs: the rows, with the tokens of their own file
{
    my ($rows, $added, $removed) = ai::diff_rows("my \$a = 1;\n", "my \$a = 2;\n", path => 'a.pl');
    is($added, 1, 'diff rows: one added line');
    is($removed, 1, 'diff rows: one removed line');
    my @lines = grep { $_->{op} ne '@@' } @$rows;
    my ($minus) = grep { $_->{op} eq '-' } @lines;
    my ($plus) = grep { $_->{op} eq '+' } @lines;
    is(texts($minus->{t}), '[kw]my|[] |[var]$a|[] = |[num]1|[];', 'diff rows: the removed line by the old text');
    is(texts($plus->{t}), '[kw]my|[] |[var]$a|[] = |[num]2|[];', 'diff rows: the added line by the new text');
}
{
    my ($rows) = ai::diff_rows("a\n", "a\n");
    is_deeply($rows, [], 'diff rows: no rows for no change');
}
{
    my ($rows) = ai::diff_rows(undef, "x = 1\n", path => 'x.txt');
    my ($add) = grep { $_->{op} eq '+' } @$rows;
    ok($add, 'diff rows: a new file, its lines added');
    is_deeply($add->{t}, [['', 'x = 1']], 'diff rows: a language with no highlighting is plain');
}
{
    # a long file with one change in the middle: a gap is marked with its line number
    my $old = join('', map { "line $_\n" } 1 .. 30);
    (my $new = $old) =~ s/line 15\n/changed 15\n/;
    my ($rows) = ai::diff_rows($old, $new, path => 'x.txt');
    my @hunks = grep { $_->{op} eq '@@' } @$rows;
    is(scalar(@hunks), 1, 'diff rows: one hunk for one change');
    is($hunks[0]{ln}, 13, 'diff rows: the hunk starts at the old line that is first shown');
    my ($rows2) = ai::diff_rows($old, $new, path => 'x.txt', max => 2);
    is($rows2->[-1]{op}, '...', 'diff rows: a row that says the diff goes on, after the maximum');
}

# the terminal draws the rows: the markers coloured, the code in the classes' colours
{
    my ($text, $added, $removed) = ai::format_diff("my \$a = 1;\n", "my \$a = 2;\n", path => 'a.pl');
    like($text, qr/\e\[38;5;75mmy\e\[0m/, 'format: a keyword of the code in its colour');
    like($text, qr/\e\[0;31m- /, 'format: the removed marker is red');
    like($text, qr/\e\[0;32m\+ /, 'format: the added marker is green');
    is("$added/$removed", "1/1", 'format: the counts');
    my ($plain) = ai::format_diff("a\n", "a\nb\n");
    unlike($plain, qr/\e\[38;5;/, 'format: a file with no language has no syntax colours');
}

# the page: the changes go out as `diff` events (rows, not text), a binary file as its name
{
    my @events;
    local $ai::EVENT_SINK = sub { push @events, [@_] };
    @tools::CHANGES = (
        {path => 'a.pl', old => "print 1;\n", new => "print 2;\n", binary => 0},
        {path => 'pic.png', old => undef, new => "\x89PNG\x00\x01", binary => 1},
    );
    ai::show_changes(sub { fail('the page gets no printed text for a diff') });
    is(scalar(@events), 2, 'page: one event for each change');
    is($events[0][0], 'diff', 'page: the event is a diff');
    my $d = $events[0][1];
    is($d->{path}, 'a.pl', 'page: the path');
    is($d->{added} . '/' . $d->{removed}, '1/1', 'page: the counts');
    ok(!$d->{new}, 'page: not a new file');
    is_deeply(((grep { $_->{op} eq '-' } @{$d->{rows}})[0])->{t}, [['kw', 'print'], ['', ' '], ['num', '1'], ['', ';']],
        'page: the removed row has its tokens');
    is($events[1][1]{binary}, 1, 'page: a binary file is named, with no rows');
    is($events[1][1]{new}, 1, 'page: a new binary file says so');
}

# the page's copy of the rules gives the same tokens as this module (node, when it is installed)
{
    my ($node) = grep { -x } map { "$_/node" } split /:/, $ENV{PATH} // '';
    if (!$node) {
        skip "node is not installed: the page's highlighter is not compared", 1;
    } else {
        my $dir = File::Temp::tempdir(CLEANUP => 1);
        my $rows = [map { [$_->[0], $_->[1], highlight::tokens($_->[0], $_->[1])] } @samples];
        open(my $fh, '>', "$dir/perl.json") or die "$dir/perl.json: $!";
        print {$fh} $::JSON->encode($rows);
        close($fh);
        open(my $sf, '>', "$dir/compare.js") or die "$dir/compare.js: $!";
        print {$sf} "const h = require(".$::JSON->encode($ui_js).");\n";
        print {$sf} <<'JS';
const fs = require('fs');
const rows = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
let bad = 0;
for (const [l, t, perl] of rows) {
  const js = h.tokens(l, t);
  if (JSON.stringify(js) !== JSON.stringify(perl)) { bad++; console.log('differ: ' + l + ' ' + JSON.stringify(t)); }
}
for (const [tag, want] of [['perl', 'perl'], ['py', 'python'], ['js', 'javascript'], ['c++', 'c'], ['nosuch', null], ['', null]]) {
  if (h.language(tag) !== want) { bad++; console.log('language differs: ' + tag); }
}
console.log(bad ? bad + ' differ' : 'agree');
process.exit(bad ? 1 : 0);
JS
        close($sf);
        my $status = system($node, "$dir/compare.js", "$dir/perl.json");
        is($status, 0, "the page's highlighter agrees with this one");
    }
}

# the page has the highlighter and the diff's event
{
    my $html = Page::text($index_html); # with its script
    like($html, qr{<script src="/highlight\.js"></script>\n<script src="/app\.js"></script>}, 'page: the highlighter is loaded before the script that uses it');
    like($html, qr/addEventListener\("diff"/, 'page: a diff event is drawn');
    like($html, qr/highlight\.language\(tag\)/, 'page: a code block is coloured by its tag');
}

done_testing();
