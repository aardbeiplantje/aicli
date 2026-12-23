#!/usr/bin/perl
# the openscad tool: a .scad of the workspace rendered to an STL, checked, with a picture. A stand-in program logs its
# arguments and writes a small STL: the arguments, the refusals before anything runs, OpenSCAD's errors as the error,
# the old files kept when a render fails, no temp folder left. The mesh check (_stl_check) on cubes made here. With
# OPENSCAD set to the real program (or openscad on the PATH), real parts are rendered.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;
use File::Temp ();

my $REAL = $ENV{OPENSCAD};
($REAL) = grep {-x $_} map {"$_/openscad"} split m/:/, $ENV{PATH} unless $REAL;

sub exec_tool { return TestAI::finish_job(ai::execute_tool('openscad', 'OPENSCAD_3e7d', @_)) }
sub write_file { my ($p, $b) = @_; open(my $h, '>:raw', $p) or die "$p: $!"; print {$h} $b; close $h; return $p }
sub slurp { my ($p) = @_; open(my $h, '<:raw', $p) or return ''; local $/; my $c = <$h>; close $h; return $c }

# a binary STL of cubes [x, y, z, side]; a negative side: the faces look inwards (a cavity)
sub cubes {
    my $body = '';
    my $n = 0;
    for my $c (@_){
        my ($x, $y, $z, $s) = @$c;
        my $a = abs $s;
        my @v = map {[$x + $a * $_->[0], $y + $a * $_->[1], $z + $a * $_->[2]]}
            [0,0,0],[1,0,0],[1,1,0],[0,1,0],[0,0,1],[1,0,1],[1,1,1],[0,1,1];
        for my $f ([0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]){
            my @i = $s < 0 ? reverse(@$f) : @$f;
            $body .= pack('f<3', 0, 0, 0).join('', map {pack('f<3', @{$v[$_]})} @i)."\0\0";
            $n++;
        }
    }
    return ("\0" x 80).pack('V', $n).$body;
}

my $STUB = <<'SH';
#!/bin/sh
printf '%s\n' "$@" >> ./stub.log
env | sed 's/^/ENV /' >> ./stub.log
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; --summary-file) sum="$2"; shift ;; *.scad) in="$1" ;; esac; shift; done
case "$in" in *bad.scad) echo "ERROR: Parser error: syntax error in file bad.scad, line 3"; echo "Can't parse"; exit 1 ;; esac
case "$out" in *.png) echo "no GL" >&2; exit 1 ;; esac
cp ./cube.bin "$out"
printf '{"geometry":{"simple":true,"bounding_box":{"min":[0,0,0],"max":[10,10,10],"size":[10,10,10]}}}' > "$sum"
echo "ECHO: \"wall\", 2"; echo "WARNING: a warning, line 4"; echo "Total rendering time: 0:00:00.1"
SH

my ($bin, $ws);
sub fresh {
    my (%env) = @_;
    $bin = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    write_file("$bin/openscad", $STUB);
    chmod 0755, "$bin/openscad";
    TestAI::setup(AI_TOOL_CALLS => 'native', PATH => "$bin:$ENV{PATH}", %env);
    $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    $ai::WORKSPACE = $ws;
    chdir($ws);
    write_file("$ws/cube.bin", cubes([0, 0, 0, 10]));
    write_file("$ws/part.scad", "cube(10);\n");
    write_file("$ws/bad.scad", "cube(\n");
    return $ws;
}
sub left { my @l = glob("$ws/.aicli-openscad-*"); return scalar @l }

# 1. offered with the program only
{
    fresh();
    ok(tools::available('openscad'), "offered with openscad on the PATH");
    ok(!$tools::TOOLS->{openscad}{job}, "not a job: the errors come back at once");
    fresh(PATH => '/nonexistent');
    ok(!tools::available('openscad'), "not offered without it");
    fresh(PATH => '/nonexistent', AI_OPENSCAD => "$bin/openscad");
    ok(tools::available('openscad'), "AI_OPENSCAD names the program");
}

# 2. the mesh check
{
    fresh();
    my $c = tools::_stl_check(write_file("$ws/a.stl", cubes([0, 0, 0, 10])));
    is($c->{facets}, 12, "12 triangles");
    ok(abs($c->{volume} - 1000) < 1e-3, "the volume of a cube");
    is_deeply([@$c{qw(bodies cavities)}], [1, 0], "one body");
    $c = tools::_stl_check(write_file("$ws/a.stl", cubes([5, 5, 5, 10], [50, 0, 0, 2], [7, 7, 7, -4])));
    is_deeply([@$c{qw(bodies cavities)}], [2, 1], "two bodies, one closed cavity");
    ok(abs($c->{volume} - (1000 + 8 - 64)) < 1e-2, "the cavity taken off the volume");
    {
        local $tools::STL_CHECK_MAX = 5;
        is_deeply(tools::_stl_check("$ws/a.stl"), {facets => 36}, "a big mesh: only its triangles");
    }
    eval {tools::_stl_check(write_file("$ws/a.stl", "solid x\n".(' ' x 100)))};
    like($@, qr/not a binary STL/, "a text STL is refused");
}

# 3. a render: the arguments, the result, the files offered; no GL: no picture, said
{
    fresh();
    write_file("$ws/part.stl", "the old one");
    my ($res, $err) = exec_tool(['part.scad', '', "wall=2;\npart=\"lid; x\"\n\$fn = 32"]);
    is($err, undef, "rendered") or diag $err;
    my $log = slurp("$ws/stub.log");
    like($log, qr/^-D\nwall=2\n-D\npart="lid; x"\n-D\n\$fn = 32\n-o\n\S+\/part\.stl\n\Q$ws\E\/part\.scad$/m, "the defines and the paths");
    unlike($log, qr/^ENV AI_/m, "no AI_ variable in the child");
    like($res, qr/^wrote part\.stl: 10 x 10 x 10 mm \(x from 0\.00 to 10\.00, y from 0\.00 to 10\.00, z from 0\.00 to 10\.00\), 12 triangles$/m, "the size");
    like($res, qr/^volume 1\.00 cm3, separate bodies: 1, closed cavities: 0$/m, "the volume and the bodies");
    like($res, qr/^a closed solid$/m, "closed");
    like($res, qr/^ECHO: "wall", 2\nWARNING: a warning, line 4$/m, "echo and warnings");
    unlike($res, qr/rendering time/, "not the statistics");
    like($res, qr/no picture could be made/, "no picture, said");
    is(slurp("$ws/part.stl"), slurp("$ws/cube.bin"), "the old STL is replaced");
    is_deeply([tools::offered_files('openscad', [], $ws, $res)], ['part.stl'], "the STL is offered");
    is(left(), 0, "no temp folder left");
}

# 4. an error of the file: the message, and the old STL stays
{
    fresh();
    write_file("$ws/bad.stl", "the old one");
    my ($res, $err) = exec_tool(['bad.scad', '', '']);
    like($err // '', qr/could not render bad\.scad:\nERROR: Parser error: syntax error in file bad\.scad, line 3/, "OpenSCAD's error with the line");
    is(slurp("$ws/bad.stl"), "the old one", "the old STL stays");
    is(left(), 0, "no temp folder left");
}

# 5. refused before anything runs
{
    fresh();
    symlink("$ws/part.scad", "$ws/link.stl");
    mkdir "$ws/dir.stl";
    for my $bad (
        [['', '', ''], qr/no \.scad file is given/],
        [['none.scad', '', ''], qr/not a file/],
        [['cube.bin', '', ''], qr/must end in \.scad/],
        [['part.scad', 'x.obj', ''], qr/must end in \.stl/],
        [['part.scad', '/tmp/../etc/x.stl', ''], qr/outside of the workspace/],
        [['/etc/hostname', '', ''], qr/outside of the workspace/],
        [['part.scad', 'no/x.stl', ''], qr/no such folder|outside/],
        [['part.scad', 'link.stl', ''], qr/link or a directory/],
        [['part.scad', 'dir.stl', ''], qr/link or a directory/],
        [['part.scad', '', 'lid'], qr/a define is name=value/],
        [['part.scad', '', '--help=1'], qr/a define is name=value/],
    ){
        my (undef, $e) = exec_tool($bad->[0]);
        like($e // '', $bad->[1], "refused: ".join(' | ', @{$bad->[0]}));
        ok(!-e "$ws/stub.log", "nothing ran");
    }
    is(left(), 0, "no temp folder left");
}

# 6. the real program
SKIP: {
    skip "no real openscad (OPENSCAD or the PATH)", 13 unless $REAL and -x $REAL;
    fresh(PATH => $ENV{PATH}, AI_OPENSCAD => $REAL);
    write_file("$ws/box.scad", <<'S');
part = "box"; wall = 2;
module box() difference(){ cube([40, 30, 20]); translate([wall, wall, wall]) cube([40 - 2 * wall, 30 - 2 * wall, 20]); }
if(part == "box") box(); else cube([40, 30, 3]);
S
    my ($res, $err) = exec_tool(['box.scad', '', '']);
    is($err, undef, "a box") or diag $err;
    like($res // '', qr/^wrote box\.stl: 40 x 30 x 20 mm/, "its size");
    like($res // '', qr/^volume 7\.15 cm3, separate bodies: 1, closed cavities: 0$/m, "its volume");
    like($res // '', qr/^a closed solid$/m, "closed");
    SKIP: {
        skip "no OpenGL or no ImageMagick here", 1 if ($res // '') =~ m/no picture could be made/;
        is_deeply([tools::offered_files('openscad', [], $ws, $res)], ['box.stl', 'box.png'], "the STL and the picture are offered");
    }
    ($res, $err) = exec_tool(['box.scad', 'lid.stl', 'part="lid"']);
    like($res // $err, qr/^wrote lid\.stl: 40 x 30 x 3 mm/, "another part by a define");
    write_file("$ws/two.scad", "cube(5); translate([20,0,0]) difference(){cube(10); translate([3,3,3]) cube(4);}");
    ($res, $err) = exec_tool(['two.scad', '', '']);
    like($res // $err, qr/separate bodies: 2, closed cavities: 1/, "a second body and a closed cavity are counted");
    write_file("$ws/bad.scad", "cube(1);\ncube([1,2,3);\n");
    ($res, $err) = exec_tool(['bad.scad', '', '']);
    like($err // '', qr/ERROR: .*line 2/, "a syntax error with its line");
    write_file("$ws/flat.scad", "square(3);");
    ($res, $err) = exec_tool(['flat.scad', '', '']);
    like($err // '', qr/not a 3D object/, "a flat shape is refused");
    write_file("$ws/empty.scad", "x = 1;");
    ($res, $err) = exec_tool(['empty.scad', '', '']);
    like($err // '', qr/empty/, "nothing to render");
    ok(!-e "$ws/$_.stl", "no STL for $_") for qw(bad empty);
    is(left(), 0, "no temp folder left");
}

done_testing();
