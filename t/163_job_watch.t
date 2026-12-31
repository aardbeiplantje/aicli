#!/usr/bin/perl
# a job the model only asks about: a turn whose calls are all status checks of running jobs (the job tool, for one job, not a
# cancel) ends there, the model is not asked again (each request is the local model's time, taken from the picture being made).
# The result comes into the chat by itself when the job is done (jobs::watching). A status of a job that is done, a cancel, or a
# turn with another call in it goes on with the model as before.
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

# the image service does not answer by itself: each request waits in @WAITING until the test answers it
my @WAITING;
{
    no warnings 'redefine';
    *loop::http = sub {
        my (%r) = @_;
        push @WAITING, \%r;
        return;
    };
}
sub answer_picture {
    my $r = shift @WAITING or die "no picture waits\n";
    $r->{on_done}->({code => 200, error => undef, headers => {},
        body => $J->encode({data => [{b64_json => MIME::Base64::encode_base64($PNG, '')}]})});
    return;
}

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
# an answer that makes the calls: [name, arguments] each, one tool call per entry, the indexes in order
sub calls_reply {
    my (@calls) = @_;
    my $n = 0;
    my @events = map {
        my ($name, $args) = @$_;
        +{choices => [{delta => {tool_calls => [{index => $n, id => 'call_'.(++$n), type => 'function',
            function => {name => $name, arguments => $J->encode($args)}}]}}]};
    } @calls;
    push @events, {choices => [{delta => {}, finish_reason => 'tool_calls'}]};
    return [sse(@events)];
}
sub text_reply {
    my ($text) = @_;
    return [sse({choices => [{delta => {content => $text}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})];
}
# a step of the mock LLM that does something first (the picture comes), then streams the reply
sub after {
    my ($do, $reply) = @_;
    return sub {
        my ($cb) = @_;
        $do->();
        $cb->(undef, $_) for @$reply;
        return "";
    };
}

sub fresh {
    my (@script) = @_;
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_IMAGE => 1, AI_IMAGE_URL => 'http://img.test:8000/rocm/', AI_RETRIES => 0);
    TestAI::mock_http(@script);
    @WAITING = ();
    %jobs::JOB = (); @jobs::DELIVER = (); $jobs::SEQ = 0; # each block has its own jobs: J1 is its picture
    $ai::WORKSPACE = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    chdir($ai::WORKSPACE);
}

# the calls and what they answer are not what the test is about: the chat's output is kept out of the test's output
sub quiet(&) {
    my ($code) = @_;
    my $ret;
    TestAI::capture { $ret = $code->() };
    return $ret;
}

my $picture = [['generate_image', {prompt => 'a red cube', output => 'cube1.png', model => 'z-image-turbo'}]];
my $ask     = ['job', {id => 'J1', action => ''}];
my $cancel  = ['job', {id => 'J1', action => 'cancel'}];

# 1. the model asks the state of a running job: one more answer, in text and without calls, and the turn ends there
{
    fresh(calls_reply(@$picture), calls_reply($ask), text_reply('the picture is being made'), text_reply('it is done: the cube is there'));
    quiet { ai::chat_completion('draw a cube') };
    is(scalar(@TestAI::REQUESTS), 3, 'a state check of a running job: one answer more, then the turn ends');
    like($TestAI::REQUESTS[2]{data}, qr/"tool_choice":"none"/, 'that answer is asked without calls (tool_choice none)');
    unlike($TestAI::REQUESTS[1]{data}, qr/"tool_choice"/, 'the state check itself is asked with the tools as before');
    my @msgs = ai::load_messages();
    is(($msgs[-1]{role} // ''), 'assistant', 'the chat ends with the model\'s answer');
    is($msgs[-1]{content}, 'the picture is being made', 'and it says the picture is being made');
    ok(!$msgs[-1]{tool_calls}, 'the answer has no calls');
    ok(!ai::failed_turn(), 'no request failed');

    # the picture comes: the next message of the user brings its result in, and the model answers that
    quiet { answer_picture() };
    quiet { ai::chat_completion('and now?') };
    is(scalar(@TestAI::REQUESTS), 4, 'the next message of the user asks the model again');
    like($TestAI::REQUESTS[3]{data}, qr/\[job J1 \(generate_image\): done\]/, 'and the result of the job is in that request');
    unlike($TestAI::REQUESTS[3]{data}, qr/"tool_choice"/, 'with the tools, as a normal request');
}

# 1b. the model calls a tool in that answer anyway: the call is not run, and not kept in the chat
{
    fresh(calls_reply(@$picture), calls_reply($ask), calls_reply($ask), text_reply('not asked'));
    quiet { ai::chat_completion('draw a cube') };
    is(scalar(@TestAI::REQUESTS), 3, 'a call in the one answer after a check: the turn still ends there');
    my @with_calls = grep { $_->{tool_calls} } ai::load_messages();
    is(scalar(@with_calls), 2, 'only the picture\'s and the check\'s calls are in the chat (none from the answer)');
}

# 2. the model asks about a job that is done: its state is the answer, and the model is asked again for it
{
    fresh(calls_reply(@$picture),
          after(sub { answer_picture() }, calls_reply($ask)),
          text_reply('the picture is there'));
    quiet { ai::chat_completion('draw a cube') };
    is(scalar(@TestAI::REQUESTS), 3, 'a state check of a job that is done: the model answers it');
    my @msgs = ai::load_messages();
    is($msgs[-1]{content}, 'the picture is there', 'the chat ends with the model\'s answer');
}

# 3. a cancel is not a check: the model is asked again for it, as before
{
    fresh(calls_reply(@$picture), calls_reply($cancel), text_reply('cancelled, as asked'));
    quiet { ai::chat_completion('draw a cube') };
    is(scalar(@TestAI::REQUESTS), 3, 'a cancel: the model is asked again');
    my @msgs = ai::load_messages();
    is($msgs[-1]{content}, 'cancelled, as asked', 'and it answers');
}

# 4. a turn with another call in it (a second picture, here) goes on with the model
{
    fresh(calls_reply(@$picture),
          calls_reply($ask, ['generate_image', {prompt => 'a blue cube', output => 'cube2.png', model => 'z-image-turbo'}]),
          text_reply('two pictures are being made'));
    quiet { ai::chat_completion('draw two cubes') };
    is(scalar(@TestAI::REQUESTS), 3, 'a status check with another call in the same answer: the model is asked again');
}

# 6. the same in the text (AI_TOOL_CALLS=text, as Anthropic and a model that writes its calls do): the calls in the answer
#    are checked the same way, and the one answer after the check does not run its own calls
sub text_call {
    my ($k, %v) = @_;
    my $t = $tools::TOOLS->{$k} or die "no tool $k\n";
    my ($header) = $t->{syntax} =~ m{\A(///\S+)};
    my ($tag) = $header =~ m{\A///([^+]+)};
    my @sent = split /\+/, substr($header, 3);
    shift @sent; # the tag
    my %seen;
    my @names = grep {!$seen{$_}++} ($t->{syntax} =~ m/\{\{(\w+)\}\}/g);
    my $out = "$header\n";
    for my $i (0 .. $#names) {
        my $val = $v{$names[$i]} // '';
        $out .= $val . "\n" . $sent[$i] . "[" . length($val) . "]\n";
    }
    return "$out$tag";
}
sub fresh_text {
    my (@script) = @_;
    TestAI::setup(AI_TOOL_CALLS => 'text', AI_IMAGE => 1, AI_IMAGE_URL => 'http://img.test:8000/rocm/', AI_RETRIES => 0);
    TestAI::mock_http(@script);
    @WAITING = ();
    %jobs::JOB = (); @jobs::DELIVER = (); $jobs::SEQ = 0;
    $ai::WORKSPACE = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    chdir($ai::WORKSPACE);
}
{
    fresh_text(text_reply(text_call('generate_image', prompt => 'a red cube', output => 'cube1.png', model => 'z-image-turbo')),
               text_reply(text_call('job', id => 'J1', action => '')),
               text_reply('the picture is being made'),
               text_reply('not asked'));
    quiet { ai::chat_completion('draw a cube') };
    is(scalar(@TestAI::REQUESTS), 3, 'text calls: a state check of a running job gets one answer, then the turn ends');
    my @msgs = ai::load_messages();
    is($msgs[-1]{content}, 'the picture is being made', 'and that answer is the last thing in the chat');
}
# 6b. in the text the model writes the check again in its one answer: that call is not run, and the turn ends (before, the
#     model was asked for each one: a request each time, and the check ran each time)
{
    fresh_text(text_reply(text_call('generate_image', prompt => 'a red cube', output => 'cube1.png', model => 'z-image-turbo')),
               text_reply(text_call('job', id => 'J1', action => '')),
               text_reply(text_call('job', id => 'J1', action => '')),
               text_reply('not asked'));
    quiet { ai::chat_completion('draw a cube') };
    is(scalar(@TestAI::REQUESTS), 3, 'text calls: a check in the one answer is not run, and the turn ends there');
    my @msgs = ai::load_messages();
    is(scalar(grep {($_->{content} // '') =~ /JOB_6b1d RESULT/} @msgs), 1, 'the check ran once');
}

# 5. nothing to check: no calls, no turn ends for them
{
    ok(!jobs::watching([]), 'no calls: nothing is watched');
    my ($ocr, $on) = ({k => 'ocr'}, {role => 'tool', content => 'job J7 started (ocr): its result comes into the chat'});
    ok(jobs::reading([$ocr], [$on]), 'an OCR read was started: the turn ends');
    ok(jobs::reading([$ocr, $ocr], [$on, $on]), 'two of them, the same');
    ok(!jobs::reading([$ocr, $ocr], [$on, {role => 'tool', content => '[ERROR] no such file'}]), 'one failed: the model goes on');
    ok(!jobs::reading([$ocr, {k => 'look'}], [$on, $on]), 'another tool beside it: the model goes on');
    ok(!jobs::reading([], []), 'no calls: nothing is read');
    my $text = tools::ocr_result('scan.png', 'ocr-a', "line one\nline two", 'scan.txt', undef);
    my $only = sub {
        local %jobs::JOB = (J1 => {id => 'J1', tool => 'ocr', state => 'done', text => $text, input => {input => 'scan.png'}, %{$_[0]}});
        local @jobs::DELIVER = ('J1');
        return jobs::only_texts();
    };
    ok($only->({}), 'an OCR text and no question: it is the answer');
    ok($only->({input => {question => $_}}), "the question '$_' counts as none") for 'none', '/', ' ';
    ok(!$only->({input => {question => 'translate it'}}), 'a question: the model answers it');
    ok(!$only->({state => 'failed', text => 'no such model'}), 'a failed read: the model is told');
    ok(!$only->({tool => 'generate_image'}), 'another tool: the model is told');
    {
        local @jobs::DELIVER;
        ok(!jobs::only_texts(), 'no result: nothing');
    }
}

done_testing();
