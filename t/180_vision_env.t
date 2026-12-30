#!/usr/bin/perl
# The page's setting names the vision model of the pictures: it wins over the chat's own model when that sees pictures too
# (vision_label), and it is the model that answers the turn. Unset, or not a vision model the server lists, the chat's
# own model reads them as before.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

my $LIST = {
    'openai/vis-gemma' => [qw(completion vision tools)],
    'openai/Qwen3.5-4B' => [qw(completion vision)],
    'openai/text-1' => [qw(completion tools)],
};

sub fresh {
    my ($chat, %env) = @_;
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_PROVIDER => 'openai', %env);
    %ai::MODEL_CAPS = %$LIST;
    $ai::SESSION_MODEL = $chat;
    return;
}

# the chat's own model sees pictures: it reads them, unless the setting names another vision model
fresh('Qwen3.5-4B');
is(ai::vision_label(), 'openai/Qwen3.5-4B', 'no setting: the chat model sees pictures, it reads them');

local *ai::account_settings = sub { {vision_model => 'vis-gemma'} };
fresh('Qwen3.5-4B');
is(ai::vision_label(), 'openai/vis-gemma', 'the setting (an id) wins over the chat model that sees pictures');

local *ai::account_settings = sub { {vision_model => 'openai/vis-gemma'} };
fresh('Qwen3.5-4B');
is(ai::vision_label(), 'openai/vis-gemma', 'the setting (a label) wins too');

local *ai::account_settings = sub { {vision_model => 'vis-gemma'} };
fresh('text-1');
is(ai::vision_label(), 'openai/vis-gemma', 'a chat model that sees no pictures: the setting reads them');

local *ai::account_settings = sub { {vision_model => 'not-listed'} };
fresh('Qwen3.5-4B');
is(ai::vision_label(), 'openai/Qwen3.5-4B', 'the setting not listed: the chat model reads them');

local *ai::account_settings = sub { {vision_model => 'vis-gemma'} };
fresh('Qwen3.5-4B', AI_VISION => 0);
is(ai::vision_label(), undef, 'AI_VISION=0: no model reads pictures, whatever the setting says');

{
    local *ai::account_settings = sub { {} };
    fresh("vis-gemma", AI_VISION_MODEL => "Qwen3.5-4B");
    is(ai::vision_label(), "openai/vis-gemma", "AI_VISION_MODEL in the environment is not read: the chat model looks itself");
}

done_testing();
