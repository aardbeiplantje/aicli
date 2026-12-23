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
    'openai/translategemma-27b-it-Q4_0_ROCMFP4' => [qw(completion tools vision translation)],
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
        push @ASKED, {model => $ai::SESSION_MODEL, msgs => $msgs, plain => $ai::PLAIN_ANSWER, thinking => ai::thinking_setting(),
                      pictures => $ai::FORCE_PICTURES, wire => ai::wire_message($msgs->[0])};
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

# 1b. the smallest translation model first (the default); a bigger one by a loose name
{
    fresh();
    $ai::MODEL_CAPS{'openai/translategemma-4b-it-Q4_0_ROCMFP4'} = [qw(completion vision translation)];
    is_deeply([ai::translation_models()], ['openai/translategemma-4b-it-Q4_0_ROCMFP4', 'openai/translategemma-27b-it-Q4_0_ROCMFP4'],
              'the smallest first');
    @ASKED = ();
    $call->('Hello', 'nl', 'en', '');
    is($ASKED[0]{model}, 'translategemma-4b-it-Q4_0_ROCMFP4', 'the default: the smallest');
    @ASKED = ();
    $call->('Hello', 'nl', 'en', '27b');
    is($ASKED[0]{model}, 'translategemma-27b-it-Q4_0_ROCMFP4', 'a bigger one by a loose name');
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
    like($call->('', 'nl', 'en', ''), qr/no text, image or file is given/, 'no text');
    like($call->('x', '', 'en', ''), qr/no target language is given/, 'no target');
    like($call->('x', 'nl', 'en', 'qwen'), qr/qwen is not a translation model .*translategemma-27b-it-Q4_0_ROCMFP4/,
         'a model that is not one, with the ones there are');
    @ASKED = ();
    $call->('x', 'nl', 'en', 'translategemma');
    is($ASKED[0]{model}, 'translategemma-27b-it-Q4_0_ROCMFP4', 'a loose model name');
    delete $ai::MODEL_CAPS{'openai/translategemma-27b-it-Q4_0_ROCMFP4'};
    like($call->('x', 'nl', 'en', ''), qr/no translation model is listed/, 'none listed');
}

# 5. a picture's text: TranslateGemma's image item with the codes (a data: URL); no source: the picture with an instruction
{
    fresh();
    my $png = "\x89PNG\r\n\x1a\n".("\0" x 32);
    open(my $fh, '>:raw', 'sign.png') or die $!; print {$fh} $png; close($fh) or die $!;
    @ASKED = ();
    my $r = $call->('', 'nl', 'en', '', 'sign.png');
    is_deeply($ASKED[0]{wire}{content}, [{type => 'image', source_lang_code => 'en', target_lang_code => 'nl',
              url => 'data:image/png;base64,'.MIME::Base64::encode_base64($png, '')}], 'the image item with the codes');
    ok(!exists $ASKED[0]{wire}{images}, 'no picture parts besides it');
    like($r, qr/translation by \S+ \(en to nl\) of the text of sign\.png:\nZou u/, 'the answer names the picture');
    @ASKED = ();
    $call->('', 'German', '', '', 'sign.png');
    ok($ASKED[0]{pictures}, 'no source: the picture sent');
    is(ref $ASKED[0]{wire}{content}, 'ARRAY', 'as parts');
    like($ASKED[0]{wire}{content}[0]{text}, qr/\ATranslate the text in this picture into German \(de\)/, 'with the instruction');
    is($ASKED[0]{wire}{content}[1]{type}, 'image_url', 'and the picture');
    open($fh, '>:raw', 'x.gif') or die $!; print {$fh} "GIF89a".("\0" x 20); close($fh) or die $!;
    like($call->('', 'nl', 'en', '', 'x.gif'), qr/reads PNG and JPEG pictures: convert x\.gif/, 'a GIF: convert it first');
    like($call->('', 'nl', 'en', '', 'nothere.png'), qr/not a file/, 'no such picture');
    like($call->('hello', 'nl', 'en', '', 'sign.png'), qr/give one of text, image or file/, 'text and a picture');
    $ai::MODEL_CAPS{'openai/translategemma-27b-it-Q4_0_ROCMFP4'} = [qw(completion translation)];
    like($call->('', 'nl', 'en', '', 'sign.png'), qr/does not see pictures/, 'a model without vision');
}

# 6. a document: its text in parts, each a request, the translations joined; output writes them to a file
{
    fresh();
    open(my $fh, '>', 'note.txt') or die $!;
    print {$fh} join("\n\n", map {"Paragraph $_. ".('word ' x 60)} 1 .. 6); close($fh) or die $!;
    local $::ORIG_ENV{AI_TRANSLATE_PART} = 800;
    @ASKED = ();
    my $r = $call->('', 'nl', 'en', '', '', 'note.txt');
    ok(@ASKED > 1, scalar(@ASKED).' parts, each a request');
    like($ASKED[0]{msgs}[0]{content}, qr/\AParagraph 1\. /, 'the first part starts with the first paragraph');
    ok(!grep({length($_->{msgs}[0]{content}) > 800} @ASKED), 'no part longer than AI_TRANSLATE_PART');
    like($r, qr/of note\.txt \(\d+ parts\):\nZou u.*\n\nZou u/s, 'the translations joined');
    @ASKED = ();
    $r = $call->('', 'nl', 'en', '', '', 'note.txt', 'note.nl.txt');
    like($r, qr/written to note\.nl\.txt .*\n\[aicli file\] note\.nl\.txt\z/s, 'written to the output, offered as a file');
    ok(-s 'note.nl.txt', 'the file is there');
}

# 7. the translation model as the chat's model: its request has no tools and no system prompt, and an uploaded document goes in
#    as its text after the user's words (pictures are not read as text); a long one cut, with a note
{
    fresh();
    $ai::SESSION_MODEL = 'translategemma-27b-it-Q4_0_ROCMFP4';
    mkdir('uploads') or die $!;
    open(my $fh, '>', 'uploads/memo.txt') or die $!; print {$fh} "The gate closes at noon.\n"; close($fh) or die $!;
    open($fh, '>:raw', 'uploads/p.png') or die $!; print {$fh} "\x89PNG\r\n\x1a\n".("\0" x 32); close($fh) or die $!;
    my @msgs = ({role => 'system', content => 'You are a coding agent with tools.'},
                {role => 'user', content => "Uploaded: uploads/memo.txt, uploads/p.png\n\ntranslate to french"});
    my $req = $::JSON->decode(ai::build_request(\@msgs));
    ok(!exists $req->{tools}, 'no tools in the request');
    is(scalar @{$req->{messages}}, 1, 'no system prompt');
    is($req->{messages}[0]{content}, "translate to french\n\nThe gate closes at noon.", "the user's words, then the document's text");
    is($msgs[1]{content}, "Uploaded: uploads/memo.txt, uploads/p.png\n\ntranslate to french", 'the history itself unchanged');
    {
        local $::ORIG_ENV{AI_DOCUMENT_INLINE} = 8;
        $req = $::JSON->decode(ai::build_request(\@msgs));
        like($req->{messages}[0]{content}, qr/\Atranslate to french\n\nThe gate\n\n\[the document has 24 characters: only the first 8/,
             'a long document cut, with a note');
    }
    $ai::SESSION_MODEL = 'Qwen3.5-4B';
    $req = $::JSON->decode(ai::build_request(\@msgs));
    ok($req->{tools} && @{$req->{tools}}, 'another chat model keeps its tools');
    is($req->{messages}[0]{role}, 'system', 'and its system prompt');
}

done_testing();
