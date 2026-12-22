#!/usr/bin/perl
# The translate tool: a text goes to a model the server lists with the capability translation (TranslateGemma), in its own
# form (the text with the source and target language codes), and the translation comes back as the tool's text.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

my $LIST = {
    'openai/translategemma-27b-it-Q4_0_ROCMFP4' => [qw(completion tools translation)],
    'openai/Qwen3.5-4B' => [qw(completion vision tools)],
};

sub fresh {
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_PROVIDER => 'openai');
    %ai::MODEL_CAPS = %$LIST;
    $ai::SESSION_MODEL = 'Qwen3.5-4B';
    $ai::WORKSPACE = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    chdir($ai::WORKSPACE);
    return;
}

my @ASKED;
my $ANSWER = "Zou u mij de factuur voor vrijdag kunnen sturen?";
{
    no warnings 'redefine';
    *ai::request_completion = sub {
        my ($msgs) = @_;
        push @ASKED, {model => $ai::SESSION_MODEL, msgs => $msgs, plain => $ai::PLAIN_ANSWER, thinking => ai::thinking_setting()};
        return ($ANSWER, undef, {});
    };
    *ai::record_usage = sub { 1 };
}

my $call = sub { my @a = @_; my $r = eval { tools::translate_4e2b(\@a) }; return defined $r ? $r : "ERROR: $@" };

# 1. the translation models and the tool's offer
{
    fresh();
    is_deeply([ai::translation_models()], ['openai/translategemma-27b-it-Q4_0_ROCMFP4'], 'the translation models');
    ok(tools::available('translate'), 'offered when the list has a translation model');
    $ai::SESSION_MODEL = 'translategemma-27b-it-Q4_0_ROCMFP4';
    ok(!tools::available('translate'), 'not offered when the chat model is one itself');
    fresh();
    delete $ai::MODEL_CAPS{'openai/translategemma-27b-it-Q4_0_ROCMFP4'};
    ok(!tools::available('translate'), 'not offered without one');
}

# 2. a translation with both languages: TranslateGemma's item, alone, no tools, thinking off
{
    fresh();
    @ASKED = ();
    my $r = $call->('Could you please send me the invoice by Friday?', 'Dutch', 'en', '');
    is($r, "translation by openai/translategemma-27b-it-Q4_0_ROCMFP4 (en to nl):\n$ANSWER", 'the translation, named by its model');
    is($ASKED[0]{model}, 'translategemma-27b-it-Q4_0_ROCMFP4', 'asked the translation model');
    is($ASKED[0]{plain}, 1, 'with no tools');
    is($ASKED[0]{thinking}, 'off', 'with thinking off');
    is(scalar @{ $ASKED[0]{msgs} }, 1, 'the text alone, no history');
    is_deeply($ASKED[0]{msgs}[0]{translate}, {source => 'en', target => 'nl'}, 'the languages as codes (Dutch: nl)');
    my $w = ai::wire_message($ASKED[0]{msgs}[0]);
    is_deeply($w->{content}, [{type => 'text', source_lang_code => 'en', target_lang_code => 'nl',
                               text => 'Could you please send me the invoice by Friday?'}], 'sent as TranslateGemma\'s one item');
    ok(!exists $w->{translate}, 'without the tool\'s own field');
    is(ai::thinking_setting(), undef, "the session's thinking after it is its own again");
}

# 3. the languages: codes as they are, pt_BR as pt-BR, names with a region, no source: the template's instruction, plain
{
    fresh();
    @ASKED = ();
    $call->('Bom dia', 'German (Germany)', 'pt_BR', '');
    is_deeply($ASKED[0]{msgs}[0]{translate}, {source => 'pt-BR', target => 'de'}, 'pt_BR and a name with a region');
    @ASKED = ();
    my $r = $call->("  Goedemorgen  \n", 'en', 'auto', 'none');
    ok(!$ASKED[0]{msgs}[0]{translate}, 'no source: a plain turn');
    like($ASKED[0]{msgs}[0]{content}, qr/\AProduce only the English \(en\) translation.*into English:\n\n\nGoedemorgen\z/s,
         "with the template's instruction");
    like($r, qr/\(\? to en\)/, 'the source shown as not known');
}

# 4. the errors name what would do
{
    fresh();
    like($call->('x', 'Klingon', 'en', ''), qr/the target language 'Klingon' is not known: give a code/, 'an unknown language');
    like($call->('', 'nl', 'en', ''), qr/no text is given/, 'no text');
    like($call->('x', '', 'en', ''), qr/no target language is given/, 'no target');
    like($call->('x', 'nl', 'en', 'qwen'), qr/qwen is not a translation model .*translategemma-27b-it-Q4_0_ROCMFP4/,
         'a model that is not one, with the ones there are');
    @ASKED = ();
    $call->('x', 'nl', 'en', 'translategemma');
    is($ASKED[0]{model}, 'translategemma-27b-it-Q4_0_ROCMFP4', 'a loose model name');
    delete $ai::MODEL_CAPS{'openai/translategemma-27b-it-Q4_0_ROCMFP4'};
    like($call->('x', 'nl', 'en', ''), qr/no translation model is listed/, 'none listed');
}

done_testing();
