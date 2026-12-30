#!/usr/bin/perl
# A turn whose pictures another model reads (the page's vision model setting, or the chat model sees none): that model is asked about each picture
# as a request of its own (no history, no tools), its answer goes into the chat as a tool result, and the chat's model answers. The
# pictures do not go to the chat's model. A redo asks the picture model again, from the pictures the question kept.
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

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
sub text_reply { my ($t) = @_; return [sse({choices => [{delta => {content => $t}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})] }
sub quiet(&) { my ($code) = @_; my $ret; TestAI::capture { $ret = $code->() }; return $ret }
sub spew_file { my ($f, $d) = @_; open(my $h, '>:raw', $f) or die "$f: $!"; print {$h} $d; close $h; return }

# the chat's model sees no pictures; vision-two (listed with vision) does
sub fresh {
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_PROVIDER => 'openai');
    $ai::WORKSPACE = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    chdir($ai::WORKSPACE);
    mkdir "$ai::WORKSPACE/uploads";
    spew_file("$ai::WORKSPACE/uploads/cat.png", $PNG);
    my $prov = $ai::AI_PROVIDER;
    %ai::MODEL_CAPS = ("$prov/chat-model" => [qw(completion tools)], "$prov/vision-two" => [qw(completion vision)]);
    $ai::SESSION_MODEL = 'chat-model';
    return;
}

fresh();
TestAI::mock_http(text_reply('a cat on a mat'), text_reply('it is a cat'));
quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\nwhat is it") };
my @r = @TestAI::REQUESTS;
like($r[0]{data}, qr/"model":"vision-two"/, 'the picture is asked of the vision model first');
like($r[0]{data}, qr{"type":"image_url"}, '  with the picture');
my @msgs0 = @{JSON::XS::decode_json($r[0]{data})->{messages}};
is(scalar(@msgs0), 1, '  and no chat history: its one message is the question with the picture');
like($r[-1]{data}, qr/"model":"chat-model"/, 'the chat model answers');
unlike($r[-1]{data}, qr{image_url}, '  with no picture in its request');
like($r[-1]{data}, qr/\[picture RESULT_d170/, '  and the check is in its request as a tool result');
like($r[-1]{data}, qr/a cat on a mat/, '  the check text is there');
is(ai::current_label(), 'openai/chat-model', 'the chat stays on its own model');

# a redo asks the picture model again, from the picture the question kept
TestAI::mock_http(text_reply('a dog on a mat'), text_reply('it is a dog'));
my $before = scalar @TestAI::REQUESTS;
quiet { ai::redo_turn() };
my @again = @TestAI::REQUESTS[$before .. $#TestAI::REQUESTS];
ok(@again >= 2, 'a redo makes the requests again');
like($again[0]{data}, qr/"model":"vision-two"/, 'the redo asks the picture model again');
like($again[0]{data}, qr{"type":"image_url"}, '  with the picture');
like($again[-1]{data}, qr/a dog on a mat/, 'the redo answer uses the new check');

done_testing();
