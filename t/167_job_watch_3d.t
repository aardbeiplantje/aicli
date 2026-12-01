#!/usr/bin/perl
# A 3D model's job of the chat, as the job tool shows it: its progress (the stage and step the service gives) while it runs. A check
# of it in a turn ends the turn with one answer in text, as the other jobs' checks do (t/163). A stop of the chat's turn does not stop
# the job (its watch is kept, the job's result comes into the chat as it does). The end of the chat cancels the job in the service
# (DELETE): nothing would collect its model. The 3D service here answers at once; the watch's timers run in the loop.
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

# the 3D service: each job gets its own id; its state is %SVC{state}; the requests are kept in @SVC_REQ
my ($SEQ3D, %SVC, @SVC_REQ) = (0);
{
    no warnings 'redefine';
    *loop::http = sub {
        my (%r) = @_;
        die "not a 3D request: $r{url}\n" unless ($r{url} // '') =~ m{/v1/3d/};
        push @SVC_REQ, \%r;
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
    @SVC_REQ = ();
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
# the loop runs for a few steps: the watch asks the service on each (AI_3D_POLL is 0)
sub steps { my ($n) = @_; my $k = 0; loop::run(sub { $k++ >= $n }) }
# the loop runs until the job is not running any more (a guard of 100 steps)
sub until_over { my ($id) = @_; my $k = 0; loop::run(sub { $k++ > 100 or $jobs::JOB{$id}{state} ne 'running' }) }
sub slurp { my ($f) = @_; open(my $h, '<:raw', $f) or return undef; local $/; my $d = <$h>; close $h; return $d }

my $make  = ['generate_3d', {input => 'vase.png', output => 'vase.glb'}];
my $check = ['job', {id => 'J1', action => ''}];

# 1. a check of a running 3D job (the job tool, as for any job): one answer in text, then the turn ends
{
    fresh('native', calls_reply($make), calls_reply($check), text_reply('the model is being made'), calls_reply($check), text_reply('not asked'));
    quiet { ai::chat_completion('make a 3D model of the vase') };
    is(scalar(@TestAI::REQUESTS), 3, 'a check of a running 3D job: one answer more, then the turn ends');
    like($TestAI::REQUESTS[2]{data}, qr/"tool_choice":"none"/, 'that answer is asked without calls (tool_choice none)');
    my @msgs = ai::load_messages();
    ok(!(grep { ($_->{content} // '') =~ /not asked/ } @msgs), 'the calls of that answer are not run');
}

# 2. the job tool gives the stage and step the service reports while the job runs
{
    fresh('native', calls_reply($make), text_reply('the model is being made'));
    quiet { ai::chat_completion('make a 3D model of the vase') };
    $SVC{state} = {status => 'in_progress', progress => {stage => 'sparse structure', step => 4, steps => 12}};
    steps(2);
    like(jobs::status('J1'), qr/\Ajob J1 \(generate_3d\): running, \d+ s, sparse structure 4 of 12\n/,
        'the job tool: the job runs, with the stage and step of the service');
    is($jobs::JOB{J1}{state}, 'running', 'and it is still running');
}

# 3. a stop of the chat's turn does not stop the job: its watch goes on, and its model is written when the service has it
{
    fresh('native', calls_reply($make), text_reply('the model is being made'));
    quiet { ai::chat_completion('make a 3D model of the vase') };
    my $watches = tools::watching_3d(); # (the watches of the blocks before may be left: their counts are not this block's)
    $::ABORT = 1;
    steps(5);
    $::ABORT = 0;
    is($jobs::JOB{J1}{state}, 'running', 'a stop of the turn: the job is still running, not failed');
    ok(!(grep { ($_->{method} // '') eq 'delete' } @SVC_REQ), 'and nothing is cancelled in the service');
    is(tools::watching_3d(), $watches, 'its watch is kept');
    $SVC{state} = {status => 'completed', seconds => 10, options => {resolution => 512}};
    until_over('J1');
    is($jobs::JOB{J1}{state}, 'done', 'when the service has the model, the job is done');
    is(slurp("$ai::WORKSPACE/vase.glb"), $GLB, 'and its model is written');
}

# 4. the end of the chat cancels the job in the service (DELETE): no model is written, and the watch ends
{
    fresh('native', calls_reply($make), text_reply('the model is being made'));
    quiet { ai::chat_completion('make a 3D model of the vase') };
    my $id = sprintf('3d_%032x', $SEQ3D); # the id the service gave this job (the counter goes on from the blocks before)
    my $watches = tools::watching_3d();
    steps(2);
    jobs::end_local();
    my ($del) = grep { ($_->{method} // '') eq 'delete' } @SVC_REQ;
    ok($del && $del->{url} =~ m{/\Q$id\E\z}, 'the end of the chat: the job is cancelled in the service');
    is($jobs::JOB{J1}{state}, 'cancelled', 'the job is cancelled');
    steps(2);
    is(tools::watching_3d(), $watches - 1, 'its watch ends');
    ok(!-e "$ai::WORKSPACE/vase.glb", 'and no model is written');
}

# 5. the job is done: a check of it goes on with the model, as the other jobs' checks do when they are done
{
    fresh('native', calls_reply($make), text_reply('the model is being made'), calls_reply($check), text_reply('it is there'));
    quiet { ai::chat_completion('make a 3D model of the vase') };
    $SVC{state} = {status => 'completed', seconds => 10, options => {resolution => 512}};
    until_over('J1');
    is($jobs::JOB{J1}{state}, 'done', 'the job is done');
    quiet { ai::chat_completion('and now?') };
    is(scalar(@TestAI::REQUESTS), 4, 'a check of a job that is done: the model is asked again for it');
    my @msgs = ai::load_messages();
    is($msgs[-1]{content}, 'it is there', 'and it answers');
}

# 6. the same in the text (AI_TOOL_CALLS=text): a check of the running job gets one answer, then the turn ends
{
    fresh('text', text_reply(text_call('generate_3d', input => 'vase.png', output => 'vase.glb')),
                  text_reply(text_call('job', id => 'J1', action => '')),
                  text_reply(text_call('job', id => 'J1', action => '')), text_reply('not asked'));
    quiet { ai::chat_completion('make a 3D model of the vase') };
    is(scalar(@TestAI::REQUESTS), 3, 'text calls: a check of a running 3D job gets one answer, then the turn ends');
    my @msgs = ai::load_messages();
    ok(!(grep { ($_->{content} // '') =~ /not asked/ } @msgs), 'and the answer does not run its check');
}

done_testing();
