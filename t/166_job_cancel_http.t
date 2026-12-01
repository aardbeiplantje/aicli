#!/usr/bin/perl
# a cancel of an HTTP job (an image, a speech, a sound: tools::_http) stops its transfer: the request is taken out of the event
# loop and its connection is closed, so the service sees the end of it (before, the answer was only dropped when it came, and the
# service went on with the request). The job is cancelled, its result is nobody's, and it is not delivered to the chat. A revert
# (jobs::drop) of a running HTTP job stops it the same way. The service here is a listening socket that takes the connection and
# never answers, with the real event loop and curl. A stop of the chat's turn ends the transfers that are not kept, and not one with
# keep_on_abort (the 3D watch's requests).
use strict; use warnings;

use Test::More;
use FindBin;
use IO::Select ();
use Time::HiRes ();
use IO::Socket::IP ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

TestAI::setup(AI_TOOL_CALLS => 'native', AI_IMAGE => 1, AI_IMAGE_URL => 'http://127.0.0.1:1/rocm/');

# the service: a socket that takes each connection and never answers
my $service = IO::Socket::IP->new(LocalHost => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1)
    or die "no listening socket: $@";
my $url = 'http://127.0.0.1:'.$service->sockport.'/rocm/v1/images/generations';

# the job of a picture request, as the image tool makes it (the finish is not run when the job is cancelled)
my $finished = 0;
sub picture_job {
    local $tools::ASYNC = 1;
    return tools::_http(sub { $finished++; 'the picture' }, url => $url, proxy => '', method => 'post', data => '{}',
        headers => ['Content-Type: application/json']);
}

# start the job, and run the loop until the service has the connection: returns the job's record and the service's end of it
sub start_held {
    my $rec = jobs::start('generate_image', picture_job(), args => []);
    my $waited = 0;
    loop::run(sub { $waited++; IO::Select->new($service)->can_read(0) or $waited > 50 });
    ok(IO::Select->new($service)->can_read(0), "the request for $rec->{id} reaches the service");
    my $peer = $service->accept or die "no connection: $!";
    return ($rec, $peer);
}

# does the service's end see the connection closed (nothing more to read, and an end or a reset)? Reads what the request
# sent on the way: the end comes after it.
sub closed_by_peer {
    my ($peer) = @_;
    my $until = Time::HiRes::time() + 5;
    while (Time::HiRes::time() < $until) {
        next unless IO::Select->new($peer)->can_read(0.2);
        my $got = sysread($peer, my $buf, 65536);
        return 1 unless $got; # 0: the end of the connection; undef: it was reset
    }
    return 0;
}

# 1. a cancel of a running picture job: the transfer is stopped, the connection closed, the job cancelled, its result not kept
{
    my $before = loop::pending();
    my ($rec, $peer) = start_held();
    is(loop::pending(), $before + 1, 'the picture is one transfer of the loop');
    is(jobs::cancel($rec->{id}), "job $rec->{id} cancelled", 'the cancel answers');
    is(loop::pending(), $before, 'the transfer is out of the loop');
    ok(closed_by_peer($peer), 'the service sees the connection closed');
    loop::step(0.05) for 1 .. 3;
    is($finished, 0, 'the picture is not finished: its result is not made');
    is($jobs::JOB{$rec->{id}}{state}, 'cancelled', 'the job stays cancelled');
    is(jobs::undelivered(), 0, 'nothing is delivered to the chat for it');
}

# 2. a revert (jobs::drop) of a running picture job stops its transfer the same way
{
    my ($rec, $peer) = start_held();
    jobs::drop($rec->{id});
    ok(closed_by_peer($peer), 'a revert of a running picture job closes its connection');
    ok(!$jobs::JOB{$rec->{id}}, 'and its record goes');
}

# 3. a request that is over is left alone: a finished transfer is not stopped again (nothing to close, no error)
{
    is(loop::http_abort(undef, 'cancelled'), 0, 'no request: nothing is stopped');
    my ($over, $t0) = (0, time);
    my $req = loop::http(url => 'http://127.0.0.1:1/nothing', proxy => '', timeout => 2, on_done => sub { $over = 1 });
    loop::run(sub { $over or time - $t0 > 10 });
    ok($over, 'a request to a closed port ends by itself');
    is(loop::http_abort($req, 'cancelled'), 0, 'a request that is over is left alone');
}

# 4. a stop of the chat's turn ($::ABORT) ends the transfers that are not kept, and not one with keep_on_abort (a 3D model's
#    watch asks its service that way: the job goes on through the stop)
{
    my ($kept, $dropped);
    my $k = loop::http(url => $url, proxy => '', timeout => 30, keep_on_abort => 1, on_done => sub { $kept = $_[0] });
    my $d = loop::http(url => $url, proxy => '', timeout => 30, on_done => sub { $dropped = $_[0] });
    loop::step(0.02) for 1 .. 10; # both are sent to the service
    $::ABORT = 1;
    loop::step(0.02) for 1 .. 3;
    $::ABORT = 0;
    ok($dropped && ($dropped->{error} // '') =~ /interrupted/, 'a stop ends the transfer that is not kept');
    ok(!$kept, 'and not the one with keep_on_abort');
    is(loop::transfers(), 1, 'the kept one is still in the loop');
    loop::http_abort($k, 'cancelled');
    is(loop::transfers(), 0, 'and it can be stopped after all');
}

done_testing();
