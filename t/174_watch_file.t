#!/usr/bin/perl
# watch-file.sh: a file that appears runs the command given after it, and the file is
# taken away; a touch during a run starts the next run; a failing command is reported and
# the watch goes on; an interrupt (of the whole group, as Ctrl-C sends it) leaves no file.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use POSIX ();

my $ROOT = "$FindBin::Bin/..";
my $tmp  = File::Temp::tempdir("watch_file_XXXXXX", TMPDIR => 1, CLEANUP => 1);

sub start_watch {
    my ($name, @args) = @_;
    my $dir = "$tmp/dir-$name"; # the watch runs here, so its default log lands here
    mkdir($dir) or die "mkdir $dir: $!";
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        setpgrp(0, 0); # its own group, so an interrupt of the group reaches the command too
        chdir($dir) or POSIX::_exit(9);
        open(STDOUT, '>', "$tmp/out-$name") or POSIX::_exit(9);
        open(STDERR, '>', "$tmp/err-$name") or POSIX::_exit(9);
        exec('sh', "$ROOT/watch-file.sh", @args) or POSIX::_exit(9);
    }
    return $pid;
}

sub slurp {
    my ($f) = @_;
    open(my $fh, '<', $f) or return '';
    local $/;
    my $s = <$fh>;
    close($fh);
    return $s // '';
}

sub wait_for {
    my ($test, $secs) = @_;
    for (1 .. $secs * 20) {
        return 1 if $test->();
        select(undef, undef, undef, 0.05);
    }
    return 0;
}

sub count_of { my ($text, $re) = @_; my @m = $text =~ /$re/g; return scalar @m }

sub touch { my ($f) = @_; open(my $fh, '>>', $f) or die "touch $f: $!"; close($fh) }

sub reap {
    my ($pid) = @_;
    my $w = 0;
    for (1 .. 200) {
        $w = waitpid($pid, POSIX::WNOHANG());
        last if $w;
        select(undef, undef, undef, 0.05);
    }
    return $w;
}

# the usage: no file or no command is refused (exit 2), nothing is run
{
    system('sh', '-c', 'exec sh "$0" "$@" 2>/dev/null', "$ROOT/watch-file.sh");
    is($? >> 8, 2, "no arguments: usage, exit 2");
    system('sh', '-c', 'exec sh "$0" "$@" 2>/dev/null', "$ROOT/watch-file.sh", '-i', '0.1', "$tmp/none");
    is($? >> 8, 2, "a file and no command: usage, exit 2");
    system('sh', '-c', 'exec sh "$0" "$@" 2>/dev/null', "$ROOT/watch-file.sh", '-l');
    is($? >> 8, 2, "an option with no value: usage, exit 2");
}

# a file that appears runs the command, and the file is taken away
my $log = "$tmp/log";
my $trig = "$tmp/trigger";
my $pid1 = start_watch('one', '-i', '0.1', $trig, 'sh', '-c', 'echo run >> "$1"', 'sh', $log);
select(undef, undef, undef, 0.5);
ok(!-e $log, "no file: no run");
touch($trig);
ok(wait_for(sub { count_of(slurp($log), qr/^run$/m) >= 1 }, 5), "the file appears: the command runs");
ok(wait_for(sub { !-e $trig }, 5), "and the file is taken away");
ok(!glob("$tmp/trigger.run.*"), "no claimed file is left");
ok(wait_for(sub { slurp("$tmp/out-one") =~ /done, exit 0/ }, 5), "the run's end is logged, exit 0");
ok(wait_for(sub { slurp("$tmp/dir-one/watch-file.log") =~ /done, exit 0/ }, 5), "and kept in watch-file.log, in the directory it runs in");

# another touch, after the run: another run
touch($trig);
ok(wait_for(sub { count_of(slurp($log), qr/^run$/m) >= 2 }, 5), "a new file: a new run");
kill 'INT', -$pid1;
is(reap($pid1), $pid1, "ctrl-C ends the watch");
is(slurp("$tmp/out-one") =~ /^watch-file: waiting for /m ? 1 : 0, 1, "it said what it waited for");
like(slurp("$tmp/dir-one/watch-file.log"), qr/^watch-file: stopped$/m, "and that it stopped, in the log");

# a failing command: reported, the file is still taken away, and the watch goes on
my $trig2 = "$tmp/trigger2";
my $pid2 = start_watch('two', '-i', '0.1', '-l', "$tmp/custom.log", $trig2, 'sh', '-c', 'echo failed-run; echo oops >&2; exit 3');
touch($trig2);
ok(wait_for(sub { slurp("$tmp/out-two") =~ /done, exit 3/ }, 5), "a failing command: its exit code is logged");
ok(!-e $trig2, "its file is taken away too");
is(waitpid($pid2, POSIX::WNOHANG()), 0, "the watch is still running");
touch($trig2);
ok(wait_for(sub { count_of(slurp("$tmp/out-two"), qr/failed-run/) >= 2 }, 5), "and runs the next file");
ok(wait_for(sub { slurp("$tmp/custom.log") =~ /oops/ }, 5), "-l names the log: the command's stderr is in it too");
ok(!-e "$tmp/dir-two/watch-file.log", "and the default log is not made then");
kill 'INT', -$pid2;
reap($pid2);

# a touch during a run is kept: it starts the next run when this one is over
my $trig3 = "$tmp/trigger3";
my $log3  = "$tmp/log3";
my $pid3 = start_watch('three', '-i', '0.1', $trig3, 'sh', '-c', 'sleep 1; echo slow >> "$1"', 'sh', $log3);
touch($trig3);
ok(wait_for(sub { slurp("$tmp/out-three") =~ /^== /m }, 5), "the run starts");
touch($trig3);
ok(wait_for(sub { count_of(slurp($log3), qr/^slow$/m) >= 2 }, 10), "a touch during the run: the next run follows");
kill 'INT', -$pid3;
reap($pid3);

# an interrupt during a run: the command is stopped, and the claimed file is removed
my $trig4 = "$tmp/trigger4";
my $pid4 = start_watch('four', '-i', '0.1', $trig4, 'sleep', '30');
touch($trig4);
ok(wait_for(sub { slurp("$tmp/out-four") =~ /^== /m }, 5), "a long run starts");
kill 'INT', -$pid4;
is(reap($pid4), $pid4, "ctrl-C during the run ends the watch");
ok(!glob("$tmp/trigger4*"), "and leaves no file behind");

done_testing();
