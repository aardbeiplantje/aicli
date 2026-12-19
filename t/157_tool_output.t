#!/usr/bin/perl
# A tool's output on the web page: its line (the size), and the whole output on a click. A short output is in the event; a long one
# is kept in the session's outputs/ folder and fetched by its id. The model gets its own cut copy, as before.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

TestAI::setup(AI_TOOL_CALLS => 'native');
my $dir = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
$ai::AI_SESSION_DIR = $dir;

# the line of an output
is(ai::output_summary("a\nb\n", 0), "  output: 2 lines, 4 bytes", 'two lines, four bytes');
is(ai::output_summary("one", 0), "  output: 1 line, 3 bytes", 'one line without a newline');
is(ai::output_summary("", 0), "  output: 0 lines, 0 bytes", 'an empty output');
is(ai::output_summary("x\n", 1), "  error: 1 line, 2 bytes", 'an error is named so');
is(ai::output_summary("y" x 2048, 0), "  output: 1 line, 2.0 KB", 'a long line is in KB');

# a short output: in the event, no file
{
    local $::ORIG_ENV{AI_TOOL_INLINE} = 100;
    my ($sum, $inline, $id) = ai::output_view("hello\nworld\n", 0, 'call_1');
    is($sum, "  output: 2 lines, 12 bytes", 'a short output: its line');
    is($inline, "hello\nworld\n", '  its whole text is inline');
    ok(!defined $id, '  and no id: nothing is kept');
    ok(!-d "$dir/outputs", '  no outputs folder is made');
}

# a long output: kept whole in the session, the page gets the id
{
    local $::ORIG_ENV{AI_TOOL_INLINE} = 100;
    my $text = join('', map {"line $_ of the output\n"} 1 .. 40);
    my ($sum, $inline, $id) = ai::output_view($text, 0, 'call_2');
    is($sum, "  output: 40 lines, ".length($text)." bytes", 'a long output: its line (under 1 KB: in bytes)');
    ok(!defined $inline, '  not inline');
    is($id, 'call_2', '  its id is the call id');
    ok(-f "$dir/outputs/call_2.txt", '  the whole output is kept in the outputs folder');
    open(my $h, '<:raw', "$dir/outputs/call_2.txt") or die $!;
    local $/;
    my $kept = <$h>;
    close $h;
    is($kept, $text, '  the same bytes as the output');
}

# a long output with no key cannot be kept: nothing is inline and no id is given
{
    local $::ORIG_ENV{AI_TOOL_INLINE} = 10;
    my ($sum, $inline, $id) = ai::output_view("x" x 50, 0, undef);
    ok(!defined $inline, 'no key and too long: not inline');
    ok(!defined $id, '  and no id');
    like($sum, qr/output: 1 line, 50 bytes/, '  the line still says its size');
}

# the kept copy is cut in the middle past AI_TOOL_OUTPUT_MAX
{
    local $::ORIG_ENV{AI_TOOL_INLINE} = 10;
    local $::ORIG_ENV{AI_TOOL_OUTPUT_MAX} = 100;
    my ($sum, $inline, $id) = ai::output_view("a" x 60 . "b" x 60, 0, 'call_3');
    is($id, 'call_3', 'a huge output is kept');
    open(my $h, '<:raw', "$dir/outputs/call_3.txt") or die $!;
    local $/;
    my $kept = <$h>;
    close $h;
    like($kept, qr/\Aa{50}\n\[\.\.\. 20 bytes cut to keep the output file small \.\.\.\]\nb{50}\z/, 'the middle is cut, the ends are kept');
}

# the key: a call's id, with only the characters a file name and a route take
is(ai::output_key('toolu_01A-b'), 'toolu_01A-b', 'a call id is the key');
is(ai::output_key('../x/y.z'), '___x_y_z', 'other characters become _');
like(ai::output_key(undef), qr/\At\d+_\d+_\d+\z/, 'no id: a new key');
isnt(ai::output_key(undef), ai::output_key(undef), '  and each new key is different');

done_testing();
