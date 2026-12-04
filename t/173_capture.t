#!/usr/bin/perl
# TestAI::capture: what a block printed, an error in the block, and no capture file left behind, not even when the test is killed
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
use POSIX ();
use Test::More;
use ai;
use TestAI;

my $TMP = TestAI::setup();

my $out = TestAI::capture(sub { print "out\n"; print STDERR "err\n" });
is($out, "out\nerr\n", 'what the block printed, on STDOUT and STDERR');
is_deeply([glob("$TMP/capture.*")], [], 'no capture file is left after a capture');

my $err;
eval { TestAI::capture(sub { print "before\n"; die "boom\n" }); 1 } or $err = $@;
like($err, qr/boom/, 'an error in the block reaches the caller');
is_deeply([glob("$TMP/capture.*")], [], 'and no capture file is left after an error');

# a test killed in the middle of a capture: while it runs, its output is not in the directory, and nothing is left after the kill
my $pid = fork();
die "fork: $!" unless defined $pid;
if ($pid == 0) {
    TestAI::capture(sub { print "x" x 100, "\n" for 1 .. 1000; sleep 60 });
    POSIX::_exit(0);
}
sleep 1;
is_deeply([glob("$TMP/capture.*")], [], 'while a capture runs, its file is not in the directory');
kill 'KILL', $pid;
waitpid($pid, 0);
is_deeply([glob("$TMP/capture.*")], [], 'and after the test is killed, nothing is left');

done_testing;
