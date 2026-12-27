#!/usr/bin/perl
# strength_check: stl-strength (stl-slicer) for a part in use, as a job. A stand-in program logs its arguments and
# answers JSON with its files; a refusal (exit 2) is the error; the tool's own checks come before anything runs.
# Its own gate (AI_STL_STRENGTH, else stl-strength on the PATH), independent of stl2goo. With STL_STRENGTH set to the
# real program, a small box with a fixed face and a load goes through (about a second).
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;
use File::Temp ();

sub exec_tool { return TestAI::finish_job(ai::execute_tool(@_)) }
sub write_file { my ($p, $b) = @_; open(my $h, '>:raw', $p) or die "$p: $!"; print {$h} $b; close $h; return $p }
sub slurp { my ($p) = @_; open(my $h, '<:raw', $p) or return ''; local $/; my $c = <$h>; close $h; return $c }

# the stand-in: its arguments to ./stub.log (one per line); a refusal when an argument says "refuse"; files otherwise
my $STUB = <<'SH';
#!/bin/sh
printf '%s\n' "$@" > ./stub.log
case "$*" in *refuse*) printf '{"error":{"reason":"a load is off the model","options":["+z=1,0,0"]}}\n'; exit 2 ;; esac
case "$*" in *broken*) echo 'stl-strength: broken' >&2; exit 1 ;; esac
dir=; name=
while [ $# -gt 0 ]; do case "$1" in --dir) dir=$2; shift ;; --name) name=$2; shift ;; esac; shift; done
mkdir -p "$dir/$name"; printf r > "$dir/$name/report.html"; printf j > "$dir/$name/strength.json"
printf '{\n "files": ["%s/%s/report.html", "%s/%s/strength.json"],\n "ok": true,\n "safety": {"ok": null, "governing": null}\n}\n' "$dir" "$name" "$dir" "$name"
SH

my ($bin, $ws);
sub fresh {
    my (%env) = @_;
    $bin = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    write_file("$bin/stl-strength", $STUB);
    chmod 0755, "$bin/stl-strength";
    TestAI::setup(AI_TOOL_CALLS => 'native', PATH => "$bin:$ENV{PATH}", %env);
    $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    $ai::WORKSPACE = $ws;
    chdir($ws);
    write_file("$ws/cube.stl", "solid");
    write_file("$ws/b.stl", "solid");
    return $ws;
}
sub args_of { return [grep {length} split m/\n/, slurp("$ws/stub.log")] }
# the tool's arguments in the order of its syntax
sub call {
    my (@a) = @_;
    my @in = (@a, ('') x (15 > @a ? 15 - @a : 0));
    return exec_tool('strength_check', 'STRENGTH_CHECK_af7e', \@in);
}

# 1. the row, and its own gate
{
    fresh();
    ok($tools::TOOLS->{strength_check}{job}, "strength_check is a job");
    is(tools::tool_timeout('strength_check'), 3600, "an hour, as slice_export");
    ok(tools::available('strength_check'), "offered with stl-strength on the PATH");
    fresh(PATH => '/nonexistent');
    ok(!tools::available('strength_check'), "not offered without the program");
    fresh(PATH => '/nonexistent', AI_STL_STRENGTH => "$bin/stl-strength");
    ok(tools::available('strength_check'), "AI_STL_STRENGTH names the program");
    # its own gate: with only stl-strength, the slice tools are not offered, and the other way round
    fresh(PATH => '/nonexistent', AI_STL_STRENGTH => "$bin/stl-strength");
    ok(!tools::available('slice_inspect'), "stl2goo's gate is not stl-strength's");
    fresh(PATH => "$bin:/usr/bin:/bin", AI_STL2GOO => '/nonexistent/stl2goo');
    ok(tools::available('strength_check'), "stl-strength on the PATH, stl2goo not needed");
}

# 2. the exact argv: each option and value as its own item, -z kept, several fix and load, the folder made
{
    fresh();
    my ($res, $err) = call('cube.stl', "-z\n+x", "+z=5,0,0\nbox:0,0,0,1,1,1=-1,0,2.5", 'hook', 'A hook for a bag',
        'default', '40', '', '', '', '', '0,0,1', '', '1', '');
    is($err, undef, "ran") or diag $err;
    is_deeply(args_of(), ['--stl', "$ws/cube.stl", '--fix', '-z', '--fix', '+x', '--load', '+z=5,0,0',
        '--load', 'box:0,0,0,1,1,1=-1,0,2.5', '--dir', "$ws/strength", '--name', 'hook', '--notes', 'A hook for a bag',
        '--resin', 'default', '--strength-mpa', '40', '--layer-dir', '0,0,1', '--cell', '1', '--progress'], "the argv, with --progress");
    ok(-d "$ws/strength", "the strength folder made");
}

# 3. the files: report.html first, one line each, the JSON without its files list
{
    fresh();
    my ($res, $err) = call('cube.stl', '-z', '+z=5,0,0', 'hook');
    is($err, undef, "ran") or diag $err;
    my @lines = grep {/\A\[aicli file\] /} split m/\n/, $res // '';
    like($lines[0] // '', qr{\A\[aicli file\] \Q$ws\E/strength/hook/report\.html\z}, "report.html first");
    unlike($res, qr/"files"/, "the JSON has no files list");
    like($res, qr/"safety"/, "the JSON has the safety block");
}

# 4. the name: the file's name when none is given; a bad name refused before anything runs
{
    fresh();
    my ($res, $err) = call('b.stl', '-z', '+z=5,0,0');
    is($err, undef, "ran") or diag $err;
    is((args_of()->[-3] // ''), '--name', "the name option");
    is((args_of()->[-2] // ''), 'b', "the file's name as the folder");
}
{
    my %bad = (
        'no fix'                => ['cube.stl', '', '+z=5,0,0', 'x'],
        'fix a word'            => ['cube.stl', 'top', '+z=5,0,0', 'x'],
        'load with no ='        => ['cube.stl', '-z', '+z5,0,0', 'x'],
        'load with two values'  => ['cube.stl', '-z', '+z=5,0', 'x'],
        'load at a word'        => ['cube.stl', '-z', 'top=5,0,0', 'x'],
        'no load'               => ['cube.stl', '-z', '', 'x'],
        'name with a slash'     => ['cube.stl', '-z', '+z=5,0,0', 'a/b'],
        'name with dots first'  => ['cube.stl', '-z', '+z=5,0,0', '.x'],
        'two files'             => ["cube.stl\nb.stl", '-z', '+z=5,0,0', 'x'],
        'outside the workspace' => ['/etc/passwd', '-z', '+z=5,0,0', 'x'],
        'nu over a half'        => ['cube.stl', '-z', '+z=5,0,0', 'x', '', '', '', '', '', '0.6'],
        'cell too small'        => ['cube.stl', '-z', '+z=5,0,0', 'x', '', '', '', '', '', '', '', '', '', '0.01'],
        'scale too big'         => ['cube.stl', '-z', '+z=5,0,0', 'x', '', '', '', '', '', '', '', '', '', '', '2000'],
        'layer_dir with two'    => ['cube.stl', '-z', '+z=5,0,0', 'x', '', '', '', '', '', '', '', '0,0'],
        'strength a word'       => ['cube.stl', '-z', '+z=5,0,0', 'x', '', '', 'forty'],
        'notes too long'        => ['cube.stl', '-z', '+z=5,0,0', 'x', 'n' x 2001],
    );
    for my $what (sort keys %bad){
        fresh();
        my ($res, $err) = call(@{$bad{$what}});
        ok(defined $err, "refused: $what");
        ok(!-e "$ws/stub.log", "nothing run: $what");
    }
}

# 5. a refusal of the program (exit 2) is the error, with its reason and options
{
    fresh();
    my ($res, $err) = call('cube.stl', '-z', '+z=5,0,0', 'refuse');
    ok(defined $err, "the program's refusal is an error");
    like($err // '', qr/^stl-strength refused: a load is off the model; options: \+z=1,0,0$/m, "with its reason and options");
}

# 6. a failure of the program: the error with its output
{
    fresh();
    my ($res, $err) = call('cube.stl', '-z', '+z=5,0,0', 'broken');
    ok(defined $err, "a failure is an error");
}

# 7. the real stl-strength: a small box, fixed at its bottom, loaded at its top
SKIP: {
    my $real = $ENV{STL_STRENGTH};
    skip "STL_STRENGTH is not set to stl-slicer's bin/stl-strength", 4 unless $real and -x $real;
    fresh(PATH => $ENV{PATH}, AI_STL_STRENGTH => $real);
    my @v = ([0,0,0],[10,0,0],[10,10,0],[0,10,0],[0,0,10],[10,0,10],[10,10,10],[0,10,10]);
    my @f = ([0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]);
    write_file("$ws/box.stl", ("\0" x 80).pack('V', scalar @f).join('', map {pack('f<3', 0, 0, 0).join('', map {pack('f<3', @{$v[$_]})} @$_)."\0\0"} @f));
    my ($res, $err) = call('box.stl', '-z', '+z=5,0,0', 'box', '', '', '40', '', '', '', '', '', '', '1');
    is($err, undef, "the real program ran") or diag $err;
    my ($json) = ($res // '') =~ m/(\{.*\})/s;
    my $r = eval {$::JSON->decode($json)} // {};
    ok(defined $r->{safety}{governing}, "a safety factor, with a strength given") or diag $res;
    ok(-f "$ws/strength/box/report.html", "report.html written");
    like($res // '', qr{\[aicli file\] \Q$ws\E/strength/box/report\.html}, "its report offered");
}

done_testing;
