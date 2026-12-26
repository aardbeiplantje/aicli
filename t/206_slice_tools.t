#!/usr/bin/perl
# the slice tools (slice_inspect, slice_plan, slice_export): stl2goo in a forked child, as a job. A stand-in program
# logs its arguments and answers JSON: the arguments, the files offered ([aicli file] lines), a refusal (exit 2, the
# reason and the options) as the error, and the checks before anything runs. With STL2GOO set to the real program
# (stl-slicer's bin/stl2goo), a cube goes through all three steps.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;
use File::Temp ();
use File::Basename ();
use Cwd ();

sub exec_tool { return TestAI::finish_job(ai::execute_tool(@_)) }
sub write_file { my ($p, $b) = @_; open(my $h, '>:raw', $p) or die "$p: $!"; print {$h} $b; close $h; return $p }
sub slurp { my ($p) = @_; open(my $h, '<:raw', $p) or return ''; local $/; my $c = <$h>; close $h; return $c }

# the stand-in: its arguments to ./stub.log (one per line); a job folder for inspect; a refusal for a name with "refuse"
my $STUB = <<'SH';
#!/bin/sh
printf '%s\n' "$@" > ./stub.log
env | sed 's/^/ENV /' >> ./stub.log
case "$*" in *slowprogress*)
  for s in 'part 1/2: mesh check' 'part 1/2: orientation' 'part 2/2: supports (c3)'; do
    printf 'progress: %s\n' "$s" >&2; sleep 0.4; done
  printf 'stl2goo: warning: a thin wall\n' >&2; printf 'progress: verify 1/2\n' >&2
  printf '{"ok":true,"plan_hash":"0123456789abcdef"}\n'; exit 0 ;; esac
case "$*" in *refuse*) printf '{"error":{"reason":"no such orientation c9","options":["c0","c1"]}}\n'; exit 2 ;; esac
case "$1" in
inspect) mkdir -p slices/cube/renders; printf x > slices/cube/renders/part0_c0.png; printf '{}' > slices/cube/job.json
  printf '{\n "files": ["%s/slices/cube/renders/part0_c0.png", "/etc/passwd"],\n "job": "slices/cube", "ok": true\n}\n' "$PWD" ;;
plan) printf '{"ok":true,"clean":true,"plan_hash":"0123456789abcdef","files":["slices/cube/report.html"]}\n'; printf r > slices/cube/report.html ;;
export) printf '{"ok":true,"layers":10,"files":["slices/cube/cube.goo"]}\n'; printf g > slices/cube/cube.goo ;;
profiles) printf '{"ok":true,"resins":["default"]}\n' ;;
calibrate) printf '{"ok":true,"files":["slices/calib-default-0.03/report.html"]}\n' ;;
datasheet) printf '{"ok":true,"found":{"wavelength_nm":{"value":405,"line":"Wavelength 405 nm \302\261 5, 25 \342\204\203, 3 \302\265m","n":7}},"missing":["exposure"]}\n' ;;
esac
SH

my ($bin, $ws);
sub fresh {
    my (%env) = @_;
    $bin = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    write_file("$bin/stl2goo", $STUB);
    chmod 0755, "$bin/stl2goo";
    TestAI::setup(AI_TOOL_CALLS => 'native', PATH => "$bin:$ENV{PATH}", %env);
    $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    $ai::WORKSPACE = $ws;
    chdir($ws);
    write_file("$ws/cube.stl", "solid");
    write_file("$ws/b.stl", "solid");
    return $ws;
}
sub args_of { return [grep {!/\AENV /} split m/\n/, slurp("$ws/stub.log")] }

# 1. the rows: jobs, with their own limits, offered when stl2goo is there
{
    fresh();
    for my $t (qw(slice_inspect slice_plan slice_export)){
        ok($tools::TOOLS->{$t}{job}, "$t is a job");
        ok(tools::available($t), "$t is offered with stl2goo on the PATH");
    }
    is(tools::tool_timeout('slice_export'), 3600, "export has an hour");
    fresh(PATH => '/nonexistent');
    ok(!tools::available('slice_inspect'), "not offered without stl2goo");
    fresh(PATH => '/nonexistent', AI_STL2GOO => "$bin/stl2goo");
    ok(tools::available('slice_plan'), "AI_STL2GOO names the program");
}

# 2. inspect: the files as absolute paths, the slices folder made, the files offered, one outside left out
{
    fresh(AI_STL2GOO_PROFILES => '/some/profiles');
    my ($res, $err) = exec_tool('slice_inspect', 'SLICE_INSPECT_7a3e', ["cube.stl\nb.stl", '', 'cube', '', '', '0.05', '']);
    is($err, undef, "inspect ran") or diag $err;
    is_deeply(args_of(), ['inspect', '--stl', "$ws/cube.stl", '--stl', "$ws/b.stl", '--dir', "$ws/slices", '--name', 'cube', '--layer', '0.05', '--progress'],
        "stl2goo's arguments: absolute paths in the workspace");
    like(slurp("$ws/stub.log"), qr/^ENV STL2GOO_PROFILES=\/some\/profiles$/m, "the profile folder in the child");
    unlike(slurp("$ws/stub.log"), qr/^ENV AI_/m, "no AI_ variable in the child");
    like($res, qr/"job":"slices\/cube"/, "the JSON, compact");
    unlike($res, qr/"files"/, "without its files list");
    like($res, qr/^\[aicli file\] \Q$ws\E\/slices\/cube\/renders\/part0_c0\.png$/m, "a file line per file");
    is_deeply([tools::offered_files('slice_inspect', [], $ws, $res)], ['slices/cube/renders/part0_c0.png'], "the render is offered, /etc/passwd not");
}

# 3. plan: the fields become the choices JSON; refusals of stl2goo and of the tool
{
    my ($res, $err) = exec_tool('slice_plan', 'SLICE_PLAN_2c8f', ['cube', 'c1', '+z, -x', 'none', '', 'flat base <b>', '']);
    is($err, undef, "plan ran") or diag $err;
    my $a = args_of();
    is_deeply([@$a[0 .. 2]], ['plan', '--job', "$ws/slices/cube"], "the job folder");
    is_deeply($::JSON->decode($a->[4]), {parts => [{orient => 'c1', cosmetic => ['+z', '-x']}], supports => 'none', notes => 'flat base <b>'},
        "the choices");
    is($a->[-1], '--progress', "plan: --progress");
    like($res, qr/"plan_hash":"0123456789abcdef"/, "the hash in the result");
    is_deeply([tools::offered_files('slice_plan', [], $ws, $res)], ['slices/cube/report.html'], "the report is offered");

    ($res, $err) = exec_tool('slice_plan', 'SLICE_PLAN_2c8f', ['cube', '', '', '', '', 'refuse', '']);
    like($err // '', qr/stl2goo refused: no such orientation c9; options: c0, c1/, "a refusal: the reason and the options");
    ($res, $err) = exec_tool('slice_plan', 'SLICE_PLAN_2c8f', ['cube', '', '', '', '', '', '{"parts":[{"orient":"c0"}],"hollow":"no"}']);
    is_deeply($::JSON->decode(args_of()->[4]), {parts => [{orient => 'c0'}], hollow => 'no'}, "choices as JSON, as given");

    for my $bad (
        [['nojob'], qr/no job folder/, "a job that is not there"],
        [['../x'], qr/outside of the workspace|no job folder/, "a job out of the workspace"],
        [['cube', 'c1;rm'], qr/an orientation is auto or an id/, "a bad orientation"],
        [['cube', 'c0,c1'], qr/orient names 2 parts, the job has 1/, "more ids than parts"],
        [['cube', '', 'top'], qr/a cosmetic side is/, "a bad side"],
        [['cube', '', '', 'all'], qr/supports is auto, none or presupported/, "bad supports"],
        [['cube', '', '', '', 'maybe'], qr/hollow is auto, yes or no/, "bad hollow"],
        [['cube', '', '', '', '', '', '[1]'], qr/choices is not a JSON object/, "choices not an object"],
    ){
        unlink "$ws/stub.log";
        my (undef, $e) = exec_tool('slice_plan', 'SLICE_PLAN_2c8f', [@{$bad->[0]}, ('') x (7 - @{$bad->[0]})]);
        like($e // '', $bad->[1], $bad->[2]);
        ok(!-e "$ws/stub.log", "$bad->[2]: stl2goo did not run");
    }
}

# 4. export: the hash checked, the .goo offered
{
    my (undef, $err) = exec_tool('slice_export', 'SLICE_EXPORT_e5b1', ['cube', 'xyz']);
    like($err // '', qr/16 hex digits/, "a bad hash is refused before stl2goo");
    my $res;
    ($res, $err) = exec_tool('slice_export', 'SLICE_EXPORT_e5b1', ['slices/cube', '0123456789abcdef']);
    is($err, undef, "export ran") or diag $err;
    is_deeply(args_of(), ['export', '--job', "$ws/slices/cube", '--plan-hash', '0123456789abcdef', '--progress'], "export's arguments");
    is_deeply([tools::offered_files('slice_export', [], $ws, $res)], ['slices/cube/cube.goo'], "the .goo is offered");
}

# 4b. inspect with a scale: --scale for stl2goo
{
    fresh();
    my (undef, $err) = exec_tool('slice_inspect', 'SLICE_INSPECT_7a3e', ['cube.stl', '', '', '', '', '', '25.4']);
    is($err, undef, "inspect with a scale ran") or diag $err;
    is_deeply(args_of(), ['inspect', '--stl', "$ws/cube.stl", '--dir', "$ws/slices", '--scale', '25.4', '--progress'], "the scale goes as --scale");
}

# 4c. progress: the newest "progress: " line is the running job's progress (its record, the list, the job tool), the lines are
# left out of the result and stl2goo's other lines stay; a refusal's error has no progress lines either
{
    fresh();
    mkdir "$ws/slices"; mkdir "$ws/slices/cube"; write_file("$ws/slices/cube/job.json", '{}');
    my ($res, $err) = ai::execute_tool('slice_plan', 'SLICE_PLAN_2c8f', ['cube', '', '', '', '', 'slowprogress', '']);
    my ($id) = ($res // '') =~ m/\Ajob (J\d+) started/;
    ok($id, "plan started as a job") or diag $err;
    my (%seen, @order);
    my $t = Time::HiRes::time();
    loop::run(sub {
        my $p = $jobs::JOB{$id}{progress};
        push @order, $p if defined $p and !$seen{$p}++;
        $jobs::JOB{$id}{state} ne 'running' or Time::HiRes::time() - $t > 20;
    });
    is_deeply([@order[0 .. 2]], ['part 1/2: mesh check', 'part 1/2: orientation', 'part 2/2: supports (c3)'],
        "the progress while it runs, stage by stage");
    is($jobs::JOB{$id}{state}, 'done', "the job is done");
    unlike($jobs::JOB{$id}{text}, qr/progress:/, "no progress lines in the result");
    is(tools::_stl2goo_filter("progress: a\nstl2goo: warning: x\nprogress: b"), "stl2goo: warning: x\n", "the filter keeps the other lines");
    ok(!exists jobs::_summary($id)->{progress}, "no progress in the list once it is done");
    is(tools::_progress_line("progress: a\nstl2goo: warning: x\nprogress: b\nprogress: c"), 'b', "the last whole line, not a cut one");
    is(tools::_progress_line("stl2goo: warning: x\n"), undef, "no progress line: none");

    # a running job's progress in its summary and in the job tool
    my $rec = {id => 'J99', tool => 'slice_plan', state => 'running', started => time, progress => 'layer 300/1963'};
    local $jobs::JOB{J99} = $rec;
    is(jobs::_summary('J99')->{progress}, 'layer 300/1963', "the list has the running job's progress");
    like(jobs::_line('J99'), qr/, layer 300\/1963/, "the job tool's line has it");
}

# 5. inspect's own checks
{
    for my $bad (
        [['missing.stl'], qr/not a file/, "a file that is not there"],
        [['/etc/hostname'], qr/outside of the workspace/, "a file out of the workspace"],
        [['cube.stl', 'scene.json'], qr/stl or scene, not both/, "both"],
        [['cube.stl', '', 'a b'], qr/the name must be/, "a bad name"],
        [['cube.stl', '', '', 'Saturn 4'], qr/the printer must be a profile id/, "a bad printer"],
        [['cube.stl', '', '', '', '', '1'], qr/the layer must be from 0.01 to 0.2 mm/, "a bad layer"],
        [['cube.stl', '', '', '', '', '', '0'], qr/the scale is a number from 0.001 to 1000/, "a scale of 0"],
        [['cube.stl', '', '', '', '', '', '2000'], qr/the scale is a number from 0.001 to 1000/, "a scale over 1000"],
        [['cube.stl', '', '', '', '', '', 'big'], qr/the scale is a number from 0.001 to 1000/, "a scale that is no number"],
        [['', 'scene.json', '', '', '', '', '10'], qr/scale goes with stl/, "a scale with a scene"],
    ){
        unlink "$ws/stub.log";
        my (undef, $e) = exec_tool('slice_inspect', 'SLICE_INSPECT_7a3e', [@{$bad->[0]}, ('') x (7 - @{$bad->[0]})]);
        like($e // '', $bad->[1], $bad->[2]);
        ok(!-e "$ws/stub.log", "$bad->[2]: stl2goo did not run");
    }
}

# 5b. slice_profile: not a job; list, show and new become stl2goo's arguments; the profiles of the workspace
{
    fresh();
    ok(!$tools::TOOLS->{slice_profile}{job}, "slice_profile is not a job");
    ok(tools::available('slice_profile'), "slice_profile is offered");
    my ($res, $err) = exec_tool('slice_profile', 'SLICE_PROFILE_4d9a', ['', '', '', '', '']);
    is($err, undef, "list") or diag $err;
    is_deeply(args_of(), ['profiles'], "list: profiles");
    like(slurp("$ws/stub.log"), qr/^ENV STL2GOO_PROFILES=\Q$ws\E\/slices\/profiles$/m, "the workspace's profiles by default");
    ($res, $err) = exec_tool('slice_profile', 'SLICE_PROFILE_4d9a', ['resin', 'default', '', '', '']);
    is_deeply(args_of(), ['profiles', '--resin', 'default'], "show a resin");
    ($res, $err) = exec_tool('slice_profile', 'SLICE_PROFILE_4d9a', ['new', 'my-abs', 'default', '{"name":"x","density_g_ml":1.1}', 'yes']);
    is($err, undef, "new") or diag $err;
    is_deeply(args_of(), ['profiles', '--new', 'my-abs', '--from', 'default', '--data', '{"density_g_ml":1.1,"name":"x"}', '--replace'], "new: the data as JSON");
    mkdir "$ws/slices"; mkdir "$ws/slices/tds";
    write_file("$ws/slices/tds/abs.pdf", "%PDF-1.7\n");
    write_file("$ws/tds.pdf", "%PDF-1.7\n");
    write_file("$ws/slices/tds/abs.txt", "Wavelength 405 nm\n");
    ($res, $err) = exec_tool('slice_profile', 'SLICE_PROFILE_4d9a', ['datasheet', '', '', '', '', 'slices/tds/abs.pdf', 'https://cdn.example/abs.pdf']);
    is($err, undef, "datasheet") or diag $err;
    is_deeply(args_of(), ['datasheet', '--pdf', "$ws/slices/tds/abs.pdf", '--url', 'https://cdn.example/abs.pdf'], "datasheet: a .pdf is --pdf, with its url");
    like($res, qr/"line":"Wavelength 405 nm \xc2\xb1 5, 25 \xe2\x84\x83, 3 \xc2\xb5m"/, "datasheet: stl2goo's UTF-8 comes back as the same UTF-8 bytes");
    ok(!utf8::is_utf8($res), "datasheet: the result is bytes, as a tool's result is");
    ($res, $err) = exec_tool('slice_profile', 'SLICE_PROFILE_4d9a', ['datasheet', '', '', '', '', 'slices/tds/abs.txt']);
    is_deeply(args_of(), ['datasheet', '--text', "$ws/slices/tds/abs.txt"], "datasheet: another file is --text, no url");
    for my $bad (
        [['drop'], qr/action is list, printer, resin, datasheet or new/],
        [['datasheet'], qr/give path/],
        [['datasheet', '', '', '', '', 'none.pdf'], qr/not a file/],
        [['datasheet', '', '', '', '', '../x.pdf'], qr/outside of the workspace/],
        [['datasheet', '', '', '', '', 'tds.pdf', 'ftp://x/y.pdf'], qr/url is an http or https URL/],
        [['resin', 'default', '', '', '', 'tds.pdf'], qr/path and url go with datasheet/],
        [['resin', ''], qr/give the id/],
        [['resin', '../x'], qr/profile id/],
        [['new', 'a', '', ''], qr/give data/],
        [['new', 'a', '', '[1]'], qr/not a JSON object/],
        [['new', 'a', 'B A', '{}'], qr/base is a resin profile id/],
        [['new', 'a', '', '{}', 'maybe'], qr/replace is yes/],
    ){
        unlink "$ws/stub.log";
        my (undef, $e) = exec_tool('slice_profile', 'SLICE_PROFILE_4d9a', [@{$bad->[0]}, ('') x (7 - @{$bad->[0]})]);
        like($e // '', $bad->[1], "refused: @{$bad->[0]}");
        ok(!-e "$ws/stub.log", "nothing ran for @{$bad->[0]}");
    }
}

# 5c. slice_calibrate: make a plate, or give what survived
{
    fresh();
    ok($tools::TOOLS->{slice_calibrate}{job}, "slice_calibrate is a job");
    my ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', 'my-abs', '0.05', ('') x 11]);
    is($err, undef, "make") or diag $err;
    is_deeply(args_of(), ['calibrate', '--dir', "$ws/slices", '--resin', 'my-abs', '--layer', '0.05'], "make: the arguments");
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', '', '', ('') x 9, 'yes', '']);
    is($err, undef, "make a matrix") or diag $err;
    is_deeply(args_of(), ['calibrate', '--matrix', '--dir', "$ws/slices"], "make a matrix: --matrix");
    mkdir "$ws/slices/calib-x"; write_file("$ws/slices/calib-x/calib.json", '{}');
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', '', '', 'calib-x', '4', '0.5', 'none', '', '', '', 'ok', 'arms to 4 mm']);
    is($err, undef, "apply") or diag $err;
    is_deeply(args_of(), ['calibrate', '--job', "$ws/slices/calib-x", '--survived', '{"cantilever_mm":4,"hole_d_mm":"none","notes":"arms to 4 mm","pin_d_mm":0.5,"plate":"ok"}'], "apply: survived as JSON");
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', '', '', 'calib-x', '4', '0.5', '0.8', '30', 'none', '', 'ok', '']);
    is($err, undef, "apply v2") or diag $err;
    is_deeply(args_of(), ['calibrate', '--job', "$ws/slices/calib-x", '--survived', '{"cantilever_mm":4,"hole_d_mm":0.8,"island_mm2":"none","pin_d_mm":0.5,"plate":"ok","slope_deg":30}'], "apply v2: slope_deg and island_mm2 in survived");
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', '', '', 'calib-x', '4', '0.5', '0.8', '30', '36', '0.4', 'ok', '']);
    is($err, undef, "apply v3") or diag $err;
    is_deeply(args_of(), ['calibrate', '--job', "$ws/slices/calib-x", '--survived', '{"cantilever_mm":4,"hole_d_mm":0.8,"island_mm2":36,"pin_d_mm":0.5,"plate":"ok","slope_deg":30,"wall_mm":0.4}'], "apply v3: wall_mm in survived");
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', '', '', 'calib-x', ('') x 6, 'ok', 'T4 is sharp', '', 'T4']);
    is($err, undef, "apply a matrix") or diag $err;
    is_deeply(args_of(), ['calibrate', '--job', "$ws/slices/calib-x", '--survived', '{"notes":"T4 is sharp","plate":"ok","tile":"T4"}'], "apply a matrix: tile and plate");
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', '', '', 'calib-x', ('') x 6, 'all_same', '', '', '']);
    is_deeply(args_of(), ['calibrate', '--job', "$ws/slices/calib-x", '--survived', '{"plate":"all_same"}'], "apply a matrix: all_same, no tile");
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', '', '', 'calib-x', '4', '0.5', '0.8', '', '', '', 'ok', '', '', '', '2.0', '1.84']);
    is($err, undef, "a measured hole") or diag $err;
    is_deeply(args_of(), ['calibrate', '--job', "$ws/slices/calib-x", '--survived', '{"cantilever_mm":4,"hole_d_mm":0.8,"hole_measured":{"d_mm":2,"measured_mm":1.84},"pin_d_mm":0.5,"plate":"ok"}'],
        "a measured hole: hole_measured in survived, as numbers");
    for my $bad (
        [['', '', '', 'calib-x', ('') x 6, 'under', '', '', 'T4'], qr/tile goes with plate ok/],
        [['', '', '', 'calib-x', ('') x 6, 'ok', '', '', '', '2.0', ''], qr/hole_measured_d_mm and hole_measured_mm go together/],
        [['', '', '', 'calib-x', ('') x 6, 'ok', '', '', '', '', '1.84'], qr/hole_measured_d_mm and hole_measured_mm go together/],
        [['', '', '', 'calib-x', ('') x 6, 'over', '', '', '', '2.0', '1.84'], qr/a measured hole goes with plate ok/],
        [['', '', '', 'calib-x', ('') x 6, 'ok', '', '', '', '1.1', '1.0'], qr/hole_measured_d_mm is a hole of row C/],
        [['', '', '', 'calib-x', ('') x 6, 'ok', '', '', '', 'big', '1.0'], qr/hole_measured_d_mm is a hole of row C/],
        [['', '', '', 'calib-x', ('') x 6, 'ok', '', '', '', '2.0', '0'], qr/hole_measured_mm is the measured diameter/],
        [['', '', '', 'calib-x', ('') x 6, 'ok', '', '', '', '2.0', '4'], qr/hole_measured_mm is the measured diameter/],
        [['', '', '', 'calib-x', ('') x 6, 'ok', '', '', '', '2.0', 'about 2'], qr/hole_measured_mm is the measured diameter/],
        [['', '', '', '', ('') x 10, '2.0', '1.84'], qr/the measured hole go with job/],
        [['', '', '', 'calib-x', ('') x 6, 'ok', '', '', 'T9'], qr/tile is T1 to T8/],
        [['', '', '', 'calib-x', ('') x 6, 'ok', '', 'yes', ''], qr/matrix goes with making/],
        [['', '', '', '', ('') x 8, 'maybe', ''], qr/matrix is yes or empty/],
        [['', '', '', '', ('') x 8, '', 'T4'], qr/go with job/],
        [['', '', '', 'calib-x', '4', '', '', '', '', '', 'fine'], qr/plate is ok, under/],
        [['', '', '', 'calib-x', 'long', '', '', '', '', '', 'ok'], qr/cantilever_mm is a size/],
        [['', '', '', 'calib-x', '', '', '', 'steep', '', '', 'ok'], qr/slope_deg is a size/],
        [['', '', '', 'calib-x', '', '', '', '', 'big', '', 'ok'], qr/island_mm2 is a size/],
        [['', '', '', 'calib-x', '', '', '', '', '', 'thin', 'ok'], qr/wall_mm is a size/],
        [['', '', '', '', '', '', '', '', '', '0.4'], qr/go with job/],
        [['', '', '', '', '', '', '', '30'], qr/go with job/],
        [['', '', '', 'nope', '', '', '', '', '', '', 'ok'], qr/no calibration plate/],
        [['x', '', '', 'calib-x', '', '', '', '', '', '', 'ok'], qr/not both/],
        [['', '', '', '', '4'], qr/go with job/],
        [['', '', '9'], qr/layer must be/],
    ){
        unlink "$ws/stub.log";
        my (undef, $e) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', [@{$bad->[0]}, ('') x (14 - @{$bad->[0]})]);
        like($e // '', $bad->[1], "refused: @{$bad->[0]}");
        ok(!-e "$ws/stub.log", "nothing ran");
    }
}

# 6. the real stl2goo: a 10 mm cube through inspect, plan and export
SKIP: {
    my $real = $ENV{STL2GOO};
    skip "STL2GOO is not set to stl-slicer's bin/stl2goo", 18 unless $real and -x $real;
    fresh(PATH => $ENV{PATH}, AI_STL2GOO => $real);
    my @v = ([0,0,0],[10,0,0],[10,10,0],[0,10,0],[0,0,10],[10,0,10],[10,10,10],[0,10,10]);
    my @f = ([0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]);
    write_file("$ws/cube.stl", ("\0" x 80).pack('V', scalar @f).join('', map {pack('f<3', 0, 0, 0).join('', map {pack('f<3', @{$v[$_]})} @$_)."\0\0"} @f));
    my ($res, $err) = exec_tool('slice_inspect', 'SLICE_INSPECT_7a3e', ['cube.stl', '', '', '', '', '', '']);
    is($err, undef, "inspect") or diag $err;
    ok(scalar(tools::offered_files('slice_inspect', [], $ws, $res)) >= 1, "renders offered");
    ($res, $err) = exec_tool('slice_plan', 'SLICE_PLAN_2c8f', ['cube', 'auto', '', '', '', 'a cube prints flat', '']);
    is($err, undef, "plan") or diag $err;
    my ($hash) = ($res // '') =~ m/"plan_hash":"([0-9a-f]{16})"/;
    ok($hash, "a clean plan's hash");
    ($res, $err) = exec_tool('slice_export', 'SLICE_EXPORT_e5b1', ['cube', $hash // '']);
    is($err, undef, "export") or diag $err;
    ok(-s "$ws/slices/cube/cube.goo", "the .goo is written");
    ($res, $err) = exec_tool('slice_profile', 'SLICE_PROFILE_4d9a', ['new', 'my-abs', '', '{"name":"my abs","families":{"elegoo-saturn-4":{"layers":{"0.05":{"exposure_s":2.4}}}}}', '']);
    is($err, undef, "a new resin") or diag $err;
    ok(-f "$ws/slices/profiles/resins/my-abs.json", "kept in the workspace");
    ($res, $err) = exec_tool('slice_profile', 'SLICE_PROFILE_4d9a', ['new', 'my-abs', '', '{"name":"again"}', '']);
    like($err // '', qr/stl2goo refused: .*exists/, "an existing id is refused");
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', 'my-abs', '0.05', ('') x 6]);
    is($err, undef, "a calibration plate") or diag $err;
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', '', '', 'calib-my-abs-0.05', '5', '0.4', '0.8', '30', '36', '0.4', 'ok', '']);
    is($err, undef, "what survived") or diag $err;
    like(slurp("$ws/slices/profiles/resins/my-abs.json"), qr/"cantilever_max_mm" : 5/, "the constants in the workspace's profile");
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', '', '', 'calib-my-abs-0.05', '5', '0.4', '0.8', '30', '36', '0.4', 'ok', '', '', '', '2.0', '1.84']);
    is($err, undef, "a measured hole") or diag $err;
    like(slurp("$ws/slices/profiles/resins/my-abs.json"), qr/0\.08\b/, "its compensation (2.0 - 1.84) / 2 in the profile");

    # a shipped resin calibrated: its calibrated copy goes into the workspace's profiles (STL2GOO_PROFILES' first folder), the
    # shipped profile is left as it is (in the image it is /opt/stl-slicer/profiles, rebuilt with the image)
    my $shipped = File::Basename::dirname(Cwd::abs_path($real))."/../profiles/resins/default.json";
    my $before = slurp($shipped);
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', 'default', '0.03', ('') x 6]);
    is($err, undef, "a plate of the shipped resin") or diag $err;
    ($res, $err) = exec_tool('slice_calibrate', 'SLICE_CALIBRATE_6b2e', ['', '', '', 'calib-default-0.03', '4', '0.5', '1.0', '30', '36', '0.4', 'ok', '']);
    is($err, undef, "what survived on it") or diag $err;
    like(slurp("$ws/slices/profiles/resins/default.json"), qr/"cantilever_max_mm" : 4/, "its calibrated copy is in the workspace");
    ok(length($before) && slurp($shipped) eq $before, "the shipped profile is unchanged");
}

done_testing();
