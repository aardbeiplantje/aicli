#!/usr/bin/perl
# the openscad_fit tool: two STLs that go together. The refusals before anything runs and a failing program with a stand-in;
# with OPENSCAD set to the real program (or openscad on the PATH): a lid on a box (it fits, its clearance, it lifts off), one too
# big, one in the wrong place, and with the BOSL2 library a screw cap (held along z, the turn found).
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

sub fit { return TestAI::finish_job(ai::execute_tool('openscad_fit', 'OPENSCAD_FIT_5c1e', [@_])) }
sub render { return TestAI::finish_job(ai::execute_tool('openscad', 'OPENSCAD_3e7d', [@_])) }
sub write_file { my ($p, $b) = @_; open(my $h, '>:raw', $p) or die "$p: $!"; print {$h} $b; close $h; return $p }

my ($bin, $ws);
sub fresh {
    my (%env) = @_;
    $bin = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    write_file("$bin/openscad", "#!/bin/sh\necho ran >> ./stub.log\necho 'ERROR: no such thing'\nexit 1\n");
    chmod 0755, "$bin/openscad";
    TestAI::setup(AI_TOOL_CALLS => 'native', PATH => "$bin:$ENV{PATH}", %env);
    $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    $ai::WORKSPACE = $ws;
    chdir($ws);
    my $tri = pack('f<12', 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0)."\0\0";
    write_file("$ws/$_.stl", ("\0" x 80).pack('V', 1).$tri) for qw(a b);
    return $ws;
}
sub left { my @l = glob("$ws/.aicli-openscad-*"); return scalar @l }

# 1. refused before anything runs
{
    fresh(PATH => '/nonexistent');
    ok(!tools::available('openscad_fit'), "not offered without the program");
    fresh();
    ok(tools::available('openscad_fit'), "offered with it");
    write_file("$ws/text.stl", "solid x\nendsolid x\n");
    write_file("$ws/a.scad", "cube(1);");
    for my $bad (
        [['a.stl', '', ''], qr/two \.stl files are needed/],
        [['a.scad', 'b.stl', ''], qr/not an \.stl file: a\.scad/],
        [['a.stl', 'none.stl', ''], qr/not a file: none\.stl/],
        [['a.stl', 'text.stl', ''], qr/not a binary STL/],
        [['a.stl', '/etc/x.stl', ''], qr/outside of the workspace/],
        [['a.stl', 'b.stl', 'on top'], qr/place is where part 2 goes/],
        [['a.stl', 'b.stl', 'translate([0,0,1]) import("/etc/passwd");'], qr/place is where part 2 goes/],
        [['a.stl', 'b.stl', 'translate([0,0,h])'], qr/place is where part 2 goes/],
    ){
        my (undef, $e) = fit(@{$bad->[0]});
        like($e // '', $bad->[1], "refused: ".join(' | ', @{$bad->[0]}));
    }
    {
        local $tools::FIT_MAX = 1;
        my (undef, $e) = fit('a.stl', 'b.stl', '');
        like($e // '', qr/more than 1 triangles together/, "too many triangles");
    }
    ok(!-e "$ws/stub.log", "nothing ran");
    my (undef, $e) = fit('a.stl', 'b.stl', 'translate([0, 0, 2 + 0.5]) rotate([180, 0, 0]);');
    like($e // '', qr/could not compare the parts:\nERROR: no such thing/, "a run that fails: what OpenSCAD said");
    is(left(), 0, "no temp folder left");
}

# 2. the real program
SKIP: {
    skip "no real openscad (OPENSCAD or the PATH)", 1 unless $REAL and -x $REAL;
    fresh(PATH => $ENV{PATH}, AI_OPENSCAD => $REAL);
    write_file("$ws/box.scad", <<'S');
part = "box"; gap = 0.25;
module box() difference(){ cube([40, 30, 20]); translate([2, 2, 2]) cube([36, 26, 20]); }
module lid(){ cube([40, 30, 2]); translate([2 + gap, 2 + gap, 1]) cube([36 - 2 * gap, 26 - 2 * gap, 4]); }
if(part == "box") box(); else lid();
S
    my ($res, $err);
    for my $r (['box.stl', 'part="box"'], ['lid.stl', 'part="lid"'], ['big.stl', "part=\"lid\"\ngap=-0.5"]){
        (undef, $err) = render('box.scad', @$r);
        is($err, undef, "rendered $r->[0]");
    }
    my $on = 'translate([0, 30, 22]) rotate([180, 0, 0])';
    ($res, $err) = fit('box.stl', 'lid.stl', $on);
    is($err, undef, "the lid on the box") or diag $err;
    like($res // '', qr/^no overlap: lid\.stl fits box\.stl at its place$/m, "it fits");
    like($res // '', qr/: \+x 0\.2 to 0\.3, -x 0\.2 to 0\.3, \+y 0\.2 to 0\.3, -y 0\.2 to 0\.3, \+z 2 or more, -z 0 \(touches at once\)$/m, "its clearance");
    like($res // '', qr/free to come off upwards/, "it lifts off");
    ($res, $err) = fit('box.stl', 'big.stl', $on);
    like($res // $err, qr/^THEY OVERLAP by 189 mm3: .* within x \S+ and \S+, y \S+ and \S+, z 17 and 20 /m, "a lip too big: how much and where");
    ($res, $err) = fit('box.stl', 'lid.stl', 'translate([0, 30, 20]) rotate([180, 0, 0])');
    like($res // $err, qr/^THEY OVERLAP .*^moved 2 mm in z they do not overlap/ms, "2 mm too low: the move that helps");
    like($res // $err, qr/^box\.stl takes up x 0 to 40, y 0 to 30, z 0 to 20$/m, "where part 1 is");
    like($res // $err, qr/^lid\.stl as placed takes up x 0 to 40, y 0 to 30, z 15 to 20$/m, "where part 2 is, as placed");
    ($res, $err) = fit('box.stl', 'lid.stl', 'translate([0, 30, 60]) rotate([180, 0, 0])');
    like($res // $err, qr/nowhere near each other/, "far away");
    ($res, $err) = fit('lid.stl', 'lid.stl', '');
    like($res // $err, qr/THEY OVERLAP.*other turns were not tried/s, "a part in itself: not swung away by a turn");
    is(left(), 0, "no temp folder left");

    write_file("$ws/jar.scad", <<'S');
include <BOSL2/std.scad>
include <BOSL2/threading.scad>
part = "jar"; $fn = 64;
module rod(l, in, slop) trapezoidal_threaded_rod(d=30, l=l, pitch=4, thread_depth=1.5, thread_angle=30, internal=in, $slop=slop, blunt_start=false, anchor=BOTTOM);
if(part == "jar") difference(){ union(){ cyl(d=30, h=10, anchor=BOTTOM); up(9.99) rod(12, false, 0); } up(2) cyl(d=24, h=40, anchor=BOTTOM); }
else difference(){ cyl(d=36, h=14, anchor=BOTTOM); up(2) rod(12.01, true, 0.15); }
S
    ($res, $err) = render('jar.scad', 'jar.stl', 'part="jar"');
    SKIP: {
        skip "no BOSL2 library", 1 if ($res // $err) =~ m/Can't open (?:include|library)/;
        like($res // $err, qr/separate bodies: 1,/, "BOSL2: a jar, its thread one body with it");
        ($res, $err) = render('jar.scad', 'cap.stl', 'part="cap"');
        ($res, $err) = fit('jar.stl', 'cap.stl', 'translate([0, 0, 24]) rotate([180, 0, 0])');
        like($res // $err, qr/fits jar\.stl at its place, turned \d+ degrees about its own z axis/, "the cap's turn is found");
        like($res // $err, qr/: \+x 0\.2 to 0\.3, .*\+z 0/, "its clearance");
        like($res // $err, qr/held both ways/, "the thread holds");
        like($res // $err, qr/^cap\.stl can turn about its own z axis by \d+ to \d+ degrees counterclockwise and \d+ to \d+ degrees clockwise/m, "it stops a turn without a lift");
    }

    # a nub in a groove, and the same sleeve without its nub
    write_file("$ws/key.scad", <<'S');
part = "core"; $fn = 64;
if(part == "core") difference(){ cylinder(d=30, h=20); translate([13, -1.25, -1]) cube([5, 2.5, 30]); }
else { difference(){ cylinder(d=38, h=20); translate([0, 0, -1]) cylinder(d=30.6, h=30); } if(part == "nub") translate([13.7, -0.95, 5]) cube([3, 1.9, 2]); }
S
    render('key.scad', "$_.stl", "part=\"$_\"") for qw(core nub plain);
    ($res, $err) = fit('core.stl', 'nub.stl', '');
    like($res // $err, qr/^nub\.stl can turn about its own z axis by 1 to 2 degrees counterclockwise and 1 to 2 degrees clockwise before they touch$/m, "a nub in its groove: it hardly turns");
    ($res, $err) = fit('core.stl', 'plain.stl', '');
    like($res // $err, qr/^plain\.stl turns freely all round/m, "no nub: it turns freely, said");
}

done_testing();
