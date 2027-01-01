#!/usr/bin/perl
# a reply with no text outside its thinking (a block of <think>, or nothing) and no call: the model is asked once more, plainly,
# for that request only (the chat does not keep the ask). A second such reply ends the turn with an error that the page shows,
# and the restart asks the same again. A reply with a call after the ask goes on as a normal reply.
use strict; use warnings;

use Test::More;
use FindBin;
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

my $J = JSON::XS->new->canonical(1)->utf8;
my $ASK = 'Reply now with your final answer as plain text, without a tool call.';

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
sub text_reply {
    my ($text) = @_;
    return [sse({choices => [{delta => {content => $text}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})];
}
sub call_reply {
    my ($code) = @_;
    return [sse({choices => [{delta => {tool_calls => [{index => 0, id => 'call_1', type => 'function',
        function => {name => 'bash', arguments => $J->encode({code => $code})}}]}}]},
        {choices => [{delta => {}, finish_reason => 'tool_calls'}]})];
}
sub fresh {
    my (@script) = @_;
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_TOOL_DISPLAY => 'brief', AI_RETRIES => 0);
    TestAI::mock_http(@script);
}
sub quiet(&) { my ($code) = @_; my $ret; my $out = TestAI::capture { $ret = $code->() }; return ($ret, $out) }

# 1. a reply that is only thinking: the model is asked once more, and its text is the answer
{
    fresh(text_reply("<think>let me consider the numpy question at length</think>"), text_reply('numpy is not installed'));
    my ($ok) = quiet { ai::chat_completion('is numpy here?') };
    is(scalar(@TestAI::REQUESTS), 2, 'a reply with only thinking: the model is asked once more');
    like($TestAI::REQUESTS[1]{data}, qr/\Q$ASK\E/, 'the ask is in that request');
    my $think = sub { my $k = $J->decode($TestAI::REQUESTS[$_[0]]{data})->{chat_template_kwargs}; $k ? ($k->{enable_thinking} ? 'on' : 'off') : 'unset' };
    is($think->(0).' '.$think->(1), 'unset off', 'and it has the thinking off');
    my @msgs = ai::load_messages();
    is($msgs[-1]{content}, 'numpy is not installed', 'the answer of the second request is the chat\'s answer');
    ok($ok, 'the turn ends with the answer');
    ok(!scalar(grep {($_->{content} // '') =~ /\Q$ASK\E/} @msgs), 'the ask is not kept in the chat');
}

# 2. the second reply is thinking too: an error for the page, the turn fails, and the restart can ask again
{
    fresh(text_reply("<think>first</think>"), text_reply("<think>second</think>"));
    my ($ok, $out) = quiet { ai::chat_completion('is numpy here?') };
    is(scalar(@TestAI::REQUESTS), 2, 'twice a reply with only thinking: two requests, then the turn ends');
    ok(!$ok, 'the turn fails');
    like($out, qr/gave no answer outside its thinking/, 'the error says what happened');
    ok(ai::failed_turn(), 'the failure is marked, so the page offers the restart');
    my @msgs = ai::load_messages();
    is($msgs[-1]{role}, 'user', 'the chat has no answer of the failed turn');
}

# 3. after a tool result: a reply with only thinking, then the answer
{
    fresh(call_reply('echo ok'), text_reply("<think>what now</think>"), text_reply('done: the command ran'));
    my ($ok) = quiet { ai::chat_completion('run it') };
    is(scalar(@TestAI::REQUESTS), 3, 'after a tool result, a reply with only thinking is asked once more');
    my @msgs = ai::load_messages();
    is($msgs[-1]{content}, 'done: the command ran', 'and the answer is the chat\'s answer');
    ok($ok, 'the turn ends with the answer');
}

# 4. the ask is answered with a call: that call runs, as in any reply
{
    fresh(text_reply("<think>hmm</think>"), call_reply('echo again'), text_reply('all done'));
    my ($ok) = quiet { ai::chat_completion('run it, please') };
    is(scalar(@TestAI::REQUESTS), 3, 'a reply to the ask with a call: the call runs, and the model answers');
    my @msgs = ai::load_messages();
    is($msgs[-1]{content}, 'all done', 'and the answer is the last thing in the chat');
    ok($ok, 'the turn ends with the answer');
}

done_testing();
