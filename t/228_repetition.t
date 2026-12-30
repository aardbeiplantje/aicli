#!/usr/bin/perl
# the local server's sampling fallbacks (sampling_fallback: the names the user did not set, for 'local' only) and its loop guard
# (finish_reason length with finish_detail type repetition): one copy of the repeats is kept, a half-written call never runs,
# a note is shown, and nothing is asked again
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

my $J = JSON::XS->new->canonical(1)->utf8;

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
# a reply that ends as the server's loop guard ends it
sub loop_reply {
    my ($text, $detail) = @_;
    my @chunks = (sse({choices => [{delta => {content => $text}}]}));
    push @chunks, sse({choices => [{delta => {}, finish_reason => 'length', finish_detail => $detail}]});
    return [@chunks];
}
sub call_loop_reply {
    my ($code, $detail, $args) = @_;
    my $arguments = defined $args ? $args : $J->encode({code => $code});
    return [sse({choices => [{delta => {tool_calls => [{index => 0, id => 'call_1', type => 'function',
        function => {name => 'bash', arguments => $arguments}}]}}]},
        {choices => [{delta => {}, finish_reason => 'length', finish_detail => $detail}]})];
}
sub text_reply {
    my ($text) = @_;
    return [sse({choices => [{delta => {content => $text}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})];
}
sub fresh {
    my (@script) = @_;
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_TOOL_DISPLAY => 'brief', AI_RETRIES => 0);
    TestAI::mock_http(@script);
}
sub quiet(&) { my ($code) = @_; my $ret; my $out = TestAI::capture { $ret = $code->() }; return ($ret, $out) }
sub req_of {
    my ($i) = @_;
    return JSON::XS::decode_json($TestAI::REQUESTS[$i]{data});
}
# the provider a key belongs to (as t/84): the request of that provider
sub setup_key {
    my ($key, %env) = @_;
    TestAI::setup(AI_API_KEY => $key, AI_LOCAL_SERVER => undef, %env);
    return ($ai::AI_PROVIDER, $ai::AI_URL);
}
sub the_request {
    my ($msg) = @_;
    return JSON::XS::decode_json(ai::build_request([{role => 'user', content => $msg}]));
}

# 1. the sampling fallbacks of the local server: the names whose environment variable is not set
{
    TestAI::setup();
    is($ai::AI_PROVIDER, 'local', 'the test server is the local provider');
    my $r = the_request('hi');
    is_deeply($r->{sampling_fallback}, [qw(temperature top_k top_p min_p)], 'local: all four are fallbacks when none is set');
}
{
    TestAI::setup(AI_TOP_K => 40);
    my $r = the_request('hi');
    is_deeply($r->{sampling_fallback}, [qw(temperature top_p min_p)], 'local: a set AI_TOP_K is not a fallback (three names)');
    is($r->{top_k}, 40, 'local: the value the user set is sent as it is');
}
{
    TestAI::setup(AI_TEMPERATURE => 0.2, AI_TOP_P => 0.9, AI_TOP_K => 40, AI_MIN_P => 0.05);
    my $r = the_request('hi');
    ok(!exists $r->{sampling_fallback}, 'local: all four set: the field is left out');
    is($r->{temperature}, 0.2, 'local: and the values are sent');
}
{
    my ($p) = setup_key('sk-proj-xyz');
    is($p, 'openai', 'a key sk-: openai');
    ok(!exists the_request('hi')->{sampling_fallback}, 'openai: no sampling_fallback');
    ($p) = setup_key('sk-or-v1-xyz');
    is($p, 'openrouter', 'a key sk-or-: openrouter');
    ok(!exists the_request('hi')->{sampling_fallback}, 'openrouter: no sampling_fallback');
    ($p) = setup_key('nvapi-xyz');
    is($p, 'nvidia', 'a key nvapi-: nvidia');
    ok(!exists the_request('hi')->{sampling_fallback}, 'nvidia: no sampling_fallback');
}

# 2. trim_repetition: one copy of a loop stays, the text before it is kept
{
    my $loop = "- item\n";
    my ($t, $c) = ai::trim_repetition("Here is the list:\n".($loop x 5), 7);
    is($t, "Here is the list:\n- item\n", 'trim: a loop of five copies is one copy');
    is($c, 5, 'trim: the copies counted, the one kept included');

    ($t, $c) = ai::trim_repetition("Here is the list:\n".($loop x 5)."- it", 7);
    is($t, "Here is the list:\n- item\n- it", "trim: a copy cut short at the end is cut with the others, one copy and the part stays");
    is($c, 5, "trim: the copies counted with the cut one");

    my $text = "hello world, nothing repeats here";
    ($t, $c) = ai::trim_repetition($text, 5);
    is($t, $text, 'trim: no loop, the text is unchanged');
    is($c, 0, 'trim: no loop, no copies');

    ($t, $c) = ai::trim_repetition("xyzxyz", 3);
    is($t, "xyz", 'trim: a period of half the text is a loop (two copies)');
    is($c, 2, 'trim: two copies');

    ($t, $c) = ai::trim_repetition("ab", 0);
    is($t, "ab", 'trim: a period of 0 changes nothing');
    is($c, 0, 'trim: a period of 0 has no copies');
    ($t, $c) = ai::trim_repetition("abcabcabc", 6);
    is($t, "abcabcabc", 'trim: a period over half the text changes nothing');
    is($c, 0, 'trim: and has no copies');
    ($t, $c) = ai::trim_repetition("abcabcabc", -3);
    is($t, "abcabcabc", 'trim: a negative period changes nothing');

    # characters, not bytes: a check mark is one character of three bytes
    my $mark = "\x{2713} ok. ";      # six characters
    ($t, $c) = ai::trim_repetition("R\x{e9}sum\x{e9}: ".($mark x 4), 6);
    is($t, "R\x{e9}sum\x{e9}: ".$mark, 'trim: UTF-8 text, the loop in characters');
    is($c, 4, 'trim: UTF-8 text, four copies');
    is(length($t), 8 + 6, 'trim: the length in characters');
}

# 3. a streamed reply that ends as a loop: one copy in the history, a note, no retry
{
    my $loop = "- item\n";
    fresh(loop_reply("Here is the list:\n".($loop x 5), {type => 'repetition', period => 7, repeats => 5, kind => 'content'}));
    my ($ok, $out) = quiet { ai::chat_completion('list them') };
    is(scalar(@TestAI::REQUESTS), 1, 'loop: the reply is not asked again');
    ok($ok, 'loop: the turn ends without an error');
    my @msgs = ai::load_messages();
    is($msgs[-1]{content}, "Here is the list:\n- item\n", 'loop: the history holds one copy of the repeats');
    ok(!scalar(grep {($_->{content} // '') =~ /stopped: the model/} @msgs), 'loop: the note is not kept in the chat');
    like($out, qr/stopped: the model was repeating itself \(the same 7 characters 5 times\); the repeats are left out of the conversation/,
        'loop: the terminal shows the note');
}
{
    # the web page: the note is a notice of the chat (the page's note line), the reply is kept trimmed
    my @events;
    fresh(loop_reply("Here is the list:\n".("- item\n" x 5), {type => 'repetition', period => 7, repeats => 5, kind => 'content'}));
    my ($ok) = do {
        local $ai::EVENT_SINK = sub { push @events, [@_] };
        ai::chat_completion('list them');
    };
    is(scalar(@TestAI::REQUESTS), 1, 'web loop: not asked again');
    my @notes = grep {$_->[0] eq 'notice'} @events;
    is(scalar(@notes), 1, 'web loop: one notice');
    like($notes[0][1]{text}, qr/the same 7 characters 5 times/, 'web loop: the notice names the period and the copies');
    my @msgs = ai::load_messages();
    is($msgs[-1]{content}, "Here is the list:\n- item\n", 'web loop: the history holds one copy');
}

# 4. a half-written call of a loop never runs; a call of a loop of text does
{
    my $marker = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1)."/ran";
    fresh(call_loop_reply(undef, {type => 'repetition', period => 40, repeats => 3, kind => 'tool_call'},
        '{"code": "touch '.$marker.'; echo'));
    my ($ok, $out) = quiet { ai::chat_completion('make a file') };
    is(scalar(@TestAI::REQUESTS), 1, 'half call: the reply is not asked again');
    ok(!-e $marker, 'half call: the tool did not run');
    my @msgs = ai::load_messages();
    ok(!scalar(grep {($_->{role} // '') eq 'tool'} @msgs), 'half call: no result of a tool in the chat');
    ok(!scalar(grep {$_->{tool_calls}} @msgs), 'half call: the call is not kept in the chat');
    like($out, qr/the model was repeating itself/, 'half call: the note is shown');
}
{
    # the same reply with a whole call and a loop of the text: the call runs once, then the turn ends
    my $marker = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1)."/ran";
    fresh(call_loop_reply("touch $marker", {type => 'repetition', period => 4, repeats => 3, kind => 'content'}));
    quiet { ai::chat_completion('make a file') };
    is(scalar(@TestAI::REQUESTS), 1, 'whole call in a loop of text: not asked again');
    ok(-e $marker, 'whole call in a loop of text: the call runs');
}

# 5. a sub-agent: the trimmed answer with the error, no retry
{
    TestAI::setup();
    TestAI::mock_agent_http(sub {loop_reply("Found:\n".("line\n" x 4), {type => 'repetition', period => 5, repeats => 4, kind => 'content'})});
    my ($res, $err) = ai::execute_tool("agent", "AGENT_f2a8", ["list the lines"]);
    is(scalar(@TestAI::AGENT_REQUESTS), 1, "sub-agent: the loop is not asked again");
    like($err // "", qr/the model was repeating itself/, "sub-agent: the error says so");
    like($err // "", qr/Its last answer was:\nFound:\nline\n/, "sub-agent: the answer kept has one copy");
    unlike($err // "", qr/line\nline/, "sub-agent: the repeats are not in the answer");
}

done_testing();
