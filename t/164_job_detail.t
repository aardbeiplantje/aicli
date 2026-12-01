#!/usr/bin/perl
# the jobs of the page: a job that ended carries its text (a failure's reason, a result's name) in the jobs view, capped at 4000
# characters, so that a click on its row in the page shows what went wrong; a job still running carries no text (it has none yet).
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

TestAI::setup();

%jobs::JOB = ();
my $now = Time::HiRes::time();
$jobs::JOB{J1} = {id => "J1", pid => $$, tool => 'generate_image', state => 'failed', started => $now - 10, ended => $now,
    text => "the image service sent no image (HTTP 500): fake server: overloaded\nsecond line of the reason"};
$jobs::JOB{J2} = {id => "J2", pid => $$, tool => 'generate_image', state => 'running', started => $now, text => 'not yet'};
$jobs::JOB{J3} = {id => "J3", pid => $$, tool => 'speech', state => 'done', started => $now - 5, ended => $now, text => 'x' x 5000};

my %by = map {($_->{id} => $_)} @{jobs::view()};

is($by{J1}{text}, "the image service sent no image (HTTP 500): fake server: overloaded\nsecond line of the reason",
    'a failed job carries its whole text');
is($by{J1}{note}, 'the image service sent no image (HTTP 500): fake server: overloaded', 'and its note is still the first line');
is($by{J2}{text}, '', 'a running job carries no text');
is(length($by{J3}{text}), 4000, 'a long text is cut to 4000 characters');

done_testing();
