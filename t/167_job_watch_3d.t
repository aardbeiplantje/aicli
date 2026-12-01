#!/usr/bin/perl
# generate_3d_status of a 3D model's job of this chat is a check of the job, as the job tool's are (t/163): while the job runs, a turn
# whose calls are only such checks gets one answer in text and ends; the job's result comes into the chat by itself. A state of a job
# that is done goes on with the model. A 3D job that no chat job waits for (a watch that generate_3d_status started) goes on too: its
# result would not come into the chat, so the model is asked again as before.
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
my $GLB = "glTF\x02\0\0\0" . ("\x07" x 200);

# the 3D service: each job gets its own id (the watches of the earlier jobs are dropped by fresh). Its state is %SVC{state}.
my ($SEQ3D, %SVC) = (0);
{
    no warnings 'redefine';
    *loop::http = sub {
        my (%r) = @_;
        die "not a 3D request: $r{url}\n" unless ($r{url} // '') =~ m{/v1/3d/};
        my $m = lc($r{method} // 'get');
        my $reply;
        if ($m eq 'post') {
            my $id = sprintf('3d_%032x', ++$SEQ3D);
            $reply = {code => 200, error => undef, body => $J->encode({id => $id, status => 'in_progress'})};
        } elsif ($r{url} =~ m{/content\z}) {
            $reply = {code => 200, error => undef, body => $GLB};
        } elsif ($m eq 'delete') {
            $reply = {code => 200, error => undef, body => ''};
        } else {
            $reply = {code => 200, error => undef, body => $J->encode($SVC{state})};
        }
        $r{on_done}->({headers => {}, %$reply}) if $r{on_done};
        return;
    };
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
# a call in the text, as AI_TOOL_CALLS=text makes it (the tool's own syntax, its arguments with their lengths)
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

sub fresh {
    my ($mode, @script) = @_;
    TestAI::setup(AI_TOOL_CALLS => $mode, AI_3D => 1, AI_3D_URL => 'http://3d.test:8000/rocm/', AI_3D_POLL => 0, AI_RETRIES => 0);
    TestAI::mock_http(@script);
    %jobs::JOB = (); @jobs::DELIVER = (); $jobs::SEQ = 0; # each block has its own jobs: J1 is its model
    @loop::timers = (); # the watches of the blocks before are dropped (their timers would ask their own jobs)
    %SVC = (state => {status => 'in_progress', progress => {stage => 'shape', step => 3, steps => 12}});
    $ai::WORKSPACE = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    chdir($ai::WORKSPACE);
    open(my $h, '>:raw', "$ai::WORKSPACE/vase.png") or die $!;
    print {$h} $PNG;
    close $h;
}

# the calls and what they answer are not what the test is about: the chat's output is kept out of the test's output
sub quiet(&) {
    my ($code) = @_;
    my $ret;
    TestAI::capture { $ret = $code->() };
    return $ret;
}

my $make = ['generate_3d', {input => 'vase.png', output => 'vase.glb'}];
# the id the next job gets from the service (the counter is not reset: each job's id is its own)
sub next_id { sprintf('3d_%032x', $SEQ3D + 1) }

# 1. a state check of a 3D job that runs (its watch is the chat job's): one answer in text, then the turn ends
{
    my $id = next_id();
    # the model would ask again (a second check in the answer: not run, and the turn ends there; without the rule it is run)
    fresh('native', calls_reply($make), calls_reply(['generate_3d_status', {id => $id}]),
          calls_reply(['generate_3d_status', {id => $id}]), text_reply('not asked'));
    quiet { ai::chat_completion('make a 3D model of the vase') };
    is(scalar(@TestAI::REQUESTS), 3, 'a state check of a running 3D job: one answer more, then the turn ends');
    like($TestAI::REQUESTS[2]{data}, qr/"tool_choice":"none"/, 'that answer is asked without calls (tool_choice none)');
    my @msgs = ai::load_messages();
    like($msgs[-1]{content}, qr/is running/, 'and the chat ends with that check\'s result: the calls of the answer are not kept');
    is(scalar(grep {$_->{tool_calls}} @msgs), 2, 'the chat has the two calls, and none from the answer');
}

# 2. the job is done (its watch wrote the model, and its result came into the chat as a job's): a state check goes on with the model
{
    my $id = next_id();
    fresh('native', calls_reply($make), text_reply('the model is being made'),
          calls_reply(['generate_3d_status', {id => $id}]), text_reply('it is there'));
    quiet { ai::chat_completion('make a 3D model of the vase') };
    is(scalar(@TestAI::REQUESTS), 2, 'the first turn: the model is being made, and the turn ends');
    $SVC{state} = {status => 'completed', seconds => 10, options => {resolution => 512}};
    my $steps = 0;
    quiet { loop::run(sub { $steps++ > 100 or $jobs::JOB{J1}{state} ne 'running' }) };
    is($jobs::JOB{J1}{state}, 'done', 'the job is done: its watch asked the service and wrote the model');
    quiet { ai::chat_completion('and now?') };
    is(scalar(@TestAI::REQUESTS), 4, 'a state check of a job that is done: the model is asked again for it');
    my @msgs = ai::load_messages();
    is($msgs[-1]{content}, 'it is there', 'and it answers');
}

# 3. a 3D job no chat job waits for (a watch that generate_3d_status started): its state is asked as before, the model goes on
{
    fresh('native', calls_reply(['generate_3d_status', {id => sprintf('3d_%032x', 999)}]),
          text_reply('the model is being made'), text_reply('not asked'));
    quiet { ai::chat_completion('how is the model?') };
    is(scalar(@TestAI::REQUESTS), 2, 'a state check no chat job waits for: the model is asked again (its result would not come in)');
}

# 4. the same in the text (AI_TOOL_CALLS=text, as Anthropic and a model that writes its calls do)
{
    my $id = next_id();
    fresh('text', text_reply(text_call('generate_3d', input => 'vase.png', output => 'vase.glb')),
                  text_reply(text_call('generate_3d_status', id => $id)),
                  text_reply(text_call('generate_3d_status', id => $id)), text_reply('not asked'));
    quiet { ai::chat_completion('make a 3D model of the vase') };
    is(scalar(@TestAI::REQUESTS), 3, 'text calls: a state check of a running 3D job gets one answer, then the turn ends');
    my @msgs = ai::load_messages();
    is(scalar(grep {($_->{content} // '') =~ /not asked/} @msgs), 0, 'and the answer is not asked for: its check is not run');
}

# 5. no calls: nothing is watched; a state check that names no 3D job of the chat is not one
{
    ok(!jobs::watching([]), 'no calls: nothing is watched');
    ok(!jobs::watching([{k => 'generate_3d_status', args => ['3d_00000000000000000000000000000000']}]),
        'a state check of a 3D job that no chat job has: not watched');
    ok(!jobs::watching([{k => 'generate_3d_status', args => []}]), 'a state check with no id: not watched');
}

done_testing();
