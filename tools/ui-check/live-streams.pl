#!/usr/bin/perl
# A speech server with live streams for the browser checks of the live mic (live-mic.js): the fake of t/lib/FakeStreams.pm
# (live), one word a piece, on the port given. Its log of the pieces goes to the file given. With "no-streams" it has no live
# streams (404 on open), as a recognizer that only transcribes files. It runs until it gets TERM.
#   perl tools/ui-check/live-streams.pl [PORT [LOG [no-streams]]]     (PORT 8784, LOG live-streams.log)
use strict; use warnings;
use FindBin;
use lib "$FindBin::Bin/../../t/lib";
use FakeStreams;

my ($port, $log, $mode) = (shift // 8784, shift // 'live-streams.log', shift // '');
unlink $log;
my $url = FakeStreams::start(port => $port, log => $log, live => $mode eq 'no-streams' ? 0 : 1, no_streams => $mode eq 'no-streams' ? 1 : 0);
print "speech: $url\n";
$| = 1;
$SIG{TERM} = sub { FakeStreams::stop(); exit 0 };
sleep 7200 while 1;
