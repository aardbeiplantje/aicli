#!/usr/bin/perl
# generate_image: the picture of the image service is written to the workspace whole (the old file
# goes to the undo journal first, a failed write leaves nothing behind), its name and seed as the
# tool works them out, the arguments checked, and the file offered to the page after the call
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
# a slow tool is a job (package jobs): its call answers the job's id, and the job's text comes when it has ended
sub exec_tool { return TestAI::finish_job(ai::execute_tool(@_)) }

my $J = JSON::XS->new->canonical(1)->utf8;
my $PNG = MIME::Base64::decode_base64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==");

sub slurp { my ($f) = @_; open(my $h, '<:raw', $f) or return undef; local $/; my $d = <$h>; close $h; return $d }
sub spew  { my ($f, $d) = @_; open(my $h, '>:raw', $f) or die "$f: $!"; print {$h} $d; close $h; return }

# the image service: loop::http answers at once with what $REPLY gives for the request; @REQ has them
my (@REQ, $REPLY);
sub reply_with_png {
    my ($png) = @_;
    return {code => 200, error => undef, headers => {},
        body => $J->encode({data => [{b64_json => MIME::Base64::encode_base64($png, '')}]})};
}
{
    no warnings 'redefine';
    *loop::http = sub {
        my (%r) = @_;
        push @REQ, \%r;
        my $res = $REPLY->(\%r);
        # as loop::http does (utils.pm, _http_done): an answer that is not a 200 has an error too, a 202 included
        $res->{error} //= ($res->{code} // 0) == 200 ? undef : "HTTP status $res->{code}";
        $r{on_done}->($res);
        return;
    };
}
$REPLY = sub { reply_with_png($PNG) };

my $tmp = TestAI::setup(AI_TOOL_CALLS => 'native', AI_IMAGE => 1, AI_IMAGE_URL => 'http://img.test:8000/rocm/');

# a session in a new workspace: relative names are from here, as in a session
sub workspace {
    my $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    $ai::WORKSPACE = $ws;
    chdir($ws);
    return $ws;
}
my $ws = workspace();

ok(tools::available('generate_image'), "available: the image service is set");
{
    local $::ORIG_ENV{AI_IMAGE_URL} = '';
    ok(!tools::available('generate_image'), "not available without AI_IMAGE_URL");
}

# ---------------------------------------------------------------------------
# a picture: the request, the file, the result

{
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'cube.png', '512x512', '4', '7', 'z-image-turbo']);
    ok(!$err, "a picture is made") or diag($err);
    like($res, qr/wrote cube\.png: 512x512, seed 7, \d+ bytes/, "the result names the file, the size and the seed");
    is(slurp("$ws/cube.png"), $PNG, "the file is the PNG the service sent");
    is($REQ[-1]{url}, 'http://img.test:8000/rocm/v1/images/generations', "the URL: the base (its slash taken off) and the images path");
    is($REQ[-1]{method}, 'post', "a POST");
    is_deeply($J->decode($REQ[-1]{data}),
        {model => 'z-image-turbo', prompt => 'a red cube', response_format => 'b64_json', size => '512x512', steps => 4, seed => 7},
        "the request: the prompt, the size, the steps and the seed");
    ok(!glob("$ws/.aicli-*"), "no temp file is left");
}

# the change is in the undo journal: a new file, marked as binary
{
    my $last = $tools::CHANGES[-1];
    is($last->{tool}, 'generate_image', "the change is listed under the tool");
    is($last->{path}, 'cube.png', "and names the file");
    ok($last->{binary}, "as a binary file");
    ok(!defined $last->{old}, "a new file has no old content");
    my $journal = slurp("$ai::AI_SESSION_DIR/undo/journal") // '';
    like($journal, qr/"tool":"generate_image"/, "the journal of the session has the entry");
    @tools::CHANGES = ();
}

# another model: named in the request and in the result
{
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'q.png', '2048x2048', '60', '7', 'qwen-image-2.1']);
    ok(!$err, "a picture of another model") or diag($err);
    like($res, qr/\Awrote q\.png: 2048x2048, seed 7, \d+ bytes \(qwen-image-2\.1\)/, "the result names the model");
    is_deeply($J->decode($REQ[-1]{data}),
        {model => 'qwen-image-2.1', prompt => 'a red cube', response_format => 'b64_json', size => '2048x2048', steps => 60, seed => 7},
        "the request names the model; its size and steps go to the service as they are");
}

# qwen-image-1: a job of the service (POST /v1/images/jobs, the PNG asked for when it is done), its state asked until it is completed, then
# its content. With no steps the job has none, so the service's default (20) is taken; with steps they go as given
{
    my $saved = $REPLY;
    my @states;
    $REPLY = sub {
        my ($r) = @_;
        return {code => 202, error => undef, headers => {}, body => $J->encode({id => 'img_1_7', status => 'queued'})}
            if $r->{method} eq 'post';
        return {code => 200, error => undef, headers => {}, body => $PNG} if $r->{url} =~ m{/content\z};
        my $s = @states > 1 ? shift @states : $states[0];
        return {code => 200, error => undef, headers => {}, body => $J->encode({id => 'img_1_7', %$s})};
    };
    {
        local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
        @states = ({status => 'queued'}, {status => 'in_progress', progress => {step => 3, steps => 20}}, {status => 'completed'});
        @REQ = ();
        my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'q1.png', '1024x1024', '', '7', 'qwen-image-1']);
        ok(!$err, "a picture of qwen-image-1 (a job)") or diag($err);
        like($res, qr/\Awrote q1\.png: 1024x1024, seed 7, \d+ bytes \(qwen-image-1\)/, "the result names the model");
        is(slurp("$ws/q1.png"), $PNG, "the file is the job's PNG");
        my ($post) = grep { $_->{method} eq 'post' } @REQ;
        is($post->{url}, 'http://img.test:8000/rocm/v1/images/jobs', "the job is started on the jobs path");
        is_deeply($J->decode($post->{data}),
            {model => 'qwen-image-1', prompt => 'a red cube', response_format => 'png', size => '1024x1024', seed => 7},
            "the job names the model and asks for the PNG; with no steps it has none, so the service's default is used");
        my @polls = grep { $_->{method} eq 'get' and $_->{url} !~ m{/content\z} } @REQ;
        is(scalar @polls, 3, "its state is asked until it is completed");
        is($REQ[-1]{url}, 'http://img.test:8000/rocm/v1/images/jobs/img_1_7/content', "then its content is fetched");
    }
    {
        local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
        @states = ({status => 'completed'});
        @REQ = ();
        my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'q1b.png', '1024x1024', '20', '7', 'qwen-image-1']);
        ok(!$err, "a picture of qwen-image-1 with its steps") or diag($err);
        my ($post) = grep { $_->{method} eq 'post' } @REQ;
        is_deeply($J->decode($post->{data}),
            {model => 'qwen-image-1', prompt => 'a red cube', response_format => 'png', size => '1024x1024', steps => 20, seed => 7},
            "the steps go to the service as given");
    }
    {  # refused as busy: the reason says so, and no file is written
        $REPLY = sub { {code => 429, error => 'HTTP 429', headers => {}, body => $J->encode({error => {message => '4 image jobs are open'}})} };
        my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'q2.png', '1024x1024', '', '7', 'qwen-image-1']);
        like($err // '', qr/busy with other images: try again.*4 image jobs are open/, "a job refused as busy says so");
        ok(!-e "$ws/q2.png", "no file for a job that was refused");
    }
    {  # a job that fails: its reason is the error, and no file is written
        $REPLY = sub {
            my ($r) = @_;
            return {code => 202, error => undef, headers => {}, body => $J->encode({id => 'img_1_8', status => 'queued'})}
                if $r->{method} eq 'post';
            return {code => 200, error => undef, headers => {}, body => $J->encode({id => 'img_1_8', status => 'failed', error => 'the image failed'})};
        };
        local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
        my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'q3.png', '1024x1024', '', '7', 'qwen-image-1']);
        like($err // '', qr/failed: the image failed/, "a failed job is an error with its reason");
        ok(!-e "$ws/q3.png", "no file for a failed job");
    }
    $REPLY = $saved;
}

# the service goes away while the job runs (it restarts): no connection, then 502 of the web server in front, on the state and on the
# content: the job is asked for again until its picture is there. A job the service no longer has (404) ends at once; a service that
# stays away ends with the job's limit
{
    my $saved = $REPLY;
    my (@away, $content_away, $gets, $state);
    $REPLY = sub {
        my ($r) = @_;
        my $answer = sub { {code => $_[0], error => ($_[0] == 200 ? undef : $_[0] ? "HTTP $_[0]" : 'Connection refused'), headers => {}, body => $_[1] // ''} };
        return {code => 202, error => undef, headers => {}, body => $J->encode({id => 'img_1_9', status => 'queued'})} if $r->{method} eq 'post';
        return $answer->(200, '{}') if $r->{method} eq 'delete';
        if ($r->{url} =~ m{/content\z}) { return $content_away-- > 0 ? $answer->(502, '<html>') : $answer->(200, $PNG) }
        $gets++;
        return $answer->(shift @away, '<html>') if @away;
        return $state ? $answer->(200, $J->encode($state)) : $answer->(404, $J->encode({error => {message => "no image job 'img_1_9'"}}));
    };
    local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
    ($state, $content_away, $gets, @away) = ({id => 'img_1_9', status => 'completed'}, 1, 0, 0, 0, 502, 502, 503, 504, 502, 0);
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'back.png', '1024x1024', '', '7', 'flux2-dev']);
    ok(!$err, "a service that is away for a while: the job is asked for again") or diag($err);
    is($gets, 10, "  eight states without an answer, one before each try of the content");
    is(slurp("$ws/back.png"), $PNG, "  and its picture is written");
    ($state, $gets, @away) = (undef, 0, 502);
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'lost.png', '1024x1024', '', '7', 'flux2-dev']);
    like($err // '', qr/no image job/, "a job the service no longer has ends at once");
    is($gets, 2, "  it is not asked for again");
    ok(!-e "$ws/lost.png", "  no file for it");
    local $::ORIG_ENV{AI_IMAGE_TIMEOUT} = 0.2;
    @away = (502) x 10000;
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'gone.png', '1024x1024', '', '7', 'flux2-dev']);
    like($err // '', qr/not done after 0\.2 seconds \(AI_IMAGE_TIMEOUT\): the service does not answer/, "a service that stays away: the job's limit ends it");
    $REPLY = $saved;
}

# a job's start that the service does not answer in time (busy: a model's load, a text stage): the service may have the job anyway,
# so its job list is asked for one of the request's model and seed made since then; found, it is followed to its picture. Not
# listed: the start failed, and the error says so. The list not answered either: asked again
{
    my $saved = $REPLY;
    my ($listed, $list_timeouts) = (1, 0);
    $REPLY = sub {
        my ($r) = @_;
        return {code => 0, error => 'Timeout was reached', headers => {}, body => ''} if $r->{method} eq 'post';
        if ($r->{url} =~ m{/v1/images/jobs\z}) {
            return {code => 0, error => 'Timeout was reached', headers => {}, body => ''} if $list_timeouts-- > 0;
            my @data = ({id => 'img_old', model => 'flux2-dev', created => time - 3600, status => 'completed', options => {seed => 11}},
                        {id => 'img_other', model => 'flux2-dev', created => time, status => 'in_progress', options => {seed => 12}});
            push @data, {id => 'img_late', model => 'flux2-dev', created => time, status => 'in_progress', options => {seed => 11}} if $listed;
            return {code => 200, error => undef, headers => {}, body => $J->encode({object => 'list', data => \@data})};
        }
        return {code => 200, error => undef, headers => {}, body => $PNG} if $r->{url} =~ m{/content\z};
        return {code => 200, error => undef, headers => {}, body => $J->encode({id => 'img_late', status => 'completed'})};
    };
    local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
    for my $t ([0, 'the list answered'], [2, 'the list not answered twice, then answered']) {
        ($listed, $list_timeouts) = (1, $t->[0]);
        @REQ = ();
        my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a cat', 'late.png', '', '', '11', 'flux2-dev']);
        ok(!$err, "a start not answered in time, its job listed ($t->[1]): followed") or diag($err);
        like($res // '', qr/\Awrote late\.png/, "the picture is written ($t->[1])");
        is(slurp("$ws/late.png"), $PNG, "the file is the listed job's PNG ($t->[1])");
        is($REQ[-1]{url}, 'http://img.test:8000/rocm/v1/images/jobs/img_late/content',
           "the job followed is the one of this model and seed made since the start, not an older or another one ($t->[1])");
        unlink "$ws/late.png";
    }
    ($listed, $list_timeouts) = (0, 0);
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a cat', 'none.png', '', '', '11', 'flux2-dev']);
    like(($err // '').($res // ''), qr/did not answer the job's start in 60 s .*lists no such job: it was not started/,
         "a start not answered and not listed: the error says it was not started");
    ok(!-e "$ws/none.png", "no file then");
    $REPLY = $saved;
}

# FLUX.2 (klein 4B, klein 9B NVFP4 and BF16): a job of the image service, as qwen-image-1's: POST /v1/images/jobs with the PNG asked for,
# its state asked until it is completed, then its content. Its size and steps go to the service as they are (the service checks them);
# the progress the service reports (the stage and the percent) is the job's
{
    my $saved = $REPLY;
    my @states;
    $REPLY = sub {
        my ($r) = @_;
        return {code => 202, error => undef, headers => {}, body => $J->encode({id => 'img_2_1', status => 'queued'})}
            if $r->{method} eq 'post';
        return {code => 200, error => undef, headers => {}, body => $PNG} if $r->{url} =~ m{/content\z};
        my $s = @states > 1 ? shift @states : $states[0];
        return {code => 200, error => undef, headers => {}, body => $J->encode({id => 'img_2_1', %$s})};
    };
    {
        local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
        @states = ({status => 'in_progress', progress => {stage => 'sampling', step => 2, steps => 4, percent => 50}},
                   {status => 'in_progress', progress => {stage => 'decode', step => 4, steps => 4, percent => 95}}, {status => 'completed'});
        @REQ = ();
        my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red lego minifigure', 'klein.png', '1024x1024', '4', '7', 'flux2-klein-4b']);
        ok(!$err, "a picture of flux2-klein-4b (a job)") or diag($err);
        like($res, qr/\Awrote klein\.png: 1024x1024, seed 7, \d+ bytes \(flux2-klein-4b\)/, "the result names the model");
        is(slurp("$ws/klein.png"), $PNG, "the file is the job's PNG");
        my ($post) = grep { $_->{method} eq 'post' } @REQ;
        is($post->{url}, 'http://img.test:8000/rocm/v1/images/jobs', "the job is started on the jobs path");
        is_deeply($J->decode($post->{data}),
            {model => 'flux2-klein-4b', prompt => 'a red lego minifigure', response_format => 'png', size => '1024x1024', steps => 4, seed => 7},
            "the request names the model; its size and steps go to the service as they are");
        is($REQ[-1]{url}, 'http://img.test:8000/rocm/v1/images/jobs/img_2_1/content', "then its content is fetched");
    }
    # a state poll the service does not answer in time (busy between its steps) is asked again; the job goes on. Too many in a row fail it
    {
        my $saved_reply = $REPLY;
        my ($gets, $down) = (0, 0);
        $REPLY = sub {
            my ($r) = @_;
            return {code => 202, error => undef, headers => {}, body => $J->encode({id => 'img_2_2', status => 'queued'})}
                if $r->{method} eq 'post';
            return {code => 200, error => undef, headers => {}, body => $PNG} if $r->{url} =~ m{/content\z};
            $gets++;
            return {code => 0, error => 'Timeout was reached', headers => {}, body => ''} if $down or $gets == 1;
            return {code => 200, error => undef, headers => {}, body => $J->encode({id => 'img_2_2', status => 'completed'})};
        };
        local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
        @REQ = ();
        my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a fox', 'timeout.png', '1024x1024', '4', '7', 'flux2-klein-4b']);
        ok(!$err, "a state poll that times out is asked again, and the job completes") or diag($err);
        is($gets, 2, "one missed poll, then the answer");
        ($gets, $down) = (0, 1);
        local $::ORIG_ENV{AI_IMAGE_POLL_RETRIES} = 2;
        ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a fox', 'timeout2.png', '1024x1024', '4', '7', 'flux2-klein-4b']);
        like($err // '', qr/Timeout was reached/, "after AI_IMAGE_POLL_RETRIES misses in a row the job fails with the timeout");
        is($gets, 3, "three polls asked: the first and two retries");
        $REPLY = $saved_reply;
    }
    for my $model (qw(flux2-klein-9b-nvfp4 flux2-klein-9b)) {
        local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
        @states = ({status => 'completed'});
        @REQ = ();
        my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red lego minifigure', "$model.png", '1024x1024', '4', '7', $model]);
        ok(!$err, "a picture of $model") or diag($err);
        like($res, qr/\Awrote \Q$model\E\.png: 1024x1024, seed 7, \d+ bytes \(\Q$model\E\)/, "the result names the model");
        my ($post) = grep { $_->{method} eq 'post' } @REQ;
        is_deeply($J->decode($post->{data}),
            {model => $model, prompt => 'a red lego minifigure', response_format => 'png', size => '1024x1024', steps => 4, seed => 7},
            "the request names the model; its size and steps go to the service as they are");
    }
    {  # no model asked: flux2-klein-4b, the default, as a job; with no steps the request has none, so the server's four are used
        local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
        @states = ({status => 'completed'});
        @REQ = ();
        my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'klein-default.png', '1024x1024', '', '7']);
        ok(!$err, "a picture with no model is flux2-klein-4b") or diag($err);
        like($res // '', qr/\Awrote klein-default\.png: 1024x1024, seed 7, \d+ bytes \(flux2-klein-4b\)/, "the result names flux2-klein-4b");
        my ($post) = grep { $_->{method} eq 'post' } @REQ;
        is($post->{url}, 'http://img.test:8000/rocm/v1/images/jobs', "the default is a job on the jobs path");
        is_deeply($J->decode($post->{data}),
            {model => 'flux2-klein-4b', prompt => 'a red cube', response_format => 'png', size => '1024x1024', seed => 7},
            "the default request names flux2-klein-4b and asks for the PNG");
    }
    $REPLY = $saved;
}

# the progress as a job shows it: the step's text and its percent (qwen-image-1 has none: its steps' share is the percent)
{
    is_deeply([tools::_image_progress(undef)], ['queued', undef], "no progress yet: queued, no percent");
    is_deeply([tools::_image_progress({stage => 'sampling', step => 2, steps => 4, percent => 50})], ['step 2 of 4', 50], "a FLUX.2 step");
    is_deeply([tools::_image_progress({stage => 'decode', step => 4, steps => 4, percent => 95})], ['decoding', 95], "the decode");
    is_deeply([tools::_image_progress({step => 3, steps => 20})], ['step 3 of 20', 15], "qwen-image-1: its steps' share");
    is_deeply([tools::_image_progress({stage => 'loading', percent => 42.4})], ['loading the model', 42], "the model loads: its percent");
}

# a file of that name already there is kept as it is: the picture goes to the first free name, and
# the result names it (the chat shows each picture as it was made)
{
    spew("$ws/cube.png", "old bytes");
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a red cube', 'cube.png', '512x512', '4', '7', 'z-image-turbo']);
    ok(!$err, "a name already taken is made again") or diag($err);
    like($res, qr/\Awrote cube-2\.png: 512x512, seed 7/, "the picture goes to cube-2.png, and the result names it");
    is(slurp("$ws/cube.png"), "old bytes", "the file that was there stays as it was");
    is(slurp("$ws/cube-2.png"), $PNG, "the new picture is the new file");
    is($tools::CHANGES[-1]{path}, 'cube-2.png', "the change is the new file");
    ok(!defined $tools::CHANGES[-1]{old}, "a new file: no old content for undo");
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a blue cube', 'cube.png', '512x512', '4', '7', 'z-image-turbo']);
    like($res // '', qr/\Awrote cube-3\.png/, "and the next one goes to the next free name, cube-3.png");
    is(slurp("$ws/cube-2.png"), $PNG, "cube-2.png is not touched by it");
    @tools::CHANGES = ();
}

# the default names: image_<seed>.png, and a random seed when none is given (or 'random'), named in the result
{
    my ($res) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a dog', '', '', '', '3', 'z-image-turbo']);
    like($res, qr/wrote image_3\.png: 1024x1024, seed 3/, "no output name: image_<seed>.png, and 1024 x 1024");
    ok(-f "$ws/image_3.png", "the file is there");
    is($REQ[-1]{data} =~ /"seed":3/ ? 1 : 0, 1, "the seed of the request is the one given");

    my %seen;
    for my $given ('', 'random', 'Random') {
        ($res) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a cat', '', '', '', $given, 'z-image-turbo']);
        my ($n) = ($res // '') =~ m/wrote image_(\d+)\.png: 1024x1024, seed (\d+)/;
        ok(defined $n, "seed '$given': a random one, named in the result and the file name") or diag($res);
        my ($sent) = $REQ[-1]{data} =~ m/"seed":(\d+)/;
        is($sent, $n, "  and the one sent");
        ok($n <= 2147483647, "  from 0 to 2**31 - 1");
        $seen{$n}++;
    }
    ok(keys(%seen) >= 2, "random seeds differ");
    @tools::CHANGES = ();
}

# ---------------------------------------------------------------------------
# refusals: nothing is asked of the service, nothing is written

{
    mkdir "$ws/a_dir.png";
    my $asked = scalar @REQ;
    my @refuse = (
        [['', 'x.png'],                    qr/no prompt/,                          "no prompt"],
        [['a', 'x.jpg'],                   qr/the output must be a \.png file/,    "an output that is not a .png"],
        [['a', 'x.png', '', '0'],          qr/steps: a whole number from 1 to 100/, "steps 0"],
        [['a', 'x.png', '', '101'],        qr/steps: a whole number from 1 to 100/, "steps 101"],
        [['a', 'x.png', '', 'many'],       qr/steps: a whole number from 1 to 100/, "steps not a number"],
        [['a', 'x.png', '', '', '', 'qwen image'], qr/model: the name of an image model/, "a model name with a space"],
        [['a', 'x.png', '', '', '', '../x'], qr/model: the name of an image model/, "a model name that is a path"],
        [['a', 'x.png', '', '', 'x1'],     qr/seed: a whole number/,              "a seed that is not a number"],
    );
    for my $case (@refuse) {
        my ($args, $re, $what) = @$case;
        my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', $args);
        ok($err, "refused: $what") or diag($res);
        like($err // '', $re, "  and the reason says so");
    }
    is(scalar(@REQ), $asked, "no request went to the service for any of them");
    ok(!-e "$ws/x.png" && !-e "$ws/x.jpg", "and nothing was written");
}

# a name taken by a folder is taken too: the picture goes to the next free name, the folder stays
{
    my $before = scalar @REQ;
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a', 'a_dir.png', '', '', '', 'z-image-turbo']);
    ok(!$err, "a folder of that name: the picture is made") or diag($err);
    like($res // '', qr/\Awrote a_dir-2\.png/, "it goes to a_dir-2.png");
    ok(-d "$ws/a_dir.png", "and the folder stays");
    is(scalar(@REQ), $before + 1, "one request for it");
}

# no service set up: the sub itself refuses (the tool is not offered then, see available)
{
    local $::ORIG_ENV{AI_IMAGE_URL} = '';
    my $ok = eval {tools::generate_image_3a7c(['a', 'x.png']); 1};
    ok(!$ok, "without AI_IMAGE_URL the tool refuses");
    like($@, qr/no image service is set up/, "and says which setting is missing");
}

# the service's failures: its error, or an answer with no picture, is an error and leaves no file
{
    $REPLY = sub { {code => 500, error => "HTTP status 500", headers => {}, body => "out of memory"} };
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a', 'fail.png', '', '', '', 'z-image-turbo']);
    like($err // '', qr/HTTP status 500/, "a failed request is an error");
    ok(!-e "$ws/fail.png", "and leaves no file");

    $REPLY = sub { {code => 200, error => undef, headers => {}, body => '{"data":[]}'} };
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a', 'empty.png', '', '', '', 'z-image-turbo']);
    like($err // '', qr/the image service sent no image/, "an answer with no picture is an error");
    ok(!-e "$ws/empty.png", "and leaves no file");

    $REPLY = sub { reply_with_png("GIF89a" . ("\0" x 20)) };
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a', 'wrong.png', '', '', '', 'z-image-turbo']);
    like($err // '', qr/the image service sent no PNG/, "a picture that is not a PNG is refused");
    ok(!-e "$ws/wrong.png" && !glob("$ws/.aicli-*"), "and leaves no file or temp file");
    $REPLY = sub { reply_with_png($PNG) };
}

# ---------------------------------------------------------------------------
# the file a call made is offered to the page: its name with the defaults, when it is there

# (the name is the one the result gives: a name that was taken gets another)
is(tools::offered_file('generate_image', ['a', 'cube.png', '', '', ''], $ws, "wrote cube-2.png: 1024x1024, seed 42, 9 bytes\n"),
    'cube-2.png', "the file the result names is offered");
is(tools::offered_file('generate_image', ['a', '', '', '', '3'], $ws, "wrote image_3.png: 1024x1024, seed 3, 9 bytes\n"),
    'image_3.png', "the default name too");
ok(!defined tools::offered_file('generate_image', ['a', 'missing.png'], $ws, "wrote missing.png: 1024x1024, seed 42, 9 bytes\n"),
    "a file that is not there is not offered");
ok(!defined tools::offered_file('generate_image', ['a', '../outside.png'], $ws, "wrote ../outside.png: 1024x1024, seed 42, 9 bytes\n"),
    "a file outside the workspace is not offered");
ok(!defined tools::offered_file('generate_image', ['a', 'cube.png'], $ws, "[ERROR] problem running tool 'generate_image': HTTP status 500\n"),
    "a failed call offers no file");
ok(!defined tools::offered_file('bash', ['ls'], $ws), "a tool that writes no file offers nothing");

# ---------------------------------------------------------------------------
# a turn of the chat: the picture is made, and the page gets the file as an event

{
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_IMAGE => 1, AI_IMAGE_URL => 'http://img.test:8000/rocm', AI_TOOL_DISPLAY => 'brief');
    my $ws2 = workspace();
    my @EV;
    local $ai::EVENT_SINK = sub { push @EV, [@_] };
    # no model asked: flux2-klein-4b, a job of the service (its POST answers the id, its state is completed at once, its content is the PNG)
    my $saved = $REPLY;
    local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
    $REPLY = sub {
        my ($r) = @_;
        return {code => 202, error => undef, headers => {}, body => $J->encode({id => 'img_t_1', status => 'queued'})} if $r->{method} eq 'post';
        return {code => 200, error => undef, headers => {}, body => $PNG} if $r->{url} =~ m{/content\z};
        return {code => 200, error => undef, headers => {}, body => $J->encode({id => 'img_t_1', status => 'completed'})};
    };
    TestAI::mock_http(
        calls_reply(['generate_image', 'call_img', $J->encode({prompt => 'a blue cube', output => 'chat.png'})]),
        text_reply("here it is"),
    );
    TestAI::capture {ai::chat_completion("draw a blue cube")};
    loop::run(sub {!jobs::running()}); # the picture is made by its job, after the turn's answer
    my ($file) = grep {$_->[0] eq 'file'} @EV;
    ok($file, "a turn: the job's file is sent to the page as a file event");
    is($file ? $file->[1]{path} : undef, 'chat.png', "with its name in the workspace");
    ok(-f "$ws2/chat.png", "and the file is there");
    # the result is the model's next request, as a job's turn (the web interface wakes an idle chat with it)
    TestAI::mock_http(text_reply("the cube is there"));
    TestAI::capture {jobs::deliver(); ai::run_turn()};
    like($TestAI::REQUESTS[-1]{data} // '', qr/wrote chat\.png/, "the model gets the result, as the job's message");
    # the page's tool line: the summary, and the whole call for when it is opened
    my ($tool_ev) = grep {$_->[0] eq 'tool'} @EV;
    ok($tool_ev, "a turn in brief display: the tool line is sent to the page");
    like($tool_ev ? ($tool_ev->[1]{full} // '') : '',
        qr/\AGENERATE_IMAGE\n  prompt: a blue cube\n  output: chat\.png\n  size: \(empty\)/,
        "with the whole call: the name, then each argument in full");
    $REPLY = $saved;
}

# a call that failed offers no file
{
    TestAI::setup(AI_TOOL_CALLS => 'native', AI_IMAGE => 1, AI_IMAGE_URL => 'http://img.test:8000/rocm');
    my $ws3 = workspace();
    my @EV;
    local $ai::EVENT_SINK = sub { push @EV, [@_] };
    $REPLY = sub { {code => 500, error => "HTTP status 500", headers => {}, body => "busy"} };
    TestAI::mock_http(
        calls_reply(['generate_image', 'call_bad', $J->encode({prompt => 'a cube', output => 'bad.png'})]),
        text_reply("it failed"),
    );
    TestAI::capture {ai::chat_completion("draw again")};
    ok(!grep({$_->[0] eq 'file'} @EV), "a failed call sends no file event");
    $REPLY = sub { reply_with_png($PNG) };
}

# ---------------------------------------------------------------------------
# an edit: a picture of the workspace goes to POST /v1/images/edits in base64, with the prompt and the size; the output keeps the
# picture's shape; the model is flux2-klein-4b (the default), another FLUX.2 model or qwen-image-2.1 (the models that edit here); the arguments are checked
# before anything is asked

my $edit_ws = workspace();
{
    spew("$edit_ws/input.png", $PNG);
    @REQ = ();
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c',
        ['make the cube blue', 'blue.png', '256x256', '4', '9', 'qwen-image-2.1', 'input.png']);
    ok(!$err, "an edit is made") or diag($err);
    like($res, qr/wrote blue\.png: 256x256, seed 9, \d+ bytes \(an edit of input\.png\)/, "the result names the edit and its source");
    is($REQ[-1]{url}, 'http://img.test:8000/rocm/v1/images/edits', "an edit goes to the edits path");
    is_deeply($J->decode($REQ[-1]{data}),
        {model => 'qwen-image-2.1', prompt => 'make the cube blue', response_format => 'b64_json', size => '256x256', steps => 4, seed => 9,
         image => MIME::Base64::encode_base64($PNG, '')},
        "the request: the picture in base64, the prompt, the size, the steps and the seed");
    is(slurp("$edit_ws/blue.png"), $PNG, "the file is the PNG the service sent");
    @tools::CHANGES = ();
}
{  # no model asked: flux2-klein-4b, the default
    @REQ = ();
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['make it blue', '', '', '', '', '', 'input.png']);
    ok(!$err, "an edit without a model is flux2-klein-4b") or diag($err);
    is($J->decode($REQ[-1]{data})->{model}, 'flux2-klein-4b', "the model of an edit with no model is flux2-klein-4b");
    like($REQ[-1]{url}, qr{/v1/images/edits\z}, "and it goes to the edits path");
    @tools::CHANGES = ();
}
{  # flux2-klein-4b asked for: its size, steps and seed go to the service as given
    @REQ = ();
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c',
        ['make the cube green', 'green.png', '512x512', '4', '9', 'flux2-klein-4b', 'input.png']);
    ok(!$err, "an edit with flux2-klein-4b is made") or diag($err);
    like($res // '', qr/wrote green\.png: 512x512, seed 9, \d+ bytes \(an edit of input\.png\)/, "the result names the edit and its source");
    is($REQ[-1]{url}, 'http://img.test:8000/rocm/v1/images/edits', "an edit with flux2-klein-4b goes to the edits path");
    is_deeply($J->decode($REQ[-1]{data}),
        {model => 'flux2-klein-4b', prompt => 'make the cube green', response_format => 'b64_json', size => '512x512', steps => 4, seed => 9,
         image => MIME::Base64::encode_base64($PNG, '')},
        "the request: the picture in base64, the prompt, the size, the steps and the seed");
    is(slurp("$edit_ws/green.png"), $PNG, "the file is the PNG the service sent");
    @tools::CHANGES = ();
}
{  # flux2-klein-9b-nvfp4 asked for: an edit as the klein 4B's, to the edits path, with its model named in the request
    @REQ = ();
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c',
        ['make the cube red', 'red.png', '512x512', '4', '9', 'flux2-klein-9b-nvfp4', 'input.png']);
    ok(!$err, "an edit with flux2-klein-9b-nvfp4 is made") or diag($err);
    like($res // '', qr/wrote red\.png: 512x512, seed 9, \d+ bytes \(an edit of input\.png\)/, "the result names the edit and its source");
    is($REQ[-1]{url}, 'http://img.test:8000/rocm/v1/images/edits', "an edit with flux2-klein-9b-nvfp4 goes to the edits path");
    is_deeply($J->decode($REQ[-1]{data}),
        {model => 'flux2-klein-9b-nvfp4', prompt => 'make the cube red', response_format => 'b64_json', size => '512x512', steps => 4, seed => 9,
         image => MIME::Base64::encode_base64($PNG, '')},
        "the request: the picture in base64, the prompt, the size, the steps and the seed");
    is(slurp("$edit_ws/red.png"), $PNG, "the file is the PNG the service sent");
    @tools::CHANGES = ();
}
{
    my ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '', '', '', 'z-image-turbo', 'input.png']);
    like($err // '', qr/an edit takes flux2-klein-4b, .*model is 'z-image-turbo'/, "an edit with another model is refused");
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '', '', '', 'qwen-image-1', 'input.png']);
    like($err // '', qr/an edit takes .*flux2-dev or qwen-image-2\.1 .*model is 'qwen-image-1'/, "an edit with qwen-image-1 is refused");
    # flux2-dev and the BF16 FLUX.2 9B: the edit is a job of the service (minutes), with the picture; dev keeps the picture's own size
    for my $c (['flux2-dev', '', undef, '1x1'], ['flux2-dev', '512x512', '512x512', '512x512'], ['flux2-klein-9b', '', '1024x1024', '1024x1024']) {
        my ($model, $size, $sent, $shown) = @$c;
        my $saved = $REPLY;
        $REPLY = sub {
            my ($r) = @_;
            return {code => 202, error => undef, headers => {}, body => $J->encode({id => 'img_e', status => 'queued'})} if $r->{method} eq 'post';
            return {code => 200, error => undef, headers => {}, body => $PNG} if $r->{url} =~ m{/content\z};
            return {code => 200, error => undef, headers => {}, body => $J->encode({id => 'img_e', status => 'completed', options => {edit => \1}})};
        };
        local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
        @REQ = ();
        ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['make it blue', "job-$model$size.png", $size, '', '9', $model, 'input.png']);
        ok(!$err, "an edit with $model is made") or diag($err);
        my ($post) = grep { $_->{method} eq 'post' } @REQ;
        is($post->{url}, 'http://img.test:8000/rocm/v1/images/jobs', "  as a job of the service");
        my $b = $J->decode($post->{data});
        is(MIME::Base64::decode_base64($b->{image} // ''), $PNG, "  with the picture");
        is($b->{size}, $sent, "  and its size ".($sent // "left to the service (the picture's own)"));
        like($res // '', qr/wrote job-\Q$model$size\E\.png: \Q$shown\E, seed 9, \d+ bytes \(\Q$model\E, an edit of input\.png\)/, "  the result names the edit");
        $REPLY = $saved;
    }
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '', '', '', '', 'missing.png']);
    like($err // '', qr/no such file: missing\.png/, "an edit of a missing picture is refused");
    spew("$edit_ws/notes.txt", "not a picture\n");
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '', '', '', '', 'notes.txt']);
    like($err // '', qr/notes\.txt is not a picture/, "a text file is refused as a picture");
    # every model expands on request: expand true for z-image-turbo is sent
    {
        my $before = scalar @REQ;
        ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', 'expand-zimage.png', '', '', '', 'z-image-turbo', '', 'true']);
        ok(!$err, "expand true for z-image-turbo: the picture made") or diag($err);
        my ($post) = grep { $_->{method} eq 'post' } @REQ[$before .. $#REQ];
        ok($post && $J->decode($post->{data})->{expand}, "and expand true is sent");
    }
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '', '', '', 'minimax-h3-image', '', 'maybe']);
    like($err // '', qr/expand: 'true' or 'false'/, "expand takes true or false");
    # the expansion's seed: a number or random is sent (and asks for the expansion), with expand false it goes, a bad one is refused
    for my $case (['7', '', 7, 1, 'a number, without expand: it asks for the expansion'], ['Random', 'true', 'random', 1, 'random'],
                  ['7', 'false', undef, 0, 'with expand false it goes']) {
        my ($es, $ex, $want, $expand, $what) = @$case;
        my $before = scalar @REQ;
        ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', "es-$before.png", '', '', '', 'z-image-turbo', '', $ex, '', '', $es]);
        ok(!$err, "expand_seed $what: the picture made") or diag($err);
        my ($post) = grep { $_->{method} eq 'post' } @REQ[$before .. $#REQ];
        my $b = $post ? $J->decode($post->{data}) : {};
        is($b->{expand_seed}, $want, "expand_seed $what: sent as " . ($want // 'nothing'));
        is($b->{expand} ? 1 : 0, $expand, "expand_seed $what: expand " . ($expand ? 'true' : 'not true'));
    }
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '', '', '', 'z-image-turbo', '', 'true', '', '', '-1']);
    like($err // '', qr/expand_seed: a whole number, or random/, "a bad expand_seed is refused");
    # minimax-h3-image: the user's prompt strictly (expand false, no size: the server sizes it), and a 2048 x 2048 picture. It is a job
    # of the service: its POST answers the id, its state is completed at once (its options name the size: the one asked, else 1408 x 768
    # as the aspect ratio's), its content is the PNG
    my $saved_reply = $REPLY;
    local $::ORIG_ENV{AI_IMAGE_POLL} = 0.01;
    my $MM_SIZE;  # the size the job was posted with (undef: none asked)
    $REPLY = sub {
        my ($r) = @_;
        if ($r->{method} eq 'post') {
            $MM_SIZE = $J->decode($r->{data})->{size};
            return {code => 202, error => undef, headers => {}, body => $J->encode({id => 'img_mm_1', status => 'queued'})};
        }
        return {code => 200, error => undef, headers => {}, body => $PNG} if $r->{url} =~ m{/content\z};
        return {code => 200, error => undef, headers => {},
            body => $J->encode({id => 'img_mm_1', status => 'completed', options => {size => $MM_SIZE // '1408x768', seed => 42, response_format => 'png'}})};
    };
    my $minimax_post = sub {  # the job's POST among the requests since $before
        my ($before) = @_;
        my ($post) = grep { $_->{method} eq 'post' } @REQ[$before .. $#REQ];
        return $post;
    };
    {
        my $before = scalar @REQ;
        my ($res, $err2) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a strict prompt', '', '', '', '', 'minimax-h3-image', '', 'false']);
        ok(!$err2, "a minimax picture with expand false is made") or diag($err2);
        like($res // '', qr/: 1408x768, seed \d+, \d+ bytes \(minimax-h3-image\)/, "with no size asked the size is the server's, from the job");
        my $post = $minimax_post->($before);
        ok($post, "a minimax request with expand false goes to the service as a job");
        is($post->{url}, 'http://img.test:8000/rocm/v1/images/jobs', "the job is started on the jobs path");
        my $b = $J->decode($post->{data});
        is($b->{prompt}, 'a strict prompt', "the prompt goes as written");
        ok(exists $b->{expand} && !$b->{expand}, "expand false is sent as false");
        ok(!exists $b->{size}, "without a size the server sizes it (the expansion's ratio)");
    }
    {
        my $before = scalar @REQ;
        my ($res, $err2) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a cat', '', '2048x2048', '', '', 'minimax-h3-image', '', 'true']);
        my $post = $minimax_post->($before);
        ok($post, "a 2048 x 2048 minimax request goes to the service as a job");
        my $b = $J->decode($post->{data});
        is($b->{size}, '2048x2048', "the size as asked");
        ok($b->{expand}, "expand true is sent as true");
    }
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '4096x4096', '', '', 'minimax-h3-image', '', '']);
    like($err // '', qr/at most 2048 x 2048 pixels/, "a minimax size above 2048 x 2048 is refused");
    # lora: a LoRA of the service (flux2-dev only), looked up in its model list and sent by its name; read forgivingly
    {
        my $saved = $REPLY;
        $REPLY = sub {
            my ($r) = @_;
            return $saved->($r) unless $r->{url} =~ m/kind=image/;
            return {code => 200, error => undef, headers => {}, body => $J->encode({object => 'list', data => [
                {id => 'flux2-dev', loras => [{name => 'turbo-comfyui', recipe => 'turbo'}, {name => 'plain-test', recipe => 'plain'}]}]})};
        };
        ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '', '', '', 'flux2-dev', '', '', '', 'bad name!']);
        like($err // '', qr/lora: 'bad name!' is not one of flux2-dev's LoRAs: turbo-comfyui \(turbo\), plain-test \(plain\)/,
             "a lora that fits none is refused with the list of them");
        ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '', '', '', 'z-image-turbo', '', '', '', 'turbo-comfyui']);
        like($err // '', qr/lora: the LoRAs are for flux2-dev/, "a lora is refused for another model");
        ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '', '', '', 'flux2-dev', 'input.png', '', '', 'turbo']);
        like($err // '', qr/an edit takes no LoRA: leave lora empty/, "an edit with a lora is refused");
        # the turbo recipe has its own 8 steps: another number contradicts it, and nothing is asked of the service
        for my $l ('turbo', 'flux2-dev') {
            my $before = scalar @REQ;
            ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a fox', 'foxc.png', '', '28', '', 'flux2-dev', '', '', '', $l]);
            like($err // '', qr/always runs 8 steps, but steps is 28: for 28 steps leave lora empty/, "lora $l with 28 steps is refused, and says how");
            ok(!$minimax_post->($before), "  no job for it");
        }
        # no LoRA, in words: not looked up as a name
        for my $l ('no turbo', 'without the turbo LoRA', 'no-lora', 'No LoRA', 'none (no LoRA)', 'off') {
            my $before = scalar @REQ;
            my ($r, $e) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a fox', '', '', '28', '', 'flux2-dev', '', '', '', $l]);
            ok(!$e, "lora '$l': made") or diag($e);
            my $post = $minimax_post->($before);
            my $b = $post ? $J->decode($post->{data}) : {};
            ok($post && !exists $b->{lora} && ($b->{steps} // 0) == 28, "  with no LoRA and the 28 steps");
        }
        my $n = 0;
        for my $case (
            [['a fox', 'fox1.png', '', '', '', 'flux2-dev', '', '', '', 'turbo-comfyui'], 'the exact name'],
            [['a fox', 'fox2.png', '', '8', '', 'flux2-dev', '/', 'false', 'false', 'flux2-dev'], "the model's name, steps 8, image /"],
            [['a fox', '/fox3.png', '1024', '', '', 'flux2-dev', '', '', '', 'flux2-dev: turbo-comfyui'], 'model: name, an output at /'],
            [['a fox', 'fox4.png', '', '', '', '', 'none', '', '', 'turbo'], 'turbo with no model'],
        ) {
            my ($args, $what) = @$case;
            my $before = scalar @REQ;
            my ($r, $e) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', $args);
            ok(!$e, "lora as $what: made") or diag($e);
            like($r // '', qr{(?<![/\w])fox\d\.png}, "  written by its name in the workspace") if $what =~ m/output at/;
            my $post = $minimax_post->($before);
            my $b = $post ? $J->decode($post->{data}) : {};
            is($b->{model}, 'flux2-dev', "  for flux2-dev");
            is($b->{lora}, 'turbo-comfyui', "  with the turbo LoRA");
            ok(!exists $b->{steps} && !exists $b->{image} && !exists $b->{expand} && !exists $b->{fast}, "  and nothing else that does not apply");
            is($b->{size}, '1024x1024', "  at 1024x1024");
        }
        $REPLY = $saved;
    }
    # image_loras: the service's LoRAs by model, from its model list (kind image), each with its recipe
    {
        my $saved = $REPLY;
        $REPLY = sub { {code => 200, error => undef, headers => {}, body => $J->encode({object => 'list', data => [
            {id => 'flux2-dev', loras => [{name => 'turbo-comfyui', recipe => 'turbo'}, {name => 'plain-test', recipe => 'plain'}]},
            {id => 'z-image-turbo'}]})} };
        my $before = scalar @REQ;
        my ($res, $err2) = exec_tool('image_loras', 'IMAGE_LORAS_5e2a', ['']);
        is($REQ[-1]{url}, 'http://img.test:8000/rocm/v1/models?kind=image', "image_loras asks the service's image models");
        like($res // '', qr{flux2-dev: turbo-comfyui \(turbo\), plain-test \(plain\)}, "the LoRAs of flux2-dev with their recipes");
        unlike($res // '', qr/z-image/, "a model without LoRAs is not listed");
        my ($r2) = exec_tool('image_loras', 'IMAGE_LORAS_5e2a', ['flux2-klein-4b']);
        like($r2 // '', qr/no LoRAs for flux2-klein-4b/, "a model without LoRAs says so");
        $REPLY = $saved;
    }
    # fast: the linears' choice, for minimax-h3-image only; sent as a JSON boolean, and left out when empty (the server's default)
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', 'fast-dropped.png', '', '', '', 'flux2-klein-4b', '', '', 'false']);
    ok(!$err, "fast for another model than minimax-h3-image is dropped, not refused") or diag($err);
    ($res, $err) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['x', '', '', '', '', 'minimax-h3-image', '', '', 'maybe']);
    like($err // '', qr/fast: 'true' or 'false'/, "fast takes true or false");
    {
        my $before = scalar @REQ;
        my ($res, $err2) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a cat', '', '', '', '', 'minimax-h3-image', '', '', 'false']);
        my $post = $minimax_post->($before);
        ok($post, "a minimax request with fast false goes to the service");
        my $b = $J->decode($post->{data});
        ok(exists $b->{fast} && !$b->{fast}, "fast false is sent as false");
    }
    {
        my $before = scalar @REQ;
        my ($res, $err2) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a cat', '', '', '', '', 'minimax-h3-image', '', '', 'true']);
        my $post = $minimax_post->($before);
        ok($post, "a minimax request with fast true goes to the service");
        my $b = $J->decode($post->{data});
        ok($b->{fast}, "fast true is sent as true");
    }
    {
        my $before = scalar @REQ;
        my ($res, $err2) = exec_tool('generate_image', 'GENERATE_IMAGE_3a7c', ['a cat', '', '', '', '', 'minimax-h3-image', '', '', '']);
        my $post = $minimax_post->($before);
        ok($post, "a minimax request without fast goes to the service");
        ok(!exists $J->decode($post->{data})->{fast}, "an empty fast is left out: the server's default");
    }
    $REPLY = $saved_reply;
}
{
    my $t = $tools::TOOLS->{generate_image};
    ok((grep {$_ eq 'image'} tools::arg_names($t)), "the tool takes the picture as an argument");
    is((tools::arg_names($t))[6], 'image', "as the image argument (after the model)");
    is((tools::arg_names($t))[-1], 'expand_seed', "and the expand_seed argument last");
    is((tools::arg_names($t))[-2], 'lora', "after the lora argument");
    is((tools::arg_names($t))[-3], 'fast', "after the fast argument");
    is((tools::arg_names($t))[-4], 'expand', "after the expand argument");
    like($t->{properties}{expand_seed}{description}, qr/Leave empty unless the user asks for another expanded caption/,
        "expand_seed is left empty unless the user asks for another caption");
    ok(exists $t->{properties}{image}, "with its description");
    like($t->{properties}{prompt}{description}, qr/copied as written, articles included/,
        "the prompt is the user's own words with expand false, articles included");
    like($t->{properties}{fast}{description}, qr/Leave empty unless the user asks for the fast linears/,
        "fast is left empty unless the user asks for the fast linears");
}

# ---------------------------------------------------------------------------
# the same helpers as t/86 use, for the scripted turns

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

done_testing();
