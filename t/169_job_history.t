#!/usr/bin/perl
# The job history of a session: the jobs are kept in the session's directory (the file "jobs"), so that they are there after aicli
# restarts. A job that was running when its process ended is cancelled when it is loaded (it is not run again), and a result that
# ended and was not in the chat yet comes into it with the next message. A revert takes the jobs of its exchange out, and the file
# with them. AI_JOB_HISTORY archived jobs are kept at most. Each session has its own history; a switch of the session in a process
# ends the jobs that process was running.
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
my $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
$ai::WORKSPACE = $ws;
open(my $ph, '>:raw', "$ws/cube1.png") or die $!;
print {$ph} "x" x 100;
close $ph;

# a job whose end is ours to give: its tools::job's start keeps the done callback, which end_job calls with the reply
my (@PENDING, %DONE);
sub fake_job {
    return bless({start => sub { push @PENDING, $_[0] },
                  finish => sub { my ($r) = @_; die "$r->{error}\n" if $r->{error}; return $r->{text} }}, 'tools::job');
}
sub start_job {
    my ($tool, @args) = @_;
    my $rec = jobs::start($tool, fake_job(), args => [@args]);
    $DONE{$rec->{id}} = pop @PENDING;
    return $rec->{id};
}
sub end_job { my ($id, $reply) = @_; $DONE{$id}->($reply) }
sub file_lines { my $f = "$ai::AI_SESSION_DIR/jobs"; return () unless -f $f; open(my $h, '<', $f) or die $!; my @l = <$h>; close $h; return map {$::JSON->decode($_)} @l }
sub reload { %jobs::JOB = (); @jobs::DELIVER = (); jobs::load($ai::AI_SESSION_DIR) }

# 1. the jobs are written as they change: started, ended, cancelled
my ($J1, $J2, $J3, $J4) = map {start_job('generate_image', "a cube $_", "cube$_.png")} 1 .. 4;
end_job($J1, {text => 'wrote cube1.png: 100 bytes'});
end_job($J2, {error => 'the image service sent no image (HTTP 500)'});
jobs::cancel($J3);
my %file = map {($_->{id} => $_)} file_lines();
is(scalar(keys %file), 4, 'the history file has every job of the session');
is($file{$J1}{state}, 'done', 'a finished job is written as done');
is($file{$J1}{file}, 'cube1.png', 'with the file it wrote');
is($file{$J2}{state}, 'failed', 'a failed one as failed, with its reason');
is($file{$J3}{state}, 'cancelled', 'a cancelled one as cancelled');
is($file{$J4}{state}, 'running', 'and a running one as running');
is($file{$J1}{input}{prompt}, 'a cube 1', 'the record has the input by name');

# 2. a restart: the history is there, the running job is stopped, the next job goes on from the last number
reload();
is($jobs::JOB{$J1}{state}, 'done', 'after a restart: the finished job is there');
is($jobs::JOB{$J2}{text}, 'the image service sent no image (HTTP 500)', 'with its text');
is($jobs::JOB{$J4}{state}, 'cancelled', 'the job that was running is stopped by the restart');
like($jobs::JOB{$J4}{text}, qr/the chat ended while the job ran/, 'and says so');
is(jobs::undelivered(), 2, 'the two results not in the chat yet come with the next message (the cancelled ones do not)');
my $next = start_job('speech', 'hello', 'hello.wav');
is($next, 'J5', 'the next job goes on from the last number of the history');
end_job($next, {text => 'wrote hello.wav'});

# 3. a result that came into the chat is not delivered again after a restart
is(jobs::deliver(), 3, 'the waiting results are delivered (the two of the restart, and the new one)');
reload();
is(jobs::undelivered(), 0, 'and after a restart none of them is waiting');

# 4. a revert takes the jobs of its exchange out, and the file with them
ai::write_messages(
    {role => 'system', content => 'sys'},
    {role => 'user', content => 'draw a cube'},
    {role => 'assistant', content => '', tool_calls => [{id => 'call_9', type => 'function', function => {name => 'generate_image', arguments => '{}'}}]},
    {role => 'tool', tool_call_id => 'call_9', content => "job $J1 started (generate_image): its result comes into the chat when it is done"},
    {role => 'assistant', content => 'the picture is being made'},
);
ok(ai::rewind_chat(1), 'a revert takes the exchange out');
ok(!$jobs::JOB{$J1}, 'the jobs of the exchange are gone from the page');
ok(!(grep {$_->{id} eq $J1} file_lines()), 'and from the history file');
ok((grep {$_->{id} eq $J2} file_lines()), 'the jobs of the other exchanges stay');

# 5. the history keeps AI_JOB_HISTORY archived jobs at most (the newest)
{
    local $::ORIG_ENV{AI_JOB_HISTORY} = 2;
    %jobs::JOB = (); @jobs::DELIVER = ();
    my @ids = map {start_job('generate_image', "cube $_", "c$_.png")} 1 .. 4;
    end_job($_, {text => 'wrote c.png: 1 bytes'}) for @ids[0 .. 2];
    my @archived = grep {$_->{state} ne 'running'} file_lines();
    is(scalar(@archived), 2, 'only the two newest archived jobs are kept in the file');
    ok(!$jobs::JOB{$ids[0]}, 'the oldest ones are gone from the page too');
    ok($jobs::JOB{$ids[2]}, 'the newest archived one stays');
    is($jobs::JOB{$ids[3]}{state}, 'running', 'and a running job is never removed');
}

# 6. each session has its own history: a switch ends the jobs this process ran for the session left
{
    %jobs::JOB = (); @jobs::DELIVER = ();
    my $running = start_job('generate_image', 'in test', 'test.png');
    my $test_dir = $ai::AI_SESSION_DIR;
    mkdir "$ai::SESSIONS_DIR/other" or die "mkdir: $!";
    ai::use_session('other');
    is($ai::AI_SESSION, 'other', 'the session is switched');
    is(scalar(keys %jobs::JOB), 0, 'the other session has no jobs yet');
    my $in_other = start_job('speech', 'in other', 'other.wav');
    is($in_other, 'J1', 'its jobs are numbered from its own history');
    end_job($in_other, {text => 'wrote other.wav'});
    ai::use_session('test');
    ok(!$jobs::JOB{$in_other}, 'the other session\'s job is not in this one');
    is($jobs::JOB{$running}{state}, 'cancelled', 'the job this process ran for the session left is stopped');
    my ($left) = grep {$_->{id} eq $running} file_lines();
    is($left->{state}, 'cancelled', '  and that is written in its history');
}

# 7. a damaged history file: the lines that are not a job are skipped, the others are kept
{
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, @_ };
    open(my $fh, '>', "$ai::AI_SESSION_DIR/jobs") or die $!;
    print {$fh} "this is not json\n",
        $::JSON->encode({id => 'J7', tool => 'speech', started => 1, ended => 2, state => 'done', text => 'wrote x.wav'}), "\n",
        $::JSON->encode({id => 'J8', tool => 'speech', started => 1}), "\n";
    close $fh;
    reload();
    is(join(',', sort keys %jobs::JOB), 'J7', 'the lines that are not a job are skipped (no state: skipped too)');
    is($jobs::JOB{J7}{state}, 'done', 'and the good one is kept');
    is(scalar(@warn), 0, 'with no warning');
}

done_testing();
