#!/usr/bin/perl
# redo: the last request is made again. Its answer goes out of the chat (archived), the question stays once, and a new
# answer comes in. Only the last exchange is redone: the ones before it stay.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
sub text_reply { my ($t) = @_; return [sse({choices => [{delta => {content => $t}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})] }
sub quiet(&) { my ($code) = @_; my $ret; TestAI::capture { $ret = $code->() }; return $ret }

TestAI::setup(AI_TOOL_CALLS => 'native');
TestAI::mock_http(text_reply('first answer'), text_reply('second answer'), text_reply('redone answer'));
$ai::SESSION_MODEL = 'text-model';
quiet { ai::chat_completion("first question") };
quiet { ai::chat_completion("the question") };

my @before = ai::load_messages();
is(scalar(grep {ai::is_user_input($_)} @before), 2, 'two questions in the chat before the redo');
is($before[-1]{content}, 'second answer', 'the last answer is the second one');

quiet { ai::redo_turn() };

my @after = ai::load_messages();
my @questions = grep {ai::is_user_input($_)} @after;
is(scalar(@questions), 2, 'the questions are still two (the redone one is not asked twice)');
is($questions[-1]{content}, 'the question', '  the last question is the same one');
is($after[-1]{content}, 'redone answer', 'the new answer is the last message');
ok(!grep({($_->{content} // '') eq 'second answer'} @after), 'the old answer is out of the chat');
my @texts = map {$_->{content} // ''} grep {$_->{role} eq 'user' || $_->{role} eq 'assistant'} @after;
is_deeply(\@texts, ['first question', 'first answer', 'the question', 'redone answer'], 'the exchange before it is kept, then the redone one');

done_testing();
