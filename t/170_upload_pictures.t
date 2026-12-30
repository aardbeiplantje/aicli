#!/usr/bin/perl
# A picture the page uploaded ("Uploaded: uploads/cat.png" at the start of the message) goes to the model with the message when the
# current model sees pictures: its entry in the server's list has the capability vision, or AI_VISION says so. The picture is kept in
# the message as the image tool's pictures are (so the chat's requests stay the same bytes), and sent as an image part. A model that
# does not see pictures gets the text alone, and so does a file that is not a picture, a file out of uploads/, or a file that is not
# there.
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

my $J = JSON::XS->new->canonical(1)->utf8;
my $PNG = MIME::Base64::decode_base64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==");

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
sub text_reply { my ($t) = @_; return [sse({choices => [{delta => {content => $t}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})] }
sub quiet(&) { my ($code) = @_; my $ret; TestAI::capture { $ret = $code->() }; return $ret }
sub spew_file { my ($f, $d) = @_; open(my $h, '>:raw', $f) or die "$f: $!"; print {$h} $d; close $h; return }

# a session with a model of the list's, a workspace with uploads/cat.png, uploads/notes.txt and a picture out of uploads/
sub fresh {
    my (%env) = @_;
    TestAI::setup(AI_TOOL_CALLS => 'native', %env);
    TestAI::mock_http(map {text_reply('a cat')} 1 .. 10); # a few turns in one session
    $ai::WORKSPACE = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    chdir($ai::WORKSPACE);
    mkdir "$ai::WORKSPACE/uploads";
    spew_file("$ai::WORKSPACE/uploads/cat.png", $PNG);
    spew_file("$ai::WORKSPACE/uploads/notes.txt", "some text\n");
    spew_file("$ai::WORKSPACE/top.png", $PNG);
    $ai::SESSION_MODEL = 'vision-model';
    %ai::MODEL_CAPS = ();
    return ai::current_label();
}
sub user_message { my ($text) = @_; my @m = grep {$_->{role} eq 'user' && ($_->{content} // '') =~ /\Q$text\E/} ai::load_messages(); return $m[-1] }

# 1. a model that sees pictures: the picture goes with the message, in the chat and in the request
{
    my $label = fresh();
    %ai::MODEL_CAPS = ($label => [qw(completion vision)]);
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\nwhat is in it?") };
    my $u = user_message('what is in it?');
    is(scalar(@{$u->{images} // []}), 1, 'the message keeps its picture');
    is($u->{images}[0]{path}, 'uploads/cat.png', '  under its name in the workspace');
    is($u->{images}[0]{mime}, 'image/png', '  as a PNG');
    like($TestAI::REQUESTS[0]{data}, qr{"type":"image_url"}, 'the request sends it as an image part');
    like($TestAI::REQUESTS[0]{data}, qr{data:image/png;base64,}, '  as a data URL');
    like($TestAI::REQUESTS[0]{data}, qr{what is in it\?}, 'and the text is there too');
}

# 2. a model that does not see pictures: the text alone, as before
{
    my $label = fresh();
    %ai::MODEL_CAPS = ($label => [qw(completion)]);
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\nwhat is in it?") };
    ok(!@{user_message('what is in it?')->{images} // []}, 'a model without vision: no picture is kept');
    unlike($TestAI::REQUESTS[0]{data}, qr{image_url}, '  and none is sent');
}

# 3. the list says nothing about the model (no list at all): no picture
{
    fresh();
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\nno list") };
    ok(!@{user_message('no list')->{images} // []}, 'no list: no picture');
}

# 4. what is not a picture, is out of uploads/, or is not there is not sent
{
    my $label = fresh();
    %ai::MODEL_CAPS = ($label => [qw(completion vision)]);
    quiet { ai::chat_completion("Uploaded: uploads/notes.txt\n\nread it") };
    ok(!@{user_message('read it')->{images} // []}, 'a file that is not a picture: none');
    quiet { ai::chat_completion("Uploaded: top.png\n\nout of uploads") };
    ok(!@{user_message('out of uploads')->{images} // []}, 'a picture out of uploads/: none');
    quiet { ai::chat_completion("Uploaded: uploads/../top.png\n\nescape") };
    ok(!@{user_message('escape')->{images} // []}, 'a way out of uploads/ (..): none');
    quiet { ai::chat_completion("Uploaded: uploads/gone.png\n\nmissing") };
    ok(!@{user_message('missing')->{images} // []}, 'a file that is not there: none');
    quiet { ai::chat_completion("Uploaded: uploads/cat.png, uploads/cat.png\n\ntwo") };
    is(scalar(@{user_message('two')->{images} // []}), 2, 'two pictures in one message: both are kept');
}

# 5. AI_VISION overrides the list: 0 turns pictures off, 1 turns them on for a model the list does not mark
{
    my $label = fresh(AI_VISION => 0);
    %ai::MODEL_CAPS = ($label => [qw(completion vision)]);
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\noff") };
    ok(!@{user_message('off')->{images} // []}, 'AI_VISION=0: no picture, though the list has vision');
    $label = fresh(AI_VISION => 1);
    %ai::MODEL_CAPS = ();
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\non") };
    is(scalar(@{user_message('on')->{images} // []}), 1, 'AI_VISION=1: a picture, though the list says nothing');
}

# 6. a message without the upload line has no picture, even for a vision model
{
    my $label = fresh();
    %ai::MODEL_CAPS = ($label => [qw(completion vision)]);
    quiet { ai::chat_completion("what is uploads/cat.png?") };
    ok(!@{user_message('what is uploads')->{images} // []}, 'a message that only names the file: no picture');
}

# 7. the chat's model sees no pictures, and another model of the list does: that model answers the picture, for this turn; the chat
#    keeps its own model, and the page is told which model looks at the picture
{
    my $label = fresh();
    my $prov = $ai::AI_PROVIDER;
    %ai::MODEL_CAPS = ($label => [qw(completion)], "$prov/vision-two" => [qw(completion vision)]);
    my @EV;
    local $ai::EVENT_SINK = sub { push @EV, [@_] };
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\nlook at it") };
    like($TestAI::REQUESTS[0]{data}, qr/"model":"vision-two"/, 'the picture is answered by the vision model');
    like($TestAI::REQUESTS[0]{data}, qr{"type":"image_url"}, '  and the picture goes with the message');
    is(ai::current_label(), $label, 'the chat stays on its own model');
    my ($note) = grep {$_->[0] eq 'notice'} @EV;
    like($note->[1]{text} // '', qr/vision-two looks at the picture/, 'the page is told which model looks at it');
}

# 8. the next message goes to the chat's model: no picture is sent to it, its name is; the message keeps its picture
{
    my $label = fresh();
    my $prov = $ai::AI_PROVIDER;
    %ai::MODEL_CAPS = ($label => [qw(completion)], "$prov/vision-two" => [qw(completion vision)]);
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\nlook") };
    quiet { ai::chat_completion("and now?") };
    my $req = $TestAI::REQUESTS[-1]{data};
    unlike($req, qr{image_url}, 'the next message, to the chat model: no picture is sent');
    like($req, qr{\[picture uploads/cat\.png: not shown}, '  its name is in the request');
    my ($u) = grep {($_->{content} // '') =~ /look/} ai::load_messages();
    is(scalar(@{$u->{images} // []}), 1, 'and the message keeps its picture in the chat');
}

# 9. the setting names the model that looks at the pictures, among the vision models
{
    local *ai::account_settings = sub { {vision_model => 'vision-three'} };
    my $label = fresh();
    my $prov = $ai::AI_PROVIDER;
    %ai::MODEL_CAPS = ($label => [qw(completion)], "$prov/vision-two" => [qw(completion vision)],
        "$prov/vision-three" => [qw(completion vision)]);
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\nnamed") };
    like($TestAI::REQUESTS[0]{data}, qr/"model":"vision-three"/, 'the setting picks the vision model it names');
}

# 9b. no setting: Qwen3.5-4B is the vision model when the list has it, though another sorts first; else the first listed
{
    my $label = fresh();
    my $prov = $ai::AI_PROVIDER;
    %ai::MODEL_CAPS = ($label => [qw(completion)], "$prov/Qwen3.5-0.8B-UD-Q8_K_XL" => [qw(completion vision)],
        "$prov/Qwen3.5-4B-ROCMFP4" => [qw(completion vision)], "$prov/Qwen3.8-27B-Q4_0_ROCMFP4_FAST" => [qw(completion vision)]);
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\ndefault") };
    like($TestAI::REQUESTS[0]{data}, qr/"model":"Qwen3\.5-4B-ROCMFP4"/, 'no setting: Qwen3.5-4B looks at the picture');

    my $label2 = fresh();
    %ai::MODEL_CAPS = ($label2 => [qw(completion)], "$prov/b-vision" => [qw(completion vision)],
        "$prov/a-vision" => [qw(completion vision)]);
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\nno4b") };
    like($TestAI::REQUESTS[0]{data}, qr/"model":"a-vision"/, 'no Qwen3.5-4B listed: the first vision model in sorted order looks at it');
}

# 10. no model of the list sees pictures: the page is told, and no picture is sent
{
    my $label = fresh();
    %ai::MODEL_CAPS = ($label => [qw(completion)]);
    my @EV;
    local $ai::EVENT_SINK = sub { push @EV, [@_] };
    quiet { ai::chat_completion("Uploaded: uploads/cat.png\n\nnone") };
    my ($note) = grep {$_->[0] eq 'notice'} @EV;
    like($note->[1]{text} // '', qr/can not look at pictures, and the server lists no vision model: the picture is shown to you/,
        'the page is told that no model looks at the picture, and that it is shown to the user');
    unlike($TestAI::REQUESTS[0]{data}, qr{image_url}, '  and no picture is sent');
    my @files = grep {$_->[0] eq 'file'} @EV;
    is(scalar(@files), 1, 'the picture is shown in the chat (a file event), though no model looks at it');
    is($files[0][1]{path} // '', 'uploads/cat.png', '  under its name');
}

done_testing();
