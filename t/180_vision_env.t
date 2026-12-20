#!/usr/bin/perl
# AI_VISION_MODEL names the vision model of the pictures: it wins over the chat's own model when that sees pictures too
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

# the chat's own model sees pictures: it reads them, unless AI_VISION_MODEL names another vision model
fresh('Qwen3.5-4B');
is(ai::vision_label(), 'openai/Qwen3.5-4B', 'no AI_VISION_MODEL: the chat model sees pictures, it reads them');

fresh('Qwen3.5-4B', AI_VISION_MODEL => 'vis-gemma');
is(ai::vision_label(), 'openai/vis-gemma', 'AI_VISION_MODEL (an id) wins over the chat model that sees pictures');

fresh('Qwen3.5-4B', AI_VISION_MODEL => 'openai/vis-gemma');
is(ai::vision_label(), 'openai/vis-gemma', 'AI_VISION_MODEL (a label) wins too');

fresh('text-1', AI_VISION_MODEL => 'vis-gemma');
is(ai::vision_label(), 'openai/vis-gemma', 'a chat model that sees no pictures: AI_VISION_MODEL reads them');

fresh('Qwen3.5-4B', AI_VISION_MODEL => 'not-listed');
is(ai::vision_label(), 'openai/Qwen3.5-4B', 'AI_VISION_MODEL not listed: the chat model reads them');

fresh('Qwen3.5-4B', AI_VISION_MODEL => 'vis-gemma', AI_VISION => 0);
is(ai::vision_label(), undef, 'AI_VISION=0: no model reads pictures, whatever AI_VISION_MODEL says');

done_testing();
