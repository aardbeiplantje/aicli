#!/usr/bin/perl
# the chat's tools for the remote agents (ai.pm: remote_list, remote_call): offered in the web interface only,
# for a project of an account with a broker to ask; remote_list asks the broker for the account's agents and
# their tools and says them; remote_call asks it for one tool of one agent with the arguments the model gave
# (a JSON object), and its output is the result, or its refusal the error. A sub-agent's call is a job of
# the loop. The broker is a stand-in here (ui::BROKER_ASK), as in t/128.
use strict; use warnings;

use Test::More;
use FindBin;
use MIME::Base64 ();
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";

$::DEBUG = 0;
$::ORIG_ENV{AI_PROJECT_FILE} = '';

use ai;
use utils;
use ui;
use TestAI;

my $J = JSON::XS->new->canonical(1)->utf8;
my @asked;
my $answer;
$ui::BROKER_ASK = sub { my ($req, $cb) = @_; push @asked, $req; $cb->($answer) };

TestAI::setup();
my $root = '/work/projects-root';   # a stand-in root: the workspace is in it, the tests never touch it
my $ws   = "$root/acme/alpha";

# the tools are offered in the web interface, for a project of an account, with a broker
{
    local $::UI = undef;
    local ($ai::ROOT, $ai::WORKSPACE) = ($root, $ws);
    ok(!tools::available('remote_list'), "not in the web interface: remote_list is not offered");
    ok(!tools::available('remote_call'), "and remote_call is not offered either");
}
{
    local $::UI = 1;
    local ($ai::ROOT, $ai::WORKSPACE) = ($root, "$root/acme");
    ok(!tools::available('remote_list'), "a workspace that is an account's own directory (no project): not offered");
}
{
    local $::UI = 1;
    local ($ai::ROOT, $ai::WORKSPACE) = ($root, $ws);
    local $ui::BROKER_ASK = undef;
    local $ui::BROKER_SOCKET = undef;
    ok(!tools::available('remote_list'), "no broker to ask: not offered");
}
{
    local $::UI = 1;
    local ($ai::ROOT, $ai::WORKSPACE) = ($root, $ws);
    ok(tools::available('remote_list'), "in the web interface, in a project of an account, with a broker: remote_list is offered");
    ok(tools::available('remote_call'), "and remote_call");
    my ($call) = grep {$_->{function}{name} eq 'remote_call'} @{tools::native_list()};
    is_deeply($call->{function}{parameters}{required}, ['agent', 'tool'], "remote_call needs an agent and a tool");
    ok(exists $call->{function}{parameters}{properties}{arguments}, "and takes arguments");
}

sub offered {
    local $::UI = 1;
    local ($ai::ROOT, $ai::WORKSPACE) = ($root, $ws);
    return tools::remote_call_b72e(\@_);
}
sub listed {
    local $::UI = 1;
    local ($ai::ROOT, $ai::WORKSPACE) = ($root, $ws);
    return tools::remote_list_9c41([]);
}

# remote_list: the account's agents and their tools, as the broker gives them
$answer = {ok => JSON::XS::true(), agents => [
    {name => 'strix', online => JSON::XS::true(), tools => [
        {name => 'runner_verify', description => 'check the runners', params => [
            {name => 'word', type => 'string', required => JSON::XS::true()},
            {name => 'limit', type => 'integer', required => JSON::XS::false()}]},
        {name => 'runner_list', description => 'the runners', params => []},
    ]},
    {name => 'pi', online => JSON::XS::false(), tools => []},
]};
@asked = ();
my $text = listed();
is($asked[0]{op}, 'remote_tools', "remote_list asks the broker for the account's tools");
is($asked[0]{user}, 'acme', "of the project's account");
like($text, qr/^agent strix: connected$/m, "an agent that is connected is said so");
like($text, qr/^  runner_verify: check the runners \[arguments: word \(string\), limit \(integer, optional\)\]$/m,
    "a tool with its arguments, the optional ones marked");
like($text, qr/^  runner_list: the runners \[no arguments\]$/m, "a tool with none");
like($text, qr/^agent pi: not connected$/m, "an agent that is not connected");
like($text, qr/^  no tools$/m, "and one with no tools");

$answer = {ok => JSON::XS::true(), agents => []};
like(listed(), qr/no agent of this account is enrolled/, "no agent of the account: said so");

$answer = {ok => JSON::XS::false(), error => 'the broker is not reachable'};
like(eval { listed() } // $@, qr/the broker: the broker is not reachable/, "a broker that is not reachable: the error");

# remote_call: one tool of one agent, with the arguments as JSON, the output is the result
$answer = {ok => JSON::XS::true(), exit => 0, output => MIME::Base64::encode_base64("hello\n", '')};
@asked = ();
my $out = offered('strix', 'runner_verify', '{"word": "hi", "limit": 3}');
is($out, "hello\n", "the output of the tool is the result");
my $req = $asked[0];
is($req->{op}, 'call', "remote_call asks the broker for a call");
is($req->{project}, 'acme/alpha', "of the project");
is($req->{agent}, 'strix', "for the agent the model named");
is($req->{tool}, 'runner_verify', "and the tool");
is_deeply($req->{arguments}, {word => 'hi', limit => 3}, "with the arguments as JSON");
is($req->{timeout}, 60, "with a timeout");

{
    local $ai::AI_SESSION = 's-chat';
    offered('strix', 'runner_list', '');
    is($asked[-1]{session}, 's-chat', "the session that asked goes with the call (the broker's log)");
    is_deeply($asked[-1]{arguments}, {}, "no arguments: an empty object");
}

# a tool that fails: its exit code and its output are the error
$answer = {ok => JSON::XS::true(), exit => 2, output => MIME::Base64::encode_base64("no runner\n", '')};
eval { offered('strix', 'runner_verify', '{"word": "x"}') };
like($@, qr/exit code: 2, output: no runner/, "a tool that exits badly: the error with its output");

# a refusal of the broker or of the agent: the error says why
$answer = {ok => JSON::XS::false(), error => 'the agent strix has no tool nope (its tools: runner_list)'};
eval { offered('strix', 'nope', '') };
like($@, qr/the broker: the agent strix has no tool nope/, "a refusal is the error, with the reason");

# the arguments and the names: what is missing or not right is said before anything is asked
@asked = ();
eval { offered('strix', 'runner_verify', '[1, 2]') };
like($@, qr/the arguments are a JSON object/, "arguments that are not an object: refused");
eval { offered('strix', 'runner_verify', '{bad json') };
like($@, qr/the arguments are a JSON object/, "arguments that are not JSON: refused");
eval { offered('', 'runner_verify', '') };
like($@, qr/an agent is named/, "no agent named: refused");
eval { offered('strix', '', '') };
like($@, qr/a tool is named/, "no tool named: refused");
eval { local $::UI = 1; local ($ai::ROOT, $ai::WORKSPACE) = ($root, $root); tools::remote_call_b72e(['strix', 'x', '']) };
like($@, qr/not in an account's directory/, "a workspace outside the accounts: refused");
is(scalar(@asked), 0, "none of these asked the broker");

# a long output is cut for the chat
$answer = {ok => JSON::XS::true(), exit => 0, output => MIME::Base64::encode_base64('x' x 70_000, '')};
my $long = offered('strix', 'runner_list', '');
ok(length($long) < 70_000, "an output over the chat's limit is cut");
like($long, qr/\[\.\.\. cut here, there is more than 65536 bytes \.\.\.\]/, "and says so");

# a sub-agent's call is a job of the loop: its start asks the broker, its finish gives the result
$answer = {ok => JSON::XS::true(), exit => 0, output => MIME::Base64::encode_base64("from a job\n", '')};
{
    local $::UI = 1;
    local ($ai::ROOT, $ai::WORKSPACE) = ($root, $ws);
    local $tools::ASYNC = 1;
    my $job = tools::remote_call_b72e(['strix', 'runner_list', '']);
    is(ref($job), 'tools::job', "as a job for a sub-agent");
    my $got;
    $job->{start}->(sub { $got = $_[0] });
    is($job->{finish}->($got), "from a job\n", "its finish gives the output");
}

done_testing();
