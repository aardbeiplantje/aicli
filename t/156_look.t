#!/usr/bin/perl
# The look tool: a picture of the workspace goes to a vision model for one question, and its answer comes back as the tool's text.
# The model is the one the picture turns use (the chat's own when it sees pictures, else AI_VISION_MODEL, else Qwen3.5-4B), or
# the one the call names (a vision model the server lists for the provider). A sub-agent has no look.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use MIME::Base64 ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

my $PNG = MIME::Base64::decode_base64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==");

# the server's list: two vision models, a text model, an image model
my $LIST = {
    'openai/vis-gemma' => [qw(completion vision tools)],
    'openai/Qwen3.5-4B' => [qw(completion vision)],
    'openai/text-1' => [qw(completion tools)],
    'openai/z-image-turbo' => [qw(image)],
};

# a session on the provider, with the list and a workspace holding uploads/cat.png
sub fresh {
    my ($chat, %env) = @_;
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_PROVIDER => 'openai', %env);
    %ai::MODEL_CAPS = %$LIST;
    $ai::SESSION_MODEL = $chat;
    $ai::WORKSPACE = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    chdir($ai::WORKSPACE);
    mkdir "$ai::WORKSPACE/uploads";
    open(my $h, '>:raw', "$ai::WORKSPACE/uploads/cat.png") or die $!;
    print {$h} $PNG;
    close $h;
    return;
}

# the request_completion stand-in: records what it was asked and answers
my @ASKED;
my $ANSWER = "a cat";
{
    no warnings 'redefine';
    *ai::request_completion = sub {
        my ($msgs) = @_;
        push @ASKED, {model => $ai::SESSION_MODEL, msgs => $msgs, turn_pictures => $ai::TURN_PICTURES};
        return ($ANSWER, undef, {});
    };
    *ai::record_usage = sub { 1 };
}

# 1. the selection and its defaults
{
    fresh('text-1', AI_VISION => undef, AI_VISION_MODEL => undef);
    is_deeply([ai::vision_models()], ['openai/Qwen3.5-4B', 'openai/vis-gemma'], 'the vision models of the provider, in order');
    is(ai::vision_pick('vis-gemma'), 'openai/vis-gemma', 'a vision model is picked by its id');
    is(ai::vision_pick('openai/vis-gemma'), 'openai/vis-gemma', '  or by its label');
    is(ai::vision_pick('text-1'), undef, 'a model without the vision capability is not picked');
    is(ai::vision_pick('nope'), undef, 'an unknown model is not picked');
    is(ai::vision_label(), 'openai/Qwen3.5-4B', 'a text chat: the picture turns use the default vision model (Qwen3.5-4B, else the first)');
    ok(tools::available('look'), 'the look tool is offered with a vision model listed');
}
{
    fresh('text-1', AI_VISION => undef, AI_VISION_MODEL => 'vis-gemma');
    is(ai::vision_label(), 'openai/vis-gemma', 'AI_VISION_MODEL names the default by its id');
}
{
    fresh('vis-gemma', AI_VISION => undef, AI_VISION_MODEL => undef);
    is(ai::vision_label(), 'openai/vis-gemma', 'a vision chat: its own model is the picture default');
}
{
    fresh('text-1', AI_VISION => 0, AI_VISION_MODEL => undef);
    is(ai::vision_label(), undef, 'AI_VISION=0: the picture turns have no vision model');
    is(ai::vision_default(), 'openai/Qwen3.5-4B', '  but look still has its default');
    ok(tools::available('look'), 'and look is still offered');
}
{
    fresh('text-1');
    $ai::MODEL_CAPS{'openai/vis-gemma'} = [qw(completion tools)];
    $ai::MODEL_CAPS{'openai/Qwen3.5-4B'} = [qw(completion tools)];
    ok(!tools::available('look'), 'no vision model listed: look is not offered');
}
{
    fresh('text-1');
    local $ai::IN_AGENT = 1;
    ok(!tools::available('look'), 'a sub-agent has no look');
}

# 2. the call: the default, then a named model
{
    fresh('text-1', AI_VISION_MODEL => undef);
    @ASKED = ();
    my $out = tools::look_6d2e(['uploads/cat.png', 'what is it?', '']);
    is(scalar(@ASKED), 1, 'one request to the vision model');
    is($ASKED[0]{model}, 'Qwen3.5-4B', '  the default one, by its id');
    is($ASKED[0]{turn_pictures}, 0, '  with the picture note off (the chat\'s own turns only)');
    my $m = $ASKED[0]{msgs}[0];
    is($m->{content}, 'what is it?', '  the question is the message');
    is($m->{images}[0]{path}, 'uploads/cat.png', '  the picture is attached under its workspace name');
    is($m->{images}[0]{mime}, 'image/png', '  as a PNG');
    is(length(MIME::Base64::decode_base64($m->{images}[0]{data})), length($PNG), '  with its bytes');
    is($out, "answer of openai/Qwen3.5-4B about uploads/cat.png:\na cat", 'the tool gives back the answer, with the model it came from');
}
{
    fresh('text-1', AI_VISION_MODEL => undef);
    @ASKED = ();
    tools::look_6d2e(['uploads/cat.png', '', 'vis-gemma']);
    is($ASKED[0]{model}, 'vis-gemma', 'a named vision model is asked instead of the default');
    is($ASKED[0]{msgs}[0]{content}, 'Describe this picture.', 'an empty question asks for a description');
}
{
    fresh('vis-gemma', AI_VISION_MODEL => undef);
    @ASKED = ();
    tools::look_6d2e(['uploads/cat.png', 'x', '']);
    is($ASKED[0]{model}, 'vis-gemma', 'a vision chat without a name: its own model answers');
}

# 3. the errors
{
    fresh('text-1');
    @ASKED = ();
    eval { tools::look_6d2e(['uploads/cat.png', 'x', 'text-1']) };
    like($@, qr/text-1 is not a vision model the server lists/, 'a model without vision is refused, with the list of the vision models');
    eval { tools::look_6d2e(['uploads/missing.png', 'x', '']) };
    like($@, qr/not a file/, 'a picture that is not there is refused');
    eval { tools::look_6d2e(['', 'x', '']) };
    like($@, qr/no picture is given/, 'no picture is refused');
    is(scalar(@ASKED), 0, 'no request was sent for a refused call');
}
{
    fresh('text-1');
    local $ai::TURN_PICTURES = 0;
    no warnings 'redefine';
    local *ai::request_completion = sub { return ('', 'HTTP 500', {}) };
    eval { tools::look_6d2e(['uploads/cat.png', 'x', '']) };
    like($@, qr/the vision model openai\/Qwen3.5-4B failed: HTTP 500/, 'a failed request is reported with the model');
}
{
    fresh('text-1');
    no warnings 'redefine';
    local *ai::request_completion = sub { return ("  ", undef, {}) };
    eval { tools::look_6d2e(['uploads/cat.png', 'x', '']) };
    like($@, qr/gave no answer/, 'an empty answer is reported');
}

# 4. the picture reaches the model asked, whatever the chat's own flags say (AI_VISION=0 here: the chat sees no pictures)
{
    fresh('text-1', AI_VISION => 0, AI_VISION_MODEL => undef);
    my $msg = {role => 'user', content => 'what is it?', images => [{path => 'uploads/cat.png', mime => 'image/png', data => 'AAAA'}]};
    my $plain = ai::wire_message($msg);
    ok(!ref($plain->{content}), 'a chat that sees no pictures gets the picture name, as text');
    my $asked = do { local $ai::FORCE_PICTURES = 1; ai::wire_message($msg) };
    is(ref($asked->{content}), 'ARRAY', 'a look request sends the picture as a part, with AI_VISION=0');
    is($asked->{content}[1]{type}, 'image_url', '  as an image_url');
    @ASKED = ();
    my $out = tools::look_6d2e(['uploads/cat.png', 'x', 'Qwen3.5-4B']);
    is($ASKED[0]{msgs}[0]{images}[0]{mime}, 'image/png', 'look attaches the picture for the model it asks');
}

# 5. the look request carries no tools (a tool call from the vision model would come back as no answer)
{
    fresh('text-1', AI_VISION_MODEL => undef);
    my $plain = do { local $ai::PLAIN_ANSWER = 1; ai::build_request([{role => 'user', content => 'x'}]) };
    unlike($plain, qr/"tools"/, 'a plain-answer request has no tools');
    my $normal = ai::build_request([{role => 'user', content => 'x'}]);
    like($normal, qr/"tools"/, 'an ordinary request still has its tools');
}

done_testing();
