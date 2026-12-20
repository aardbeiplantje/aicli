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
    is(ai::model_setting('agent_model', 'AI_AGENT_MODEL'), '', 'no account setting and no environment: empty');
    local *ai::account_settings = sub { {vision_model => ''} };
    is(ai::model_setting('vision_model', 'AI_VISION_MODEL'), 'env-vision', 'an empty account setting: the environment');
}

done_testing();
