#!/usr/bin/perl
# a picture the image tool looked at is no question of the user: the message that carries it is not
# an input of the user, so a revert takes the whole exchange out (the question, the calls, the answer)
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = ($ENV{DEBUG}//"0") == "1"?1:0;

use ai;
use TestAI;
use File::Temp ();

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
sub calls_reply {
    my (@calls) = @_;
    my @events;
    my $i = 0;
    for my $c (@calls){
        my ($name, $id, $args) = @$c;
        push @events, +{choices => [+{delta => +{tool_calls => [+{index => $i++, id => $id, function => +{name => $name, arguments => $args}}]}}]};
    }
    push @events, +{choices => [+{delta => +{}, finish_reason => 'tool_calls'}]};
    return [sse(@events)];
}
sub text_reply {
    my ($text) = @_;
    return [sse({choices => [{delta => {content => $text}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})];
}

my $PNG = "\x89PNG\r\n\x1a\n".("\0" x 20);

# the exchange of a picture the model looked at: question, image call, the picture's message, the answer
{
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_VISION => 1);
    my $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    local $ai::WORKSPACE = $ws;
    chdir($ws);
    open(my $fh, '>:raw', "$ws/shot.png") or die "shot.png: $!";
    print {$fh} $PNG;
    close($fh);
    TestAI::mock_http(
        calls_reply(['image', 'call_img', '{"path":"shot.png"}']),
        text_reply("a tiny picture"),
    );
    TestAI::capture {ai::chat_completion("what is in shot.png")};

    my @msgs = ai::load_messages();
    is(join(',', map {$_->{role}} @msgs), "system,user,assistant,tool,user,assistant", "turn: the picture's message comes after the result");
    is($msgs[4]{content}, "Image: shot.png", "turn: the picture's message names the file");
    ok(ai::is_user_input($msgs[1]), "the question is the user's input");
    ok(!ai::is_user_input($msgs[4]), "the picture's message is no input of the user");

    my @gone = ai::rewind_chat(1);
    is(scalar(@gone), 5, "revert: the exchange goes out whole (question, call, result, picture, answer)");
    is(join(',', map {$_->{role}} ai::load_messages()), "system", "revert: only the system prompt is left");
}

# a message the user sent with a picture (the page's upload) is still the user's input
{
    ok(ai::is_user_input({role => 'user', content => "what is this\nUploaded: uploads/shot.png", images => [{mime => 'image/png', data => ''}]}),
        "an upload with the user's words is the user's input");
    ok(!ai::is_user_input({role => 'user', content => "Image: a.png\nImage: b.png", images => [{mime => 'image/png', data => ''}]}),
        "two picture lines of the tool are no input either");
    ok(ai::is_user_input({role => 'user', content => "Image: what is this?"}),
        "the user's own words that start with Image: are input (no picture with them)");
}

done_testing();
