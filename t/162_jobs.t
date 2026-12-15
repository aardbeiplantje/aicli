#!/usr/bin/perl
# jobs (package jobs): a slow tool runs as a job of the event loop. Its call answers the job's id at once, and the chat goes on.
# The job's result waits until the chat takes it (a user message: "[job J1 (generate_image): done]" and the tool's text), between
# two requests of a turn, or as a turn of its own when the chat is idle (jobs::WAKE). Jobs run in parallel up to AI_MAX_JOBS; the
# job tool lists them, shows one and cancels one (a cancelled job's answer is nobody's). A start that dies takes no slot. A local
# job ends with the process; a remote one (a 3D model: the service keeps it) goes on. The web master keeps an idle worker that has
# jobs, and stops the others when they are idle.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use MIME::Base64 ();
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;
use ui ();

my $J = JSON::XS->new->canonical(1)->utf8;
my $PNG = MIME::Base64::decode_base64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==");

# the image service does not answer by itself: each request waits in @WAITING until the test answers it (answer)
my (@REQ, @WAITING);
{
    no warnings 'redefine';
    *loop::http = sub {
        my (%r) = @_;
        push @REQ, \%r;
        push @WAITING, \%r;
        return;
    };
}

# answers the oldest request that waits: a picture, or the reply given
sub answer {
    my ($reply) = @_;
    my $r = shift @WAITING or die "no request waits\n";
    $reply //= {code => 200, error => undef, headers => {},
        body => $J->encode({data => [{b64_json => MIME::Base64::encode_base64($PNG, '')}]})};
    $r->{on_done}->($reply);
    return;
}

sub image { my ($out) = @_; return ai::execute_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', $out, '', '', '', 'z-image-turbo']) }
sub started { my ($res) = @_; my ($id) = ($res // '') =~ m/\Ajob (J\d+) started \(generate_image\)/; return $id }
sub job_tool { my (@args) = @_; return ai::execute_tool('job', 'JOB_6b1d', \@args) }

TestAI::setup(AI_TOOL_CALLS => 'native', AI_IMAGE => 1, AI_IMAGE_URL => 'http://img.test:8000/rocm/');
my $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
$ai::WORKSPACE = $ws;
chdir($ws);

# 1. a slow tool answers its job's id at once: the chat does not wait for the picture
my ($J1, $J2, $J3, $J6);
{
    my ($res, $err) = image('cube1.png');
    ok(!$err, "the call is started") or diag($err);
    $J1 = started($res);
    ok($J1, "and answers the job's id at once: " . ($res // '')) or diag($res);
    is(scalar(@REQ), 1, "the request is on its way");
    is($jobs::JOB{$J1}{state}, 'running', "the job runs");
    ok(!-e "$ws/cube1.png", "no picture yet");
    is(jobs::running(), 1, "one job runs");
    is(jobs::undelivered(), 0, "and nothing waits for the chat");
}

# 2. jobs run in parallel
{
    my ($res) = image('cube2.png');
    $J2 = started($res);
    ok($J2, "a second job starts beside the first") or diag($res);
    is(jobs::running(), 2, "two jobs run");
    is(scalar(@WAITING), 2, "both requests are on their way");
}

# 3. the cap: AI_MAX_JOBS jobs run at most; a call past it is refused with the reason, and sends no request
{
    local $::ORIG_ENV{AI_MAX_JOBS} = 2;
    my ($res, $err) = image('cube3.png');
    is($res, '', "a third job over AI_MAX_JOBS is not started");
    like($err // '', qr/too many jobs running \(2 at most, AI_MAX_JOBS\)/, "and the reason says so");
    is(scalar(@WAITING), 2, "no request is sent for it");
}

# 4. the first job's answer: its picture is written whole, its result waits for the chat, and the page gets the file
my @EV;
{
    local $ai::EVENT_SINK = sub { push @EV, [@_] };
    answer();
}
is($jobs::JOB{$J1}{state}, 'done', "the first job is done");
like($jobs::JOB{$J1}{text}, qr/\Awrote cube1\.png: /, "its text says what it wrote");
ok(-f "$ws/cube1.png", "its picture is written");
is(jobs::undelivered(), 1, "its result waits for the chat");
is(jobs::running(), 1, "the second job still runs");
my ($file) = grep {$_->[0] eq 'file'} @EV;
is($file ? $file->[1]{path} : undef, 'cube1.png', "the page gets the file as a file event");

# 5. the result goes into the chat once: a user message, the job's id and state first
is(jobs::deliver(), 1, "the chat takes the result");
my ($last) = (ai::load_messages())[-1];
is($last->{role}, 'user', "as a user message");
like($last->{content}, qr/\A\[job J1 \(generate_image\): done\]\nwrote cube1\.png: /, "with the job's id and state, then its text");
is(jobs::deliver(), 0, "and not a second time");
is(jobs::undelivered(), 0, "nothing waits");

# 6. a job that fails: its text says why, and the chat gets it as failed
{
    answer({code => 500, error => 'HTTP status 500', headers => {}, body => 'the image service is broken'});
    is($jobs::JOB{$J2}{state}, 'failed', "the second job failed");
    ok(length($jobs::JOB{$J2}{text} // ''), "with the reason");
    ok(!-e "$ws/cube2.png", "and no picture is written");
    is(jobs::deliver(), 1, "the failure is delivered");
    my ($msg) = (ai::load_messages())[-1];
    like($msg->{content}, qr/\A\[job J2 \(generate_image\): failed\]\n\S/, "as a failed job");
}

# 7. a cancelled job: the job tool stops it, and its answer that comes later is nobody's
{
    my ($res) = image('cube3.png');
    $J3 = started($res);
    ok($J3, "a job for the cancel") or diag($res);
    my ($c) = job_tool($J3, 'cancel');
    is($c, "job $J3 cancelled", "the job tool cancels it");
    is($jobs::JOB{$J3}{state}, 'cancelled', "and it is cancelled");
    answer();
    ok(!-e "$ws/cube3.png", "its late picture is not written");
    is($jobs::JOB{$J3}{state}, 'cancelled', "it stays cancelled");
    is(jobs::undelivered(), 0, "nothing is delivered for it");
    my ($again) = job_tool($J3, 'cancel');
    is($again, "job $J3 is cancelled", "cancelling it again says so");
}

# 8. the job tool: the list, a job's state, and what it refuses
{
    my ($list) = job_tool();
    like($list, qr/^job J1 \(generate_image\): done, \d+ s$/m, "the list: a job done");
    like($list, qr/^job J2 \(generate_image\): failed, \d+ s$/m, "a job failed");
    like($list, qr/^job J3 \(generate_image\): cancelled, \d+ s$/m, "a job cancelled");
    my ($one) = job_tool($J1);
    like($one, qr/\Ajob J1 \(generate_image\): done, \d+ s\nwrote cube1\.png: /, "one job: its state, then its text");
    my (undef, $e1) = job_tool('J99');
    like($e1 // '', qr/no job J99/, "an unknown job is refused");
    my (undef, $e2) = job_tool($J1, 'stop');
    like($e2 // '', qr/action: cancel, or empty/, "an action other than cancel is refused");
    my (undef, $e3) = job_tool('3d_' . ('0' x 32));
    like($e3 // '', qr/no job 3d_/, "the service's id is not a job's id: the job tool has the chat's jobs only");
}

# 9. the result of a job that ends while the chat is idle wakes it; while a turn runs, the turn takes it at its next request
{
    my $woke = 0;
    local $jobs::WAKE = sub { $woke++ };
    my ($res4) = image('cube4.png');
    ok(started($res4), "a job for the wake") or diag($res4);
    answer();
    is($woke, 1, "an idle chat is woken for the job that ends");
    my ($res5) = image('cube5.png');
    ok(started($res5), "and a job while the chat is busy") or diag($res5);
    {
        local $ai::BUSY = 1;
        answer();
    }
    is($woke, 1, "a busy chat is not woken: the result waits for its next request");
    is(jobs::deliver(), 2, "both results are delivered together");
}

# 10. the web master is told the jobs that are pending: a job started, then its result not yet in the chat
{
    my @EV;
    local $ai::EVENT_SINK = sub { push @EV, [@_] };
    my ($res6) = image('cube6.png');
    $J6 = started($res6);
    ok($J6, "a job that is left running") or diag($res6);
    my @jobs_ev = grep {$_->[0] eq 'jobs'} @EV;
    is($jobs_ev[-1][1]{pending}, 1, "the jobs event says one is pending");
}

# 11. a start that dies takes no slot: the call is an error, the job failed, and no job is left running
{
    my $before = jobs::running();
    my $bad = bless({start => sub { die "no connection here\n" }, finish => sub { '' }}, 'tools::job');
    eval {jobs::start('generate_image', $bad)};
    like($@, qr/no connection here/, "a start that dies is the error of the call");
    is(jobs::running(), $before, "and holds no slot");
    is($jobs::JOB{"J$jobs::SEQ"}{state}, 'failed', "the job failed");
}

# 12. a local job ends with the process; a remote one (a 3D model: the service has it) is cancelled in its service too
{
    my ($cancelled, $remote_done) = (0);
    my $remote = bless({
        start  => sub { $remote_done = $_[0] },
        finish => sub { my ($r) = @_; die "$r->{error}\n" if $r->{error}; return $r->{text} },
        cancel => sub { $cancelled++ },
        remote => 1,
    }, 'tools::job');
    my $rid = jobs::start('generate_3d', $remote)->{id};
    jobs::end_local();
    is($jobs::JOB{$J6}{state}, 'cancelled', "the local job ends with the process");
    is($jobs::JOB{$rid}{state}, 'cancelled', "the remote job is cancelled too: nobody would collect its model");
    is($cancelled, 1, "in its service (its cancel is called once)");
    answer();    # the local job's picture comes after its end: nobody's
    ok(!-e "$ws/cube6.png", "its late picture is not written");
    is($jobs::JOB{$J6}{state}, 'cancelled', "and it stays cancelled");
    $remote_done->({text => 'the model is made'});
    is($jobs::JOB{$rid}{state}, 'cancelled', "a late end of the remote job is nobody's");
    is(jobs::deliver(), 0, "and nothing is delivered");
}

# 13. the web master keeps an idle worker that has jobs; a busy worker, and an idle one without jobs, are as before
{
    my @STOPPED;
    no warnings 'redefine';
    local *ui::_stop_worker = sub { push @STOPPED, $_[0] };
    local $ui::IDLE = 60;
    local %ui::worker = (busy_w => {busy => 1, seen => 0}, idle_w => {seen => 0}, jobs_w => {seen => 0});
    ui::_worker_event('jobs_w', {event => 'jobs', data => {pending => 2}});
    is($ui::worker{jobs_w}{jobs}, 2, "a worker's pending jobs are kept from its event");
    ui::_idle_check();
    is_deeply([sort @STOPPED], ['idle_w'], "an idle worker is stopped; a busy one and one with jobs are kept");
}

# 14. a queued turn for the results (the web interface wakes an idle chat with one) asks the model only while a result waits:
# a turn of the user's that came first may have taken it
{
    my ($res7) = image('cube7.png');
    ok(started($res7), "a job that ends while the chat is idle") or diag($res7);
    answer();
    TestAI::mock_http([TestAI::content("the cube is there"), TestAI::done()]);
    TestAI::capture {ai::job_turn()};
    is(scalar(@TestAI::REQUESTS), 1, "a queued turn with a result waiting asks the model once");
    is(jobs::undelivered(), 0, "the result went into the chat");
    TestAI::mock_http([TestAI::content("unused"), TestAI::done()]);
    TestAI::capture {ai::job_turn()};
    is(scalar(@TestAI::REQUESTS), 0, "a queued turn with nothing waiting asks nothing");
}

# 15. the model is told the result comes by itself: the start answer and a running job's state say not to ask again
{
    my ($res9, $err9) = image('cube9.png');
    like($res9 // '', qr/its result comes into the chat when it is done, by itself\. Nothing is to do meanwhile: end your answer/,
        "the start answer says the result comes by itself");
    my $j9 = started($res9);
    my ($st9) = job_tool($j9);
    like($st9 // '', qr/\Ajob $j9 \(generate_image\): running, \d+ s\nits result comes into the chat by itself when it is done: end your answer/,
        "a running job's state says the same");
    answer();
    ok(-f "$ws/cube9.png", "the job ends") or diag($jobs::JOB{$j9}{text});
    jobs::deliver();
}

# 16. a result the model reads through the job tool is not delivered into the chat again
{
    my ($res10) = image('cube10.png');
    my $j10 = started($res10);
    answer();
    my ($shown) = job_tool($j10);
    like($shown // '', qr/\Ajob $j10 \(generate_image\): done, \d+ s\nwrote cube10\.png/, "the job tool shows the result");
    is(jobs::undelivered(), 0, "so it is not waiting for the chat any more");
    is(jobs::deliver(), 0, "and it is not delivered again");
}

# 17. an answer with no picture says what the service sent (its code and its body), not only that there is none
{
    my ($res11) = image('cube11.png');
    my $j11 = started($res11);
    answer({code => 200, error => undef, headers => {}, body => '{"error":"the queue is full"}'});
    is($jobs::JOB{$j11}{state}, 'failed', "the job failed");
    like($jobs::JOB{$j11}{text} // '', qr/\Athe image service sent no image \(HTTP 200\): \{"error":"the queue is full"\}\z/,
        "and says what came back");
    jobs::deliver();
}

# 18. a job's result is not a question: it does not start an exchange (a revert takes only what a question started)
{
    ok(!ai::is_user_input({role => 'user', content => "[job J1 (generate_image): done]\nwrote cube.png: 1 bytes"}),
        "a job's result is not an exchange's question");
    ok(ai::is_user_input({role => 'user', content => "draw a cube"}), "a question is");
}

# 19. a revert stops the jobs its taken-out exchange started: a running one is cancelled, its answer is not written, its record goes
{
    my ($res12) = image('cube12.png');
    my $j12 = started($res12);
    ok($j12, "a job in the last exchange") or diag($res12);
    ai::append_messages({role => 'user', content => 'draw a cube'}, {role => 'tool', tool_call_id => 'call_12', content => $res12});
    my @gone = ai::rewind_chat(1);
    ok(scalar(@gone), "the exchange is taken out of the chat") or diag("nothing was taken out");
    ok(!$jobs::JOB{$j12}, "and its job is forgotten");
    is(jobs::running(), 0, "so no job runs");
    answer();    # the picture comes after the revert: nobody's
    ok(!-e "$ws/cube12.png", "its late picture is not written");
    is(jobs::undelivered(), 0, "and nothing is delivered for it");
}

# 20. the page's stop of a job: the worker stops it at once, and an unknown job is a failure of the page, not an error
{
    require worker;
    my ($res13) = image('cube13.png');
    my $j13 = started($res13);
    worker::_message({job_cancel => $j13});
    is($jobs::JOB{$j13}{state}, 'cancelled', "the page's stop cancels the job");
    answer();
    ok(!-e "$ws/cube13.png", "its late picture is not written");
    my $ok = eval {worker::_message({job_cancel => 'J999'}); 1};
    ok($ok, "a stop of an unknown job is not an error of the chat");
}

# 21. the list the page's status shows: the jobs event carries it, the master keeps it and gives it in the state
{
    my @EV;
    local $ai::EVENT_SINK = sub { push @EV, [@_] };
    my ($res14) = image('cube14.png');
    my $j14 = started($res14);
    my ($ev) = grep {$_->[0] eq 'jobs'} @EV;
    my ($row) = grep {$_->{id} eq $j14} @{$ev->[1]{list} // []};
    is($row ? $row->{state} : undef, 'running', "the jobs event lists the job as running");
    ok($ev->[1]{now} > 0, "with the time it was made");
    local $ui::active = 'tst';
    local %ui::worker = (tst => {});
    ui::_worker_event('tst', {event => 'jobs', data => $ev->[1]});
    is(scalar(@{$ui::worker{tst}{joblist}{list}}), scalar(@{$ev->[1]{list}}), "the master keeps the list of the worker");
    my $st = ui::_master_state();
    is(scalar(@{$st->{jobs}{list}}), scalar(@{$ev->[1]{list}}), "and gives it in the page's state");
    answer();
    jobs::deliver();
}

# 22. the wakes of an idle chat are bounded: after AI_JOB_TURNS wakes in a row, without a message of the user, a result only
# waits for the user's next message; a message of the user starts the count again
{
    my $woke = 0;
    local $jobs::WAKE = sub { $woke++ };
    local $::ORIG_ENV{AI_JOB_TURNS} = 2;
    local $jobs::WAKES = 0;
    for my $n (1 .. 3) {
        my ($res) = image("wake$n.png");
        ok(started($res), "a job for wake $n") or diag($res);
        answer();
    }
    is($woke, 2, "an idle chat is woken twice in a row, not for the third result");
    ok(jobs::undelivered() >= 3, "the third result waits in the chat's queue");
    TestAI::mock_http([TestAI::content("ok"), TestAI::done()]);
    TestAI::capture {ai::chat_completion("a question")};
    is($jobs::WAKES, 0, "a message of the user starts the count again");
    my ($res4) = image("wake4.png");
    ok(started($res4), "a job after the user's message") or diag($res4);
    answer();
    is($woke, 3, "so its result wakes the chat once more");
    jobs::deliver();
}

done_testing();
