#!/usr/bin/perl
# the datetime tool: the current date and time (the weekday, the date and the clock of this machine with its
# zone, and the same in UTC) is asked for with the tool, not kept in the system prompt. It takes no argument,
# it is offered to the model and to its sub-agents, and a call of it runs in both the native and the text form.
use strict; use warnings;

use Test::More;
use FindBin;
use Time::Local ();
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;

use ai;
use TestAI;

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
sub calls_reply {
    my (@calls) = @_;
    my @events;
    my $i = 0;
    for my $c (@calls){
        my ($name, $id, $args) = @$c;
        push @events, +{choices => [+{delta => +{tool_calls => [+{index => $i++, id => $id, function => +{name => $name, arguments => $args}}]}}]};
    }
    push @events, +{choices => [+{delta => +{}, finish_reason => 'tool_calls'}]};
    return [sse(@events)];
}
sub text_reply {
    my ($text) = @_;
    return [sse({choices => [{delta => {content => $text}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})];
}

my @DAYS = qw(Sunday Monday Tuesday Wednesday Thursday Friday Saturday);

# the tool is offered, with no argument
{
    TestAI::setup(AI_TOOL_CALLS => 'native');
    my ($tool) = grep {$_->{function}{name} eq 'datetime'} @{tools::native_list()};
    ok($tool, 'datetime is in the request');
    is_deeply($tool->{function}{parameters}{properties}, {}, 'with no arguments');
    is_deeply($tool->{function}{parameters}{required}, [], 'and none required');
    ok((grep {$_->{function}{name} eq 'datetime'} @{tools::native_list(exclude => ['agent'])}), 'and a sub-agent has it too');
}

# what it says: the weekday, the date and the clock with its zone, then UTC, the clock being now
{
    TestAI::setup();
    my ($out, $err) = ai::execute_tool('datetime', 'datetime', []);
    ok(!$err, 'the call runs with no argument');
    my ($day, $local, $zone, $utc) = $out =~ m/\Anow: (\w+) (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (\S+) \(UTC[+-]\d{4}\); in UTC (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\z/
        or fail("the format: $out");
    ok((grep {$_ eq $day} @DAYS), "the weekday is a day of the week ($day)");
    is($day, POSIX::strftime('%A', localtime()), 'and it is today');
    ok(length($zone), "the zone is named ($zone)");
    my ($Y, $M, $D, $h, $m, $s) = $utc =~ m/(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)/;
    my $utc_time = Time::Local::timegm($s, $m, $h, $D, $M - 1, $Y);
    ok(abs($utc_time - time()) <= 5, 'the UTC clock is now');
    my ($lh, $lm) = $local =~ m/ (\d\d):(\d\d):\d\d\z/;
    ok(defined $lh, 'the local clock has its time');
}

# a native call of it runs, and its result is in the chat
{
    TestAI::setup(AI_TOOL_CALLS => 'native');
    TestAI::mock_http(
        calls_reply(['datetime', 'call_time', '{}']),
        text_reply("it is now"),
    );
    my $out = TestAI::capture {ai::chat_completion("what time is it")};
    my @msgs = ai::load_messages();
    my ($result) = map {$_->{content}} grep {($_->{role} // '') eq 'tool'} @msgs;
    like($result // '', qr/\Anow: \w+day \d{4}-\d\d-\d\d /, 'a native call: its result is the time, in the tool message');
    unlike($out, qr/error/i, 'a native call: no error shown');
}

# a text call of it runs too (the syntax of a model that writes its calls)
{
    TestAI::setup(AI_TOOL_CALLS => 'text');
    TestAI::mock_http(
        text_reply("///DATETIME_4b8e\nDATETIME_4b8e"),
        text_reply("it is now"),
    );
    TestAI::capture {ai::chat_completion("what day is it")};
    my ($result) = grep {$_ =~ m/now: \w+day/} map {$_->{content} // ''} ai::load_messages();
    ok(defined $result, 'a text call: the tool runs, and its result is in the chat');
}

done_testing();
