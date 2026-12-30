#!/usr/bin/perl
# The ask_medical tool: a medical question (and a picture, when the model sees pictures) goes to a model the server lists with
# the capability medical, and its answer comes back as the tool's text. And models_fresh: the server's model list is asked again
# when it is older than AI_MODELS_MAX_AGE, so a model copied to the server after the start is offered with no restart.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use MIME::Base64 ();
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

my $PNG = MIME::Base64::decode_base64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==");

my $LIST = {
    'openai/medgemma-2-26B-A4B-it-Q4_0_ROCMFP4' => [qw(completion tools vision medical)],
    'openai/med-text' => [qw(completion medical)],
    'openai/Qwen3.5-4B' => [qw(completion vision tools)],
};

sub fresh {
    my (%env) = @_;
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_PROVIDER => 'openai', %env);
    %ai::MODEL_CAPS = %$LIST;
    $ai::SESSION_MODEL = 'Qwen3.5-4B';
    $ai::WORKSPACE = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    chdir($ai::WORKSPACE);
    open(my $h, '>:raw', "$ai::WORKSPACE/xray.png") or die $!;
    print {$h} $PNG;
    close $h;
    return;
}

my @ASKED;
my $ANSWER = "<think>hmm</think>Likely iron-deficiency anemia; confirm with ferritin.";
{
    no warnings 'redefine';
    *ai::request_completion = sub {
        my ($msgs) = @_;
        push @ASKED, {model => $ai::SESSION_MODEL, msgs => $msgs, plain => $ai::PLAIN_ANSWER, pictures => $ai::FORCE_PICTURES,
                      thinking => ai::thinking_setting()};
        return ($ANSWER, undef, {});
    };
    *ai::record_usage = sub { 1 };
}

my $call = sub { my @a = @_; my $r = eval { tools::ask_medical_7c15(\@a) }; return defined $r ? $r : "ERROR: $@" };

# 1. the medical models and the tool's offer
{
    fresh();
    is_deeply([ai::medical_models()], ['openai/med-text', 'openai/medgemma-2-26B-A4B-it-Q4_0_ROCMFP4'], 'the medical models, in order');
    ok(tools::available('ask_medical'), 'offered when the list has a medical model');
    delete $ai::MODEL_CAPS{$_} for grep {/med/} keys %ai::MODEL_CAPS;
    ok(!tools::available('ask_medical'), 'not offered without one');
}

# 2. a question: to the first medical model, alone, with no tools; the thinking is cut
{
    fresh();
    @ASKED = ();
    my $r = $call->('Hb 9.1 g/dL, MCV 70 fL, woman 34: what is likely?', '', '');
    like($r, qr/\Aanswer of openai\/med-text:\nLikely iron-deficiency anemia/, 'the answer, named by its model');
    unlike($r, qr/hmm/, 'without the thinking');
    is($ASKED[0]{model}, 'med-text', 'asked the first medical model');
    is($ASKED[0]{plain}, 1, 'with no tools');
    is(scalar @{ $ASKED[0]{msgs} }, 1, 'the question alone, no history');
    ok(!$ASKED[0]{msgs}[0]{images}, 'no picture');
    is($ASKED[0]{thinking}, 'off', 'with thinking off, whatever the session has');
    is(ai::thinking_setting(), undef, "the session's thinking after it is its own again");
    @ASKED = ();
    local $::ORIG_ENV{AI_MEDICAL_THINKING} = 'low';
    $call->('q', '', '');
    is($ASKED[0]{thinking}, 'low', 'AI_MEDICAL_THINKING sets it');
}

# 2b. the chat model is itself medical: no ask_medical
{
    fresh();
    $ai::SESSION_MODEL = 'medgemma-2-26B-A4B-it-Q4_0_ROCMFP4';
    $ai::AI_PROVIDER = 'openai';
    ok(ai::current_medical(), 'the chat model is medical');
    ok(!tools::available('ask_medical'), 'and is not offered ask_medical');
    $ai::SESSION_MODEL = 'Qwen3.5-4B';
    ok(tools::available('ask_medical'), 'a chat model that is not medical is');
}

# 3. a loose model name, none/default as empty, a wrong name
{
    fresh();
    @ASKED = ();
    $call->('q', 'none', 'medgemma');
    is($ASKED[0]{model}, 'medgemma-2-26B-A4B-it-Q4_0_ROCMFP4', 'a loose name picks the model');
    @ASKED = ();
    $call->('q', '/', 'default');
    is($ASKED[0]{model}, 'med-text', 'default and / are empty');
    like($call->('q', '', 'Qwen3.5-4B'), qr/ERROR: Qwen3\.5-4B is not a medical model .*medical models: med-text, medgemma/,
        'a model that is not medical: the error names the medical ones');
    like($call->('', '', ''), qr/ERROR: no question/, 'no question');
}

# 4. a picture: to a medical model that sees pictures; refused for one that does not
{
    fresh();
    @ASKED = ();
    my $r = $call->('What does this X-ray show?', 'xray.png', 'medgemma');
    like($r, qr/\Aanswer of openai\/medgemma-2-26B-A4B-it-Q4_0_ROCMFP4 \(with the picture xray\.png\):/, 'the answer names the picture');
    is($ASKED[0]{msgs}[0]{images}[0]{mime}, 'image/png', 'the picture goes with the question');
    is($ASKED[0]{pictures}, 1, 'and is sent whatever AI_VISION says');
    like($call->('q', 'xray.png', 'med-text'), qr/ERROR: the medical model openai\/med-text does not see pictures/,
        'a medical model without vision: the picture is refused');
    like($call->('q', 'missing.png', 'medgemma'), qr/ERROR: not a file/, 'a missing picture');
}

# 5. no medical model at all
{
    fresh();
    %ai::MODEL_CAPS = ('openai/Qwen3.5-4B' => [qw(completion vision)]);
    like($call->('q', '', ''), qr/ERROR: no medical model is listed/, 'no medical model: said so');
}

# 5b. the pictures of a turn: a medical chat model that sees them reads them itself, before the setting
{
    local *ai::account_settings = sub { {vision_model => 'Qwen3.5-4B'} };
    fresh();
    $ai::SESSION_MODEL = 'medgemma-2-26B-A4B-it-Q4_0_ROCMFP4';
    is(ai::vision_label(), 'openai/medgemma-2-26B-A4B-it-Q4_0_ROCMFP4', 'a medical chat model reads the pictures itself');
    $ai::SESSION_MODEL = 'med-text';
    is(ai::vision_label(), 'openai/Qwen3.5-4B', 'a medical chat model that sees none: the setting reads them');
    $ai::SESSION_MODEL = 'Qwen3.5-4B';
    is(ai::vision_label(), 'openai/Qwen3.5-4B', 'another chat model: as before');
    local $::ORIG_ENV{AI_VISION} = 0;
    $ai::SESSION_MODEL = 'medgemma-2-26B-A4B-it-Q4_0_ROCMFP4';
    is(ai::vision_label(), undef, 'AI_VISION=0 still says no');
    like($tools::TOOLS->{look}{description}, qr/medical picture .* use ask_medical/, 'look points a medical picture to ask_medical');
}

# 6. models_fresh: the list is asked again when it is older than AI_MODELS_MAX_AGE, the new model is offered, a gone one is not
{
    fresh(AI_MODELS_MAX_AGE => 60);
    $ai::AI_ENDPOINT_URL = 'http://127.0.0.1:9';
    %ai::MODEL_CAPS = ('openai/Qwen3.5-4B' => [qw(completion vision)], 'openai/old-model' => [qw(completion)]);
    @ai::MODELS = ('Qwen3.5-4B', 'old-model');
    my $list = JSON::XS::encode_json({data => [
        {id => 'Qwen3.5-4B', capabilities => [qw(completion vision)]},
        {id => 'medgemma-2', capabilities => [qw(completion vision medical)]},
    ]});
    my $asks = 0;
    {
        no warnings 'redefine';
        *utils::http = sub { $asks++; $utils::http_error = undef; return $list };
    }
    %ai::MODELS_ASKED = (openai => time());
    ok(!tools::available('ask_medical'), 'a list asked just now is not asked again');
    is($asks, 0, 'no request');
    %ai::MODELS_ASKED = (openai => time() - 61);
    ok(tools::available('ask_medical'), 'an old list is asked again: the new medical model is offered');
    is($asks, 1, 'one request');
    is_deeply([sort @ai::MODELS], ['Qwen3.5-4B', 'medgemma-2'], 'the completion list has the new model');
    ok(!exists $ai::MODEL_CAPS{'openai/old-model'}, 'a model gone from the list is forgotten');
    ai::medical_models();
    is($asks, 1, 'and the fresh list is not asked again within the minute');
    $::ORIG_ENV{AI_MODELS_MAX_AGE} = 'off';
    %ai::MODELS_ASKED = ();
    ai::medical_models();
    is($asks, 1, 'off: never asked again');
}

done_testing();
