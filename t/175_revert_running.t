#!/usr/bin/perl
# a revert while a turn runs (worker.pm, ui.pm): the turn is cancelled, as the stop is, and the last exchanges
# come out once it has ended, before the next input is taken. The revert is not refused. A revert with no
# turn running takes them out at once, and a count that is not a number is ignored.
use strict; use warnings;

use Test::More;
use FindBin;
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use ui;
use worker;
use TestAI;

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
sub text_reply {
    my ($text) = @_;
    return [sse({choices => [{delta => {content => $text}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})];
}
sub quiet(&) {
    my ($code) = @_;
    my $ret;
    TestAI::capture { $ret = $code->() };
    return $ret;
}

# the events the page would get (the worker's relay), and the number of exchanges in the chat
my @OUT;
$ui::RELAY = sub { push @OUT, [@_] };
sub events_of { my ($type) = @_; return grep {$_->[0] eq $type} @OUT }
sub questions { return scalar grep {ai::is_user_input($_)} ai::load_messages() }

TestAI::setup(AI_TOOL_CALLS => 'native', AI_RETRIES => 0, AI_RETRY_DELAY => 0);
TestAI::mock_http(text_reply('first answer'), text_reply('second answer'));
$::LOOP = 1;
quiet { ai::chat_completion("first question") };
quiet { ai::chat_completion("second question") };
is(questions(), 2, 'two exchanges in the chat');

# 1. a revert while a turn runs: the turn is cancelled, and the exchange stays until the turn has ended
{
    @OUT = ();
    local $ai::BUSY = 1;
    local $::ABORT = 0;
    worker::_message({rewind => 1});
    ok($::ABORT, 'a revert while a turn runs cancels the turn, as the stop does');
    is($ui::PENDING_REWIND, 1, 'and keeps the exchange count for the end of the turn');
    is(questions(), 2, 'the exchanges are still in the chat while the turn runs');
    is(scalar(events_of('failed')), 0, 'the revert is not refused');
}

# 2. the turn has ended: the exchanges come out before the next input is taken, so a message that waits
#    behind the revert is the next input, and the page gets the history again
{
    @OUT = ();
    push @ui::queue, 'third question';
    my $next = ui::input()->();
    is($next, 'third question', 'the next input is the message after the revert (the exchange is gone first)');
    is(questions(), 1, 'the revert took the last exchange out: the first one stays');
    ok(!defined $ui::PENDING_REWIND, 'the pending revert is done');
    my @h = events_of('history');
    is(scalar(@h), 1, 'the page gets the history again');
    unlike($::JSON->encode($h[0][1]), qr/second question/, 'the history has no second exchange');
}

# 3. no turn runs: the revert takes the exchange out at once
{
    @OUT = ();
    worker::_message({rewind => 1});
    is(questions(), 0, 'a revert with no turn takes the exchange out at once');
    ok(!defined $ui::PENDING_REWIND, 'nothing is left pending');
    my @h = events_of('history');
    is(scalar(@h), 1, 'the page gets the history');
}

# 4. a count that is not a number is ignored: no cancel, nothing pending
{
    @OUT = ();
    local $ai::BUSY = 1;
    local $::ABORT = 0;
    worker::_message({rewind => 'all'});
    ok(!$::ABORT && !defined $ui::PENDING_REWIND, 'a count that is not a number does nothing (the turn goes on)');
}

done_testing();
