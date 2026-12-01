#!/usr/bin/perl
# generate_3d: a picture of the workspace to a 3D model through the 3D service (TRELLIS.2): a textured GLB, the mesh alone or an
# STL. The job is started (POST: the picture in base64 and the options) and the tool answers its id at once; the job goes on in
# the service, and a watch on the event loop asks its state on a timer until it is done, downloads the model and writes it to the
# workspace whole (the undo journal first; a failure leaves nothing). generate_3d_status gives a job's state at any time, starts a
# watch for it, writes its model, resumes an interrupted job. The arguments are checked before anything is asked; the service's
# refusals and failures; a job over AI_3D_TIMEOUT; a sub-agent's call (a job of the loop); a stop during the start cancels the job,
# a stop after it does not.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use JSON::XS ();
use MIME::Base64 ();
use Time::HiRes ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

my $J = JSON::XS->new->canonical(1)->utf8;
my $PNG = "\x89PNG\r\n\x1a\n" . ("\0\x01" x 50);
my $GLB = "glTF\x02\0\0\0" . ("\x07" x 200);
my $STL = ("\0" x 80) . pack('V', 2) . ("\x01" x 100);   # a binary STL of two faces

sub slurp { my ($f) = @_; open(my $h, '<:raw', $f) or return undef; local $/; my $d = <$h>; close $h; return $d }
sub spew  { my ($f, $d) = @_; open(my $h, '>:raw', $f) or die "$f: $!"; print {$h} $d; close $h; return }

# what the watches say: log::notice (a model written) and log::error (a job that did not end well) are kept here
my @NOTES;
{
    no warnings 'redefine';
    *log::notice = sub { push @NOTES, "@_" };
    *log::error  = sub { push @NOTES, "ERROR @_" };
}

# the 3D service: loop::http answers at once; %SVC says what each step gives. polls: the states before the one in done
my (@REQ, %SVC);
sub reset_service {
    %SVC = (start => sub { {code => 200, error => undef, body => $J->encode({id => '3d_000000000000000000000000000000ff', status => 'in_progress'})} },
            polls => [{status => 'in_progress', progress => {stage => 'shape', step => 3, steps => 12}}],
            done  => {status => 'completed', bytes => length($GLB), seconds => 201.3, options => {resolution => 512}},
            content => sub { {code => 200, error => undef, body => $GLB} },
            delete  => sub { {code => 200, error => undef, body => ''} });
}
my (@HELD, $HOLD); # with $HOLD a start's POST is kept in @HELD until the test answers it (a cancel while the start waits for the id)
{
    no warnings 'redefine';
    *loop::http = sub {
        my (%r) = @_;
        push @REQ, \%r;
        if (($r{method} // '') eq 'post' and $HOLD) { push @HELD, \%r; return }
        my $reply;
        if (($r{method} // '') eq 'post' and $r{url} =~ m{/resume\z}) {
            $reply = $SVC{start}->(\%r);
        } elsif (($r{method} // '') eq 'post') {
            $reply = $SVC{start}->(\%r);
        } elsif (($r{method} // '') eq 'delete') {
            $reply = $SVC{delete}->(\%r);
        } elsif ($r{url} =~ m{/content\z}) {
            $reply = $SVC{content}->(\%r);
        } else {
            my $st = @{$SVC{polls}} ? shift @{$SVC{polls}} : $SVC{done};
            $reply = ref($st) eq 'CODE' ? $st->(\%r) : {code => 200, error => undef, body => $J->encode($st)};
        }
        $r{on_done}->({headers => {}, %$reply});
        return;
    };
}
reset_service();

TestAI::setup(AI_TOOL_CALLS => 'native', AI_3D => 1, AI_3D_URL => 'http://3d.test:8000/rocm/', AI_3D_POLL => 0);
my $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
$ai::WORKSPACE = $ws;
chdir($ws);
spew("$ws/vase.png", $PNG);

# the chat's call answers at once; the watch of its job (on the event loop) writes the model when the job is done: settle runs the
# loop until no watch is left (a few seconds at most, for a watch that does not end)
sub settle {
    my $t = Time::HiRes::time();
    loop::run(sub { !tools::watching_3d() or Time::HiRes::time() - $t > 5 });
}
# a call of a tool: its answer (or its error), and what the watch said after it
sub call3d {
    my ($name, $tag, $args) = @_;
    @NOTES = ();
    my ($res, $err) = TestAI::finish_job(ai::execute_tool($name, $tag, $args));
    settle();
    return ($res, $err, join("\n", @NOTES, defined $res ? $res : (), defined $err ? "ERROR $err" : ()));
}

ok(tools::available('generate_3d'), "available: the 3D service is set");
ok(tools::available('generate_3d_status'), "and the status tool with it");
{
    local $::ORIG_ENV{AI_3D_URL} = '';
    ok(!tools::available('generate_3d'), "not available without AI_3D_URL");
    ok(!tools::available('generate_3d_status'), "nor the status tool");
}

# the model: the start answers the id at once, the watch asks the state until it is done, the model is downloaded and written
{
    @REQ = ();
    my ($res, $err) = ai::execute_tool('generate_3d', 'GENERATE_3D_4c9a',
        ['vase.png', 'vase-model.glb', '512', '3', 'remove', '200000', '2048']);
    ok(!$err, "the job is started") or diag($err);
    like($res // '', qr/\Ajob J\d+ started \(generate_3d\): its result comes into the chat when it is done/,
        "the call answers at once with the job's id");
    is(scalar(@REQ), 1, "the call made only the start: the rest goes on in the background");
    ok(!-e "$ws/vase-model.glb", "and no model is written yet");
    my ($text, $jerr) = TestAI::finish_job($res, $err);
    ok(!$jerr, "the job is done: its watch wrote the model") or diag($jerr);
    is(slurp("$ws/vase-model.glb"), $GLB, "the watch writes the model the service sent");
    like($text // '', qr/wrote vase-model\.glb: \d+ bytes of GLB \(resolution 512, seed 3, 201 seconds in the service\)/,
        "the model written is said: its name, size, resolution, seed and the service's time");
    is(scalar(@REQ), 4, "four requests: the start, two states (in progress, then completed), the model");
    is($REQ[0]{url}, 'http://3d.test:8000/rocm/v1/3d/generations', "the start: the base (its slash taken off) and the path");
    is_deeply($J->decode($REQ[0]{data}),
        {model => 'trellis-2', image => MIME::Base64::encode_base64($PNG, ''), resolution => 512, seed => 3,
         remove_background => 'true', faces => 200000, texture_size => 2048},
        "the start's body: the model, the picture in base64, and the options as the service names them");
    is($REQ[1]{url}, 'http://3d.test:8000/rocm/v1/3d/generations/3d_000000000000000000000000000000ff', "the state is asked by the job's id");
    is($REQ[3]{url}, 'http://3d.test:8000/rocm/v1/3d/generations/3d_000000000000000000000000000000ff/content', "the model is the job's content");
    ok(!glob("$ws/.aicli-*"), "no temp file is left");
    my $last = $tools::CHANGES[-1];
    is($last->{tool}, 'generate_3d', "the change is listed under the tool");
    ok($last->{binary}, "as a binary file");
    like(slurp("$ai::AI_SESSION_DIR/undo/journal") // '', qr/"tool":"generate_3d"/, "the journal of the session has the entry");
    @tools::CHANGES = ();
}

# the defaults: the picture's name with .glb, the seed 0, the rest the service's; keep and auto name the background
{
    reset_service(); @REQ = ();
    $SVC{done} = {status => 'completed', seconds => 800, options => {resolution => 1024}};
    my ($res, $err, $notes) = call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png']);
    ok(!$err, "a picture alone is enough") or diag($err);
    like($notes, qr/wrote vase\.glb: .*\(resolution 1024, seed 0, 800 seconds in the service\)/,
        "no output: the picture's name with .glb");
    is_deeply($J->decode($REQ[0]{data}), {model => 'trellis-2', image => MIME::Base64::encode_base64($PNG, ''), seed => 0},
        "the start leaves out what is not given");
    reset_service(); @REQ = ();
    call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'kept.glb', '', '', 'keep']);
    is($J->decode($REQ[0]{data})->{remove_background}, 'false', "keep: the whole picture (remove_background false)");
    reset_service(); @REQ = ();
    call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'auto.glb', '', '', 'AUTO']);
    is($J->decode($REQ[0]{data})->{remove_background}, 'auto', "auto (any case): the service decides");
    is(tools::model3d_output('', 'uploads/cup.photo.jpg'), 'cup.photo.glb', "the default name: the picture's name, its last extension .glb");
    is(tools::model3d_output('', 'cup.png', 'stl'), 'cup.stl', "and .stl for an STL");
    @tools::CHANGES = ();
}

# the mesh alone (format mesh: texture false), and an STL for a 3D printer (format stl: its size, its own checks)
{
    reset_service(); @REQ = ();
    my ($res, $err, $notes) = call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'plain.glb', '512', '', '', '', '', 'mesh']);
    ok(!$err, "the mesh alone is made") or diag($err);
    like($notes, qr/wrote plain\.glb: \d+ bytes of GLB, the mesh alone \(/, "the result says it is the mesh alone");
    is($J->decode($REQ[0]{data})->{texture}, JSON::XS::false, "the start asks for no texture");
    ok(!exists $J->decode($REQ[0]{data})->{format}, "and leaves the format (glb) to the service");

    reset_service(); @REQ = ();
    $SVC{content} = sub { {code => 200, error => undef, body => $STL} };
    ($res, $err, $notes) = call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', '', '512', '', '', '', '', 'STL', '80']);
    ok(!$err, "an STL is made") or diag($err);
    like($notes, qr/wrote vase\.stl: 184 bytes of STL, 2 faces, 80 mm \(resolution 512/, "the default name is .stl; the faces and the size");
    is(slurp("$ws/vase.stl"), $STL, "the file is the STL the service sent");
    my $b = $J->decode($REQ[0]{data});
    is($b->{format}, 'stl', "the start asks for an STL");
    is($b->{size_mm}, 80, "of the size given");
    ok(grep({ $_ eq 'Accept: model/stl' } @{$REQ[3]{headers}}), "the download accepts model/stl");

    reset_service(); @REQ = ();
    $SVC{content} = sub { {code => 200, error => undef, body => $STL} };
    ($res, $err, $notes) = call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'hollow.stl', '512', '', '', '', '', 'stl', '80', '2']);
    ok(!$err, "a hollow STL is made") or diag($err);
    like($notes, qr/wrote hollow\.stl: 184 bytes of STL, 2 faces, 80 mm, hollow: 2 mm walls, 3 mm drain holes \(/,
        "the result says hollow, its walls and the default drain");
    $b = $J->decode($REQ[0]{data});
    is($b->{hollow_mm}, 2, "the start asks for the walls");
    ok(!exists $b->{drain_mm}, "and leaves the drain to the service's default");

    reset_service(); @REQ = ();
    $SVC{content} = sub { {code => 200, error => undef, body => $STL} };
    ($res, $err, $notes) = call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'sealed.stl', '', '', '', '', '', 'stl', '', '1.5', '0']);
    like($notes, qr/hollow: 1\.5 mm walls, no drain holes/, "no drain holes asked: said so");
    is_deeply([@{$J->decode($REQ[0]{data})}{qw(hollow_mm drain_mm)}], [1.5, 0], "the walls and drain 0 sent");

    reset_service(); @REQ = ();
    $SVC{content} = sub { {code => 200, error => undef, body => $STL} };
    ($res, $err, $notes) = call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'solid.stl', '', '', '', '', '', 'stl', '', '0']);
    unlike($notes, qr/hollow/, "hollow_mm 0 is a solid model");
    ok(!exists $J->decode($REQ[0]{data})->{hollow_mm}, "  and asks for no hollow");
    @tools::CHANGES = ();
}

# a file of that name already there stays as it was: the model goes to the first free name, and the watch says it
{
    reset_service();
    spew("$ws/vase.glb", "old model");
    my ($res, $err, $notes) = call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png']);
    ok(!$err, "a name already taken is made again") or diag($err);
    like($notes, qr/wrote vase-2\.glb: /, "the model goes to vase-2.glb");
    is(slurp("$ws/vase.glb"), "old model", "the file that was there stays as it was");
    is(slurp("$ws/vase-2.glb"), $GLB, "the new model is the new file");
    @tools::CHANGES = ();
}

# refusals: nothing is asked of the service
{
    spew("$ws/notes.txt", "not a picture");
    my $asked = scalar @REQ;
    my @refuse = (
        [[''],                                          qr/no input/,                          "no picture"],
        [['nothere.png'],                               qr/no such file: nothere\.png/,        "a picture that is not there"],
        [['notes.txt'],                                 qr/not a picture/,                     "a file that is not a picture"],
        [['../vase.png'],                               qr/outside of the workspace/,          "a picture outside the workspace"],
        [['vase.png', '../x.glb'],                      qr/outside of the workspace/,          "an output outside the workspace"],
        [['vase.png', 'x.obj'],                         qr/the output must be a \.glb file/,   "an output that is not a .glb"],
        [['vase.png', '', '768'],                       qr/resolution: 512 or 1024/,           "a resolution the service does not have"],
        [['vase.png', '', '', 'x'],                     qr/seed: a whole number/,              "a seed that is not a number"],
        [['vase.png', '', '', '', 'maybe'],             qr/background: auto, remove or keep/,  "a background that is not one of the three"],
        [['vase.png', '', '', '', '', '10'],            qr/faces: a whole number from 1000/,   "too few faces"],
        [['vase.png', '', '', '', '', '', '300'],       qr/texture_size: 512, 1024, 2048 or 4096/, "a texture size the service does not take"],
        [['vase.png', '', '', '', '', '', '', 'obj'],   qr/format: glb, mesh or stl/,          "a format that is not one of the three"],
        [['vase.png', '', '', '', '', '', '', 'stl', '0'], qr/size_mm: a number of millimetres/, "an STL of 0 mm"],
        [['vase.png', '', '', '', '', '', '', 'stl', 'big'], qr/size_mm: a number of millimetres/, "a size that is not a number"],
        [['vase.png', '', '', '', '', '', '', 'glb', '80'], qr/size_mm is for the format stl/,  "a size for a GLB"],
        [['vase.png', '', '', '', '', '', '', 'mesh', '', '2'], qr/hollow_mm is for the format stl/, "a hollow mesh GLB"],
        [['vase.png', '', '', '', '', '', '', 'stl', '', 'thick'], qr/hollow_mm: a number of millimetres/, "walls that are not a number"],
        [['vase.png', '', '', '', '', '', '', 'stl', '', '2', '2000'], qr/drain_mm: a number of millimetres/, "a drain of 2 m"],
        [['vase.png', '', '', '', '', '', '', 'stl', '', '', '3'], qr/drain_mm is for a hollow model/, "a drain without a hollow"],
        [['vase.png', 'x.glb', '', '', '', '', '', 'stl'], qr/the output must be a \.stl file/, "an STL named .glb"],
        [['vase.png', 'x.stl', '', '', '', '', '', 'mesh'], qr/the output must be a \.glb file/, "a mesh GLB named .stl"],
    );
    for my $case (@refuse) {
        my ($args, $re, $what) = @$case;
        my ($res, $err) = ai::execute_tool('generate_3d', 'GENERATE_3D_4c9a', $args);
        ok($err, "refused: $what") or diag($res);
        like($err // '', $re, "  and the reason says so");
    }
    {
        local $::ORIG_ENV{AI_3D_MAX} = 10;
        my ($res, $err) = ai::execute_tool('generate_3d', 'GENERATE_3D_4c9a', ['vase.png']);
        like($err // '', qr/bigger than 10 bytes \(AI_3D_MAX\)/, "refused: a picture over AI_3D_MAX");
    }
    is(scalar(@REQ), $asked, "no request went to the service for any of them");
    eval { local $::ORIG_ENV{AI_3D_URL} = ''; tools::generate_3d_4c9a(['vase.png']) };
    like($@, qr/no 3D service is set up \(AI_3D_URL\)/, "the handler says what is missing without AI_3D_URL");
}

# the service's refusals (the start: the call's error) and failures (a job's watch: an error in the log)
{
    my @cases = (
        [sub { $SVC{start} = sub { {code => 429, error => 'HTTP status 429', body => '{"error":{"message":"a 3D generation is running: try again when it completes"}}'} } },
         qr/the 3D service is busy with another model/, "busy (429)"],
        [sub { $SVC{start} = sub { {code => 400, error => 'HTTP status 400', body => '{"error":{"message":"the mask is empty: no object in the image"}}'} } },
         qr/the 3D service refused the picture: the mask is empty/, "a refusal with the service's reason"],
        [sub { $SVC{start} = sub { {code => 413, error => 'HTTP status 413', body => "<html>\n<head><title>413 Request Entity Too Large</title></head>\n</html>"} } },
         qr/the 3D service refused the picture as too large \(HTTP 413\): vase\.png is 0\.0 MB, 0\.0 MB in the request \(base64 makes it a third bigger\), more than the service or the web server in front of it takes/,
         "too large for the web server (413): the sizes and what to do, not nginx's page"],
        [sub { $SVC{start} = sub { {code => 200, error => undef, body => '{"status":"in_progress"}'} } },
         qr/no job id/, "an answer with no job id"],
        [sub { $SVC{polls} = []; $SVC{done} = {status => 'failed', error => 'out of pinned memory'} },
         qr/failed: out of pinned memory/, "a job that failed"],
        [sub { $SVC{polls} = [sub { {code => 404, error => 'HTTP status 404', body => '{"error":{"message":"no 3D generation"}}'} }] },
         qr/the state of the 3D job: no 3D generation/, "a job the service no longer has"],
        [sub { $SVC{content} = sub { {code => 200, error => undef, body => '{"error":"x"}'} } },
         qr/the 3D service sent no binary glTF/, "a download that is not a model"],
        [sub { $SVC{content} = sub { {code => 409, error => 'HTTP status 409', body => 'the 3D generation is failed'} } },
         qr/HTTP status 409/, "a download that is refused"],
    );
    for my $case (@cases) {
        my ($setup, $re, $what) = @$case;
        reset_service();
        $setup->();
        my ($res, $err, $notes) = call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'bad.glb']);
        my $said = $err // '';
        like($said, $re, "an error: $what") or diag(join(' | ', map { $_ // '' } $res, $err, $notes));
        ok(!-e "$ws/bad.glb" && !glob("$ws/.aicli-*"), "  and no file is left");
    }
}

# a job that is not done in AI_3D_TIMEOUT: the watch stops asking and says so; the job goes on in the service
{
    reset_service();
    $SVC{done} = {status => 'in_progress'};
    local $::ORIG_ENV{AI_3D_TIMEOUT} = 0.05;
    local $::ORIG_ENV{AI_3D_POLL} = 0.02;
    my ($res, $err, $notes) = call3d('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'slow.glb']);
    like($err // '', qr/not done after 0\.05 seconds \(AI_3D_TIMEOUT\): it goes on in the service/,
        "a job over AI_3D_TIMEOUT: the job says so, and goes on in the service");
    ok(!-e "$ws/slow.glb", "  and writes nothing");
}

# generate_3d_status: a job's state by its id. In progress: the progress, and its watch from now on; done before its watch: the
# model written; failed; interrupted: resumed by the service; the job's id must be one of the form generate_3d gives
{
    reset_service(); @REQ = ();
    $SVC{polls} = [];
    $SVC{done} = {status => 'in_progress', progress => {stage => 'sparse structure', step => 4, steps => 12}, seconds => 90};
    my ($res, $err) = ai::execute_tool('generate_3d_status', 'GENERATE_3D_STATUS_7f2a', ['3d_11111111111111111111111111111111', 'status.glb']);
    ok(!$err, "the status of a running job") or diag($err);
    like($res // '', qr/\Athe 3D job 3d_11111111111111111111111111111111 is running: sparse structure 4 of 12, 90 s so far; its model goes to status\.glb when it is done\z/,
        "its progress, and where the model goes");
    is(tools::watching_3d(), 1, "the job is watched from now on");
    $SVC{done} = {status => 'completed', seconds => 120, options => {resolution => 512}};
    my $notes;
    @NOTES = ();
    settle();
    is(slurp("$ws/status.glb"), $GLB, "its watch writes the model when it is done");
    like(join("\n", @NOTES), qr/3D job 3d_11111111111111111111111111111111: wrote status\.glb: /, "and says so");
    @tools::CHANGES = ();
}
{
    reset_service(); @REQ = ();
    $SVC{polls} = [];
    $SVC{done} = {status => 'completed', seconds => 800, options => {resolution => 1024, format => 'glb'}};
    my ($res, $err) = ai::execute_tool('generate_3d_status', 'GENERATE_3D_STATUS_7f2a', ['3d_22222222222222222222222222222222']);
    ok(!$err, "the status of a job that is done, with no name") or diag($err);
    like($res // '', qr/\Athe 3D job 3d_22222222222222222222222222222222 is done: its model is being written to 3d_22222222222222222222222222222222\.glb\z/, "its model goes to the job's id with .glb");
    @NOTES = ();
    settle();
    is(slurp("$ws/3d_22222222222222222222222222222222.glb"), $GLB, "and the model is written");
    @tools::CHANGES = ();
    my $asked = scalar @REQ;
    my ($again) = ai::execute_tool('generate_3d_status', 'GENERATE_3D_STATUS_7f2a', ['3d_22222222222222222222222222222222']);
    like($again // '', qr/\Awrote 3d_22222222222222222222222222222222\.glb: /, "asked again, the job's outcome is given, with no request");
    is(scalar(@REQ), $asked, "  and no request went to the service");
    @tools::CHANGES = ();
}
{
    reset_service(); @REQ = ();
    $SVC{polls} = [];
    $SVC{done} = {status => 'failed', error => 'out of memory'};
    my ($res, $err) = ai::execute_tool('generate_3d_status', 'GENERATE_3D_STATUS_7f2a', ['3d_00000000000000000000000000000a0a']);
    ok(!$err, "the status of a failed job") or diag($err);
    like($res // '', qr/\Athe 3D job 3d_00000000000000000000000000000a0a failed: out of memory\z/, "says it failed, and why");
    is(tools::watching_3d(), 0, "and no watch is started for it");
}
{
    reset_service(); @REQ = ();
    $SVC{polls} = [{status => 'interrupted', error => 'the server stopped while it ran'}];
    $SVC{done} = {status => 'completed', seconds => 40, options => {resolution => 512, format => 'glb'}};
    my ($res, $err) = ai::execute_tool('generate_3d_status', 'GENERATE_3D_STATUS_7f2a', ['3d_44444444444444444444444444444444', 'resumed.glb']);
    ok(!$err, "the status of an interrupted job") or diag($err);
    like($res // '', qr/was interrupted \(the server stopped\): it is resumed from its finished stages; its model goes to resumed\.glb/,
        "says it is resumed");
    @NOTES = ();
    settle();
    ok((grep { ($_->{url} // '') =~ m{/3d_44444444444444444444444444444444/resume\z} && ($_->{method} // '') eq 'post' } @REQ), "the service is asked to resume it");
    is(slurp("$ws/resumed.glb"), $GLB, "and its model is written when it is done");
    @tools::CHANGES = ();
}
{
    my ($res, $err) = ai::execute_tool('generate_3d_status', 'GENERATE_3D_STATUS_7f2a', ['not-a-job']);
    like($err // '', qr/no job id: the id generate_3d gave/, "an id that is not a job's id is refused, with no request");
}
# the file a status call wrote is offered (its result names it); a call that is still running names no file
is(tools::offered_file('generate_3d_status', ['3d_11111111111111111111111111111111', 'status.glb'], $ws, "wrote status.glb: 208 bytes of GLB (resolution 512)\n"),
    'status.glb', "the file a status call wrote is offered");
ok(!defined tools::offered_file('generate_3d_status', ['3d_11111111111111111111111111111111', 'status.glb'], $ws, "the 3D job 3d_11111111111111111111111111111111 is running: its model goes to status.glb\n"),
    "a running job offers no file");
is(tools::offered_file('generate_3d', ['vase.png', 'vase-model.glb'], $ws,
    "the 3D job 3d_11111111111111111111111111111111 is running in the service: its model goes to vase-model.glb\n"), undef,
    "the call of generate_3d offers no file either: its model comes when it is written");

# a sub-agent: the tool is a job of the event loop, the same requests and the same file
{
    reset_service(); @REQ = ();
    my ($got, $gerr, $called);
    ai::execute_tool_async('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'agent.glb', '512'],
        sub { ($got, $gerr) = @_; $called = 1 });
    ok(!$called, "a sub-agent's call does not wait: the callback comes from the loop");
    loop::run(sub { $called });
    ok(!$gerr, "the sub-agent's model is made") or diag($gerr);
    like($got // '', qr/\Awrote agent\.glb: /, "its result names the file");
    is(slurp("$ws/agent.glb"), $GLB, "the file is there");
    is(scalar(@REQ), 4, "the same four requests");
    @tools::CHANGES = ();
}

# a stop (ctrl-C) during the start: the job the service just started is cancelled (DELETE, kept on abort)
{
    reset_service(); @REQ = ();
    $SVC{start} = sub { $::ABORT = 1; {code => 200, error => undef, body => $J->encode({id => '3d_000000000000000000000000000000ff', status => 'in_progress'})} };
    my ($res, $err) = ai::execute_tool('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'early.glb']);
    $::ABORT = 0;
    ($res, $err) = TestAI::finish_job($res, $err);
    like($err // '', qr/interrupted \(the 3D job 3d_000000000000000000000000000000ff is cancelled in the service\)/, "a stop during the start: the started job is cancelled");
    my ($del) = grep { ($_->{method} // '') eq 'delete' } @REQ;
    ok($del && $del->{keep_on_abort}, "one DELETE, for the job the start gave, not cut short by the stop");
    ok(!-e "$ws/early.glb", "no model is written");
    @tools::CHANGES = ();
}

# a stop (ctrl-C) after the start: the chat has its answer, and the job goes on in the service (no DELETE); the watch ends with the
# program, and generate_3d_status takes the job up again
{
    reset_service(); @REQ = ();
    $SVC{done} = {status => 'in_progress'};
    my ($res, $err) = ai::execute_tool('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'later.glb']);
    ok(!$err, "the call answered with the job") or diag($err);
    my ($jid) = ($res // '') =~ m/\b(J\d+)\b/;
    $::ABORT = 1;
    settle();
    $::ABORT = 0;
    ok(!(grep { ($_->{method} // '') eq 'delete' } @REQ), "no DELETE: the job goes on in the service");
    like($jobs::JOB{$jid}{text} // '', qr/the watch stops with the program: the job goes on in the service \(generate_3d_status 3d_000000000000000000000000000000ff\)/,
        "the watch says it stopped with the program");
    ok(!-e "$ws/later.glb", "and nothing is written yet");
    is(tools::watching_3d(), 0, "no watch is left");
    $SVC{done} = {status => 'completed', seconds => 10, options => {resolution => 512}};
    @tools::CHANGES = ();
}

# a cancel of the chat's job while its start waits for the service's id (the POST is held): the POST is not stopped (its answer is the
# id), the job the service started is cancelled when the id comes (DELETE), and no watch is started for it
{
    reset_service(); @REQ = (); @HELD = ();
    $HOLD = 1;
    my ($res, $err) = ai::execute_tool('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'held.glb']);
    ok(!$err, "the call answers its job") or diag($err);
    my ($jid) = ($res // '') =~ m/\b(J\d+)\b/;
    is(scalar(@HELD), 1, "the start waits: its POST is held");
    is(jobs::cancel($jid), "job $jid cancelled", "the job is cancelled while its start waits");
    ok(!(grep { ($_->{method} // '') eq 'delete' } @REQ), "no DELETE yet: the service has not given its id");
    $HOLD = 0;
    my $held = shift @HELD;
    $held->{on_done}->({headers => {}, code => 200, error => undef,
        body => $J->encode({id => '3d_000000000000000000000000000000ff', status => 'in_progress'})});
    my ($del) = grep { ($_->{method} // '') eq 'delete' } @REQ;
    ok($del && $del->{url} =~ m{/3d_000000000000000000000000000000ff\z}, "when the id comes, the job the service started is cancelled (DELETE)");
    is(tools::watching_3d(), 0, "and no watch is started for it");
    ok(!-e "$ws/held.glb", "and no model is written");
    @tools::CHANGES = ();
}

done_testing();
