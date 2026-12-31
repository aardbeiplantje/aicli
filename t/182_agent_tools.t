#!/usr/bin/perl
# The agent tool takes the tools its sub-agent may use (a comma separated list of names). None given: all of them but agent and image.
# A name that is no tool, or agent or image, makes the call an error (the agent is not started). The sub-agent's request offers only
# those tools.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;
use JSON::XS ();

TestAI::setup(AI_TOOL_CALLS => 'native', AI_PROVIDER => 'openai');
my $prov = $ai::AI_PROVIDER;
%ai::MODEL_CAPS = ("$prov/chat-model" => [qw(completion tools)], "$prov/other-model" => [qw(completion tools)]);
$ai::SESSION_MODEL = 'chat-model';

# the launch: the names become the agent's allowed tools
{
    my $a = agent::launch('look at it', 'read, grep');
    is_deeply([sort keys %{$a->{allowed}}], ['grep', 'read'], 'the named tools are the agent\'s allowed tools');
    ok(!$a->{error}, '  and there is no error');
}
{
    my $a = agent::launch('look at it', '');
    ok(!defined $a->{allowed}, 'none given: all tools (allowed is undef)');
}
{
    my $a = agent::launch('look at it', 'read,agent');
    like($a->{error} // '', qr/agent/, 'agent cannot be given to a sub-agent: the call is an error');
    ok($a->{done}, '  and the agent is done, not started');
}
{
    my $a = agent::launch('look at it', 'no-such-tool');
    like($a->{error} // '', qr/no-such-tool/, 'a name that is no tool is an error');
}

# the model: one the server lists (an id, or the label), none given: the default (undef)
{
    my $a = agent::launch('look at it', '', 'other-model');
    is($a->{model}, 'other-model', 'a listed model is the sub-agent\'s model (its id)');
    my $b = agent::launch('look at it', '', "$prov/other-model");
    is($b->{model}, 'other-model', '  a label works too');
    my $c = agent::launch('look at it', '', 'not-listed');
    like($c->{error} // '', qr/not-listed/, 'a model the server does not list is an error');
    ok($c->{done}, '  and the agent is not started');
    my $d = agent::launch('look at it', '', '');
    ok(!defined $d->{model}, 'none given: the default model (undef)');
}

# the request of a sub-agent offers only its tools
{
    my $json = do {
        local $ai::IN_AGENT = 1;
        local $ai::AGENT_TOOLS = {read => 1, grep => 1};
        ai::build_request([{role => 'user', content => 'x'}]);
    };
    my $req = JSON::XS::decode_json($json);
    is_deeply([sort map {$_->{function}{name}} @{$req->{tools} // []}], ['grep', 'read'], 'the sub-agent request offers only its tools');
}
{
    my $json = do {
        local $ai::IN_AGENT = 1;
        local $ai::AGENT_TOOLS = undef;
        ai::build_request([{role => 'user', content => 'x'}]);
    };
    my $req = JSON::XS::decode_json($json);
    my %names = map {($_->{function}{name} => 1)} @{$req->{tools} // []};
    ok($names{read} && !$names{agent} && !$names{image}, 'no tools given: all but agent and image');
}

# the model defaults: the account's setting, else the environment's (deploy.sh writes it), else nothing
{
    no warnings 'redefine';
    local $::ORIG_ENV{AI_VISION_MODEL} = 'env-vision';
    local *ai::account_settings = sub { {vision_model => 'account-vision', agent_model => ''} };
    is(ai::model_setting('vision_model', 'AI_VISION_MODEL'), 'account-vision', 'the account setting beats the environment');
    is(ai::model_setting('agent_model'), '', 'no account setting: empty');
    # the model of a sub-agent's request: the call's, else the setting, else the chat's of that moment; never the environment's
    local $::ORIG_ENV{AI_AGENT_MODEL} = 'env-model';
    my $used;
    local *ai::build_request = sub { $used = $ai::SESSION_MODEL; die "enough\n" };
    my $step = sub { my ($m) = @_; $used = undef; my $a = agent->new('look', undef, $m); eval { $a->request }; return $used };
    local $ai::SESSION_MODEL = 'chat-one';
    is($step->(), 'chat-one', 'no setting: the model of the main chat, not AI_AGENT_MODEL');
    $ai::SESSION_MODEL = 'chat-two';
    is($step->(), 'chat-two', 'another model selected in the chat: that one');
    is($step->('call-model'), 'call-model', "the call's own model goes first");
    local *ai::account_settings = sub { {agent_model => 'account-agent'} };
    is($step->(), 'account-agent', 'a model selected in the settings: that one');
    local *ai::account_settings = sub { {vision_model => ''} };
    is(ai::model_setting('vision_model', 'AI_VISION_MODEL'), 'env-vision', 'an empty account setting: the environment');
}

# a call of the agent tool, native or in the text, hands tools and model on to the launch (the syntax names all three)
{
    is_deeply(tools::native_args('agent', '{"task":"look","tools":"read,grep","model":"chat-model"}'), ['look', 'read,grep', 'chat-model'],
        'a native call: task, tools and model');
    is_deeply(tools::native_args('agent', '{"task":"look"}'), ['look', '', ''], 'a native call with the task only: the others empty');
    my ($c) = ai::parse_tool_calls("///AGENT_f2a8+EO_9d31+EO_4e6b+EO_a3c8\nlook\nEO_9d31\nread\nEO_4e6b\n\nEO_a3c8\nAGENT_f2a8\n");
    is_deeply($c->{args}, ['look', 'read', ''], 'a text call: task, tools and model');
    ($c) = ai::parse_tool_calls("///AGENT_f2a8+EO_9d31\nlook\nEO_9d31\nAGENT_f2a8\n");
    is_deeply($c->{args}, ['look', '', ''], 'a text call in the older form (task only): the others empty');
}

done_testing();
