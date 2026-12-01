#!/usr/bin/perl
# the jobs of the page: the list (jobs::view) has the running jobs first, then the archived ones, the newest first, each with its
# first line of text and no more; a click on a job asks for its detail (jobs::detail): the whole text of a job that ended (a
# failure's reason, a result's name), cut at 64 KB; its input by the names of the tool's arguments; its seconds; its file and the
# file's size; a running job's progress.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

TestAI::setup();
my $dir = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
$ai::WORKSPACE = $dir;
open(my $ph, '>:raw', "$dir/cube.png") or die $!;
print {$ph} "x" x 1234;
close $ph;

%jobs::JOB = ();
my $now = Time::HiRes::time();
$jobs::JOB{J1} = {id => "J1", pid => $$, tool => 'generate_image', state => 'failed', started => $now - 10, ended => $now,
    text => "the image service sent no image (HTTP 500): fake server: overloaded\nsecond line of the reason"};
$jobs::JOB{J2} = {id => "J2", pid => $$, tool => 'generate_image', state => 'running', started => $now, text => '',
    progress => 'sparse structure 4 of 12'};
$jobs::JOB{J3} = {id => "J3", pid => $$, tool => 'generate_image', state => 'done', started => $now - 5, ended => $now - 1,
    text => 'wrote cube.png: 1234 bytes', file => 'cube.png'};
$jobs::JOB{J4} = {id => "J4", pid => $$, tool => 'speech', state => 'done', started => $now - 5, ended => $now, text => 'x' x 70000};

# the list: no texts, the running first, then the archived, the newest first
my @list = @{jobs::view()};
is_deeply([map {$_->{id}} @list], [qw(J2 J4 J3 J1)], 'the list: the running job first, then the archived, the newest first');
ok(!grep({exists $_->{text}} @list), 'the list carries no texts');
is((grep {$_->{id} eq 'J1'} @list)[0]{note}, 'the image service sent no image (HTTP 500): fake server: overloaded',
    'a row has the first line of its text');
is((grep {$_->{id} eq 'J2'} @list)[0]{progress}, 'sparse structure 4 of 12', 'a running row has its progress');
is((grep {$_->{id} eq 'J3'} @list)[0]{file}, 'cube.png', 'a row has its file');

# the detail: the whole text, the input by name, the seconds, the file and its size
my $d1 = jobs::detail('J1');
is($d1->{text}, "the image service sent no image (HTTP 500): fake server: overloaded\nsecond line of the reason",
    'a failed job: its whole text');
is($d1->{state}, 'failed', 'its state');
is($d1->{seconds}, 10, 'its seconds');
my @names = tools::arg_names($tools::TOOLS->{generate_image});
my $in = jobs::_input('generate_image', [map {$_ eq 'prompt' ? 'a red cube' : $_ eq 'output' ? 'cube.png' : ''} @names]);
is($in->{prompt}, 'a red cube', 'the input has the arguments by their names');
is($in->{output}, 'cube.png', 'and the output name');
ok(!exists $in->{model}, 'and an empty argument is not shown');
my $d3 = jobs::detail('J3');
is($d3->{file}, 'cube.png', 'a finished job: its file');
is($d3->{file_size}, 1234, '  and the file size');
my $d2 = jobs::detail('J2');
is($d2->{progress}, 'sparse structure 4 of 12', 'a running job: its progress');
ok(!$d2->{file}, 'and no file yet');
is(length(jobs::detail('J4')->{text}), 65536, 'a long text is cut to 64 KB');
ok(!eval {jobs::detail('J9'); 1}, 'an unknown job is refused');

done_testing();
