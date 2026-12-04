#!/usr/bin/perl
# the event reader of the tests (t/lib/SSE.pm): a keep-alive comment in the same read as the events
# does not hide the events behind it (it did, once: a turn's start stayed in the buffer until another read)
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";

use SSE;

my $turn = "event: turn\ndata: {\"state\":\"start\"}\n\n";

{
    my $buf = "event: state\ndata: {}\n\n: ping\n\n$turn";
    my @got = SSE::take(\$buf);
    is_deeply([map {$_->[0]} @got], [qw(state turn)], "a ping between two events, in one read: both events are taken");
    is($buf, '', "and nothing is left in the buffer");
}

{
    my $buf = ": ping\n\n$turn";
    my @got = SSE::take(\$buf);
    is_deeply([map {$_->[0]} @got], ['turn'], "a ping in front of an event: the event is taken");
    is_deeply($got[0], ['turn', '{"state":"start"}'], "its data is kept as it came");
}

{
    my $buf = "event: state\ndata: {}\n\n: ping\n\n";
    my @got = SSE::take(\$buf);
    is(scalar(@got), 1, "a ping at the end: the one event is taken");
    is($buf, '', "the ping is taken off as well (a comment is no event): nothing is left");
    $buf .= $turn;
    @got = SSE::take(\$buf);
    is_deeply([map {$_->[0]} @got], ['turn'], "the next read: the ping goes, the event comes");
}

{
    my $buf = "event: state\ndata: {\"a\":1}";
    my @got = SSE::take(\$buf);
    is(scalar(@got), 0, "an event cut short is kept until its end comes");
    $buf .= "\n\n";
    @got = SSE::take(\$buf);
    is_deeply($got[0], ['state', '{"a":1}'], "and taken whole with the rest of it");
}

done_testing();
