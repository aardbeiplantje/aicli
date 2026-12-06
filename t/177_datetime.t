#!/usr/bin/perl
# the datetime tool: the clock in the user's time zone (this machine's when none is set), with the zone's name, and
# the same in UTC. With zone it shows the clock in that zone too; with time (a clock time) and from (the zone it is
# read in) it converts the time. It takes three optional arguments, it is offered to the model and to its
# sub-agents, and a call of it runs in both the native and the text form.
use strict; use warnings;

use Test::More;
use FindBin;
use Cwd ();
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

# the tool is offered, with three optional arguments
{
    TestAI::setup(AI_TOOL_CALLS => 'native');
    my ($tool) = grep {$_->{function}{name} eq 'datetime'} @{tools::native_list()};
    ok($tool, 'datetime is in the request');
    is_deeply([sort keys %{$tool->{function}{parameters}{properties}}], [qw(from time zone)], 'with three arguments: zone, time and from');
    is_deeply($tool->{function}{parameters}{required}, [], 'and none of them is required');
    ok((grep {$_->{function}{name} eq 'datetime'} @{tools::native_list(exclude => ['agent'])}), 'and a sub-agent has it too');
}

# with no argument: the weekday, the date and the clock of this machine (no user's zone here), then UTC, the clock being now
{
    TestAI::setup();
    my ($out, $err) = ai::execute_tool('datetime', 'datetime', []);
    ok(!$err, 'the call runs with no argument');
    my ($day, $local, $zone, $utc) = $out =~ m/\Anow in this machine's zone: (\w+) (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (\S+) \(UTC[+-]\d{4}\); in UTC (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\z/
        or fail("the format: $out");
    ok((grep {$_ eq $day} @DAYS), "the weekday is a day of the week ($day)");
    is($day, POSIX::strftime('%A', localtime()), 'and it is today');
    ok(length($zone), "the zone is named ($zone)");
    my ($Y, $M, $D, $h, $m, $s) = $utc =~ m/(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)/;
    my $utc_time = Time::Local::timegm($s, $m, $h, $D, $M - 1, $Y);
    ok(abs($utc_time - time()) <= 5, 'the UTC clock is now');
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
    like($result // '', qr/\Anow in /, 'a native call: its result is the clock, in the tool message');
    unlike($out, qr/error/i, 'a native call: no error shown');
}

# a text call of it runs too (the syntax of a model that writes its calls)
{
    TestAI::setup(AI_TOOL_CALLS => 'text');
    # the call as the prompt shows it: one sentinel line per argument, here all three empty
    TestAI::mock_http(
        text_reply("///DATETIME_4b8e+EO_6d1a+EO_b842+EO_0f9c\nEO_6d1a[0]\nEO_b842[0]\nEO_0f9c[0]\nDATETIME_4b8e"),
        text_reply("it is now"),
    );
    TestAI::capture {ai::chat_completion("what day is it")};
    my ($result) = grep {$_ =~ m/now in /} map {$_->{content} // ''} ai::load_messages();
    ok(defined $result, 'a text call: the tool runs, and its result is in the chat');
}

# the user's time zone, from the settings of the account of the project: the clock is in it, named
# (the zone of the account is set, the arguments convert between zones, the zone of the call is put back)
{
    my $tmp  = TestAI::setup();
    my $root = Cwd::abs_path("$tmp/master");
    mkdir $root or die "mkdir: $!";
    mkdir "$root/acct" or die "mkdir: $!";
    mkdir "$root/acct/proj" or die "mkdir: $!";
    $ai::ROOT = $root;
    ai::locale_set('acct', {timezone => 'Europe/Amsterdam'});
    my $in_proj = sub { my ($t) = @_; ai::in_project("$root/acct/proj", sub { tools::datetime_4b8e($t) }) };

    my ($now) = $in_proj->([]);
    like($now, qr/\Anow in Europe\/Amsterdam: \w+day \d{4}-\d\d-\d\d \d\d:\d\d:\d\d (CET|CEST) \(UTC\+0[12]00\); in UTC \d{4}-/,
        'with the user\'s zone set, the clock is in it, and the zone is named');

    my ($conv) = $in_proj->(['America/New_York', '2026-12-06 09:00', '']);
    my @lines = split /\n/, $conv;
    like($lines[1], qr/\Ain America\/New_York: \w+day \d{4}-\d\d-\d\d \d\d:\d\d:\d\d EST \(UTC-0500\)\z/,
        'a zone given: the clock now in it too');
    is($lines[2], '2026-12-06 09:00 in Europe/Amsterdam is Sunday 2026-12-06 03:00:00 EST (UTC-0500); in UTC 2026-12-06 08:00:00',
        'a clock time in the user\'s zone, converted to the zone given');

    my ($summer) = $in_proj->(['', '2026-07-01 12:00', 'UTC']);
    my @summer = split /\n/, $summer;
    is($summer[1], '2026-07-01 12:00 in UTC is Wednesday 2026-07-01 14:00:00 CEST (UTC+0200); in UTC 2026-07-01 12:00:00',
        'a clock time read in another zone (from), shown in the user\'s zone when no zone is given');

    my $tz_before = $ENV{TZ} // '';
    $in_proj->(['America/New_York', '', '']);
    is($ENV{TZ} // '', $tz_before, 'the zone of a call is put back: TZ is as it was');

    my $bad_zone = eval {$in_proj->(['Mars/Olympus', '', '']); 1} ? '' : $@;
    like($bad_zone, qr{no zone named Mars/Olympus on this machine}, 'a zone the machine does not know: the call says so');
    my $bad_from = eval {$in_proj->(['', '2026-07-01 12:00', 'Mars/Olympus']); 1} ? '' : $@;
    like($bad_from, qr{no zone named Mars/Olympus}, 'and so is a zone a time is read in');
    my $bad_day = eval {$in_proj->(['', '2026-02-30 10:00', '']); 1} ? '' : $@;
    like($bad_day, qr/the time is a date and a clock/, 'a day that is not in the calendar: refused, and the form is said');
    my $bad_text = eval {$in_proj->(['', 'tomorrow', '']); 1} ? '' : $@;
    like($bad_text, qr/the time is a date and a clock/, 'a time that is not a date and a clock: refused');
    ai::locale_set('acct', {});
    ai::in_project("$root/acct/proj", sub {
        my ($machine) = tools::datetime_4b8e([]);
        like($machine, qr/\Anow in this machine's zone: /, 'with no zone set in the settings, this machine\'s zone is named');
    });
    $ai::ROOT = undef;
}

done_testing();
