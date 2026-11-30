#!/usr/bin/perl
# a restart: a turn whose request failed (the server did not answer, or the answer was cut short) is
# made again on the chat as it stands. The request sent again is the one that failed, byte for byte,
# so the tool runs of the turn are not run again; an answer cut short is taken out of the chat first
# (kept in chat.archive). A revert clears the failure, a restart with no failure does nothing, and the
# page's restart is the input item {restart => 1} that chat_loop takes.
use strict; use warnings;

use Test::More;
use FindBin;
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use ui;
use TestAI;

my $J = JSON::XS->new->canonical(1)->utf8;

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
sub text_reply {
    my ($text) = @_;
    return [sse({choices => [{delta => {content => $text}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})];
}
# an answer that makes one bash call (the name and the whole arguments in one chunk)
sub call_reply {
    my ($code) = @_;
    return [sse(
        {choices => [{delta => {tool_calls => [{index => 0, id => 'call_1', type => 'function',
            function => {name => 'bash', arguments => $J->encode({code => $code})}}]}}]},
        {choices => [{delta => {}, finish_reason => 'tool_calls'}]},
    )];
}
sub slurp {
    my ($file) = @_;
    open(my $fh, '<', $file) or return '';
    local $/;
    my $text = <$fh>;
    close($fh);
    return $text // '';
}

# a new session with the script of the LLM; the events of the turns are kept in @EV
my @EV;
sub fresh {
    my (@script) = @_;
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_TOOL_DISPLAY => 'brief', AI_RETRIES => 0, AI_RETRY_DELAY => 0);
    TestAI::mock_http(@script);
    @EV = ();
    $ai::EVENT_SINK = sub { push @EV, [@_] };
}
sub restart_events { map {$_->[1]{on}} grep {$_->[0] eq 'restart' and exists $_->[1]{on}} @EV }

# run a call that returns a value, keeping what it prints out of the test's output
sub quiet(&) {
    my ($code) = @_;
    my $ret;
    TestAI::capture { $ret = $code->() };
    return $ret;
}

# 1. a request fails after a tool call: the restart sends the failed request again, and the tool
#    does not run again
{
    fresh(
        call_reply('echo ran-once >> ran.txt'),   # the answer: a bash call, which runs
        TestAI::fail(0, undef),                   # the request with its result: no connection
        text_reply('done after the restart'),     # the restart
    );
    my $ok = quiet { ai::chat_completion("do the thing") };
    ok(!$ok, 'a failed request ends the turn with an error');
    ok(ai::failed_turn(), 'the turn is marked as failed');
    is_deeply([restart_events()], [1], 'the page is told the turn failed');

    my $failed_body = $TestAI::REQUESTS[1]{data};
    my $n = quiet { ai::restart_turn() };
    ok($n, 'the restart runs the turn');
    is(scalar(@TestAI::REQUESTS), 3, 'the restart makes one request');
    is($TestAI::REQUESTS[2]{data}, $failed_body, 'the request sent again is the one that failed, byte for byte');
    ok(!ai::failed_turn(), 'the turn is no longer failed after the restart');
    is_deeply([restart_events()], [1, 0], 'the page is told the failure is over');
    is(scalar(grep {($_->{role} // '') eq 'tool'} ai::load_messages()), 1,
        'the tool ran once: one result in the chat');
}

# 2. an answer cut short, then the failure: the part of the answer leaves the chat (it is kept in the
#    archive), and the request is the one before it
{
    fresh(
        TestAI::fail(500, TestAI::content("half an ans")),   # part of the answer, then the failure
        text_reply('the whole answer'),
    );
    my $ok = quiet { ai::chat_completion("a question") };
    ok(!$ok, 'the cut answer ends the turn with an error');
    my @before = ai::load_messages();
    is(($before[-1]{role} // ''), 'assistant', 'the part of the answer is in the chat, as the page shows it');
    my $n = quiet { ai::restart_turn() };
    ok($n, 'the restart after a cut answer runs');
    is($TestAI::REQUESTS[1]{data}, $TestAI::REQUESTS[0]{data}, 'the request sent again is the one before the cut answer');
    my @msgs = ai::load_messages();
    is(($msgs[-1]{role} // ''), 'assistant', 'the chat ends with the answer of the restart');
    is($msgs[-1]{content}, 'the whole answer', 'and that is the restart\'s answer');
    is(scalar(grep {($_->{content} // '') eq 'half an ans'} @msgs), 0, 'the cut answer is not in the chat any more');
    like(slurp("$ai::AI_SESSION_DIR/chat.archive"), qr/half an ans/, 'the cut answer is kept in the archive');
}

# 3. nothing failed: nothing to restart, and no request; /restart says so
{
    fresh(text_reply('just an answer'));
    quiet { ai::chat_completion("fine") };
    ok(!ai::failed_turn(), 'a turn that answered is not failed');
    my $n = quiet { ai::restart_turn() };
    ok(!$n, 'a restart with no failed turn does nothing');
    is(scalar(@TestAI::REQUESTS), 1, 'and sends no request');
    my $out = TestAI::capture { ai::handle_command('/restart') };
    like($out, qr/Nothing to restart/, '/restart says so when nothing failed');
}

# 4. a revert takes the failed exchange out, and the failure with it
{
    fresh(TestAI::fail(0, undef));
    quiet { ai::chat_completion("will be reverted") };
    ok(ai::failed_turn(), 'failed, before the revert');
    quiet { ai::rewind_chat(1) };
    ok(!ai::failed_turn(), 'a revert clears the failure');
    is_deeply([restart_events()], [1, 0], 'the page is told, after a revert too');
}

# 5. the /restart command makes the failed request again (the terminal chat)
{
    fresh(TestAI::fail(0, undef), text_reply('back again'));
    quiet { ai::chat_completion("again please") };
    ok(ai::failed_turn(), 'failed, for the command');
    quiet { ai::handle_command('/restart') };
    ok(!ai::failed_turn(), '/restart makes the request, and it answers');
    is(scalar(@TestAI::REQUESTS), 2, 'the failed request, then the one of /restart');
}

# 6. the page's restart comes in as the input item {restart => 1}, which chat_loop takes
{
    @ui::queue = ({restart => 1});
    local $::LOOP = 1;
    my $input = ui::input();
    my $item = $input->();
    is(ref($item), 'HASH', 'the restart comes in as an input item');
    ok($item->{restart}, 'and it is the restart');
    @ui::queue = ();
}

done_testing();
