#!/usr/bin/perl
# the location tool: what the user set in the page's settings for the account of the project (the place, the time
# zone and the units), read on each call, so a session made before a change has the current settings. Nothing is
# looked up: the tool tells what is set. It takes no argument, it is offered to sub-agents too, and it runs in the
# native and the text form.
use strict; use warnings;

use Test::More;
use FindBin;
use Cwd ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::ORIG_ENV{AI_PROJECT_FILE} = '';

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

# the tool is offered, with no argument
{
    TestAI::setup(AI_TOOL_CALLS => 'native');
    my ($tool) = grep {$_->{function}{name} eq 'location'} @{tools::native_list()};
    ok($tool, 'location is in the request');
    is_deeply($tool->{function}{parameters}{properties}, {}, 'with no arguments');
    ok((grep {$_->{function}{name} eq 'location'} @{tools::native_list(exclude => ['agent'])}), 'and a sub-agent has it too');
}

# nothing set (no project of an account here): the defaults, and where the user sets them
{
    TestAI::setup();
    my ($out, $err) = ai::execute_tool('location', 'location', []);
    ok(!$err, 'the call runs with no argument');
    like($out, qr/^place: none set$/m, 'no place: none set');
    like($out, qr{^time zone: none set \(this machine's\)$}m, 'no time zone: this machine\'s');
    like($out, qr/^temperatures: Celsius; measures: metric$/m, 'the units are the defaults');
    like($out, qr/the user sets a city, a position and a time zone in the page's settings/, 'and it says where the user sets them');
}

# the settings of the account of the project
{
    my $tmp  = TestAI::setup();
    my $root = Cwd::abs_path("$tmp/master");
    mkdir $root or die "mkdir: $!";
    mkdir "$root/acct" or die "mkdir: $!";
    mkdir "$root/acct/proj" or die "mkdir: $!";
    $ai::ROOT = $root;
    my $proj = "$root/acct/proj";
    my $run  = sub { my ($t_args) = @_; my ($out, $err) = ai::in_project($proj, sub { ai::execute_tool('location', 'location', []) }); $out };

    ai::locale_set('acct', {city => 'Utrecht', lat => '52.0907', lon => '5.1214', timezone => 'Europe/Amsterdam',
        temperature => 'fahrenheit', measures => 'imperial'});
    my $set = $run->();
    like($set, qr/^place: Utrecht, lat 52\.0907, lon 5\.1214$/m, 'the place: the city and the position');
    like($set, qr{^time zone: Europe/Amsterdam$}m, 'the time zone');
    like($set, qr/^temperatures: Fahrenheit; measures: imperial$/m, 'the units as set');
    unlike($set, qr/the user sets/, 'a place and a zone set: nothing more to tell');

    ai::locale_set('acct', {timezone => 'UTC'});
    my $zone_only = $run->();
    like($zone_only, qr/^place: none set$/m, 'a zone alone: no place');
    like($zone_only, qr{^time zone: UTC$}m, 'and the zone');
    like($zone_only, qr/the user sets a city, a position and a time zone/, 'the user is told the place is not set');

    # a session made before a change keeps its prompt; the tool has the settings as they are now
    ai::locale_set('acct', {city => 'Utrecht', timezone => 'Europe/Amsterdam'});
    ai::in_project($proj, sub { ai::init_session('location-before') });
    ai::locale_set('acct', {city => 'Oslo', timezone => 'Europe/Oslo'});
    my $now = $run->();
    like($now, qr/^place: Oslo$/m, 'after a change the tool has the place as it is now');
    like($now, qr{^time zone: Europe/Oslo$}m, 'and the zone as it is now');
    open(my $fh, '<', "$ai::SESSIONS_DIR/location-before/chat") or die "chat: $!";
    my ($system) = map {$_->{content}} grep {$_->{role} eq 'system'} map {$::JSON->decode($_)} <$fh>;
    close($fh);
    like($system, qr/Location: Utrecht/, 'the session made before the change keeps the prompt it started with');

    # a call of the tool: its result is in the chat, native and as text
    TestAI::setup(AI_TOOL_CALLS => 'native');
    TestAI::mock_http(
        calls_reply(['location', 'call_place', '{}']),
        text_reply("you are in Utrecht"),
    );
    TestAI::capture {ai::chat_completion("where am I")};
    my ($native) = map {$_->{content}} grep {($_->{role} // '') eq 'tool'} ai::load_messages();
    like($native // '', qr/^place: /m, 'a native call: its result is the place, in the tool message');

    TestAI::setup(AI_TOOL_CALLS => 'text');
    # the call as the prompt shows it: the tag with no argument sentinel, then the tag closing it
    TestAI::mock_http(
        text_reply("///LOCATION_c7e1\nLOCATION_c7e1"),
        text_reply("you are somewhere"),
    );
    TestAI::capture {ai::chat_completion("where am I")};
    my ($text) = grep {$_ =~ m/time zone: /} map {$_->{content} // ''} ai::load_messages();
    ok(defined $text, 'a text call: the tool runs, and its result is in the chat');
    $ai::ROOT = undef;
}

done_testing();
