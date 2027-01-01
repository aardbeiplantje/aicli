#!/usr/bin/perl
# the ocr tool: the text of a picture of the workspace, read by the OCR model of the server (a job of its service) or by
# tesseract. A stand-in program checks the
# arguments and writes the text to the file tesseract writes (base.txt); the real tesseract is used when it is
# installed. A tool whose program is not on the PATH is not offered; the temp file is removed.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use JSON::XS ();
use MIME::Base64 ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use ui;
use TestAI;

my $bin = File::Temp::tempdir(CLEANUP => 1);
my $stub = <<'SH';
#!/bin/sh
printf '%s\n' "$@" > "__BIN__/tesseract.args"
# the orientation (--psm 0, to stdout) of the model's picture: what ori.mode says; upright unless it says otherwise
if [ "$2" = stdout ]; then
  case "$(cat "__BIN__/ori.mode" 2>/dev/null)" in
    rot90) printf 'Page number: 0\nOrientation in degrees: 90\nRotate: 90\nOrientation confidence: 15.30\n' ;;
    rot90err) printf 'Rotate: 90\nOrientation confidence: 12.00\n' >&2 ;;
    lowconf) printf 'Rotate: 90\nOrientation confidence: 1.20\n' ;;
    fail) echo 'Too few characters. Skipping this page' >&2; exit 1 ;;
    *) printf 'Rotate: 0\nOrientation confidence: 9.00\n' ;;
  esac
  exit 0
fi
mode=$(cat "__BIN__/ocr.mode" 2>/dev/null)
case "$mode" in
  empty) : > "$2.txt"; exit 0 ;;
  fail) echo "Failed loading language 'xyz'" >&2; exit 1 ;;
  *) printf 'Hello OCR\nsecond line\n' > "$2.txt"; exit 0 ;;
esac
SH
$stub =~ s/__BIN__/$bin/g;
open(my $sh, '>', "$bin/tesseract") or die $!;
print {$sh} $stub;
close($sh);
chmod 0755, "$bin/tesseract";
sub mode_of { my ($m) = @_; open(my $fh, '>', "$bin/ocr.mode") or die $!; print {$fh} $m; close($fh) }
sub args_of { open(my $fh, '<', "$bin/tesseract.args") or die $!; my @a = map {chomp; $_} <$fh>; close($fh); return @a }
sub leftovers { my @l = glob(ai::tmpdir()."/aicli-ocr-*"); return scalar(@l) }
sub put { my ($f, $d) = @_; open(my $h, '>:raw', $f) or die "$f: $!"; print {$h} $d; close $h; return }
sub slurp { my ($f) = @_; open(my $h, '<:raw', $f) or die "$f: $!"; local $/; my $d = <$h>; close $h; return $d }
# the parts of an OCR result: the picture, the engine, the text (ocr_split), and the workspace name of its file ("" for none)
sub parts { my @p = tools::ocr_split($_[0]); return join('|', map {defined $_ ? $_ : 'undef'} @p) }
sub file_of { my ($r) = @_; my ($f) = $r =~ m/\n\[aicli file\] ([^\n]+)\n/; return defined $f ? $f : '' }

my $tmp = TestAI::setup(PATH => "$bin:$ENV{PATH}", AI_SANDBOX_WRITE => $bin); # the stand-in logs there
my $ws = "$tmp/work";
mkdir $ws or die "work: $!";
ai::set_workspace($ws);
chdir($ws) or die "chdir: $!";
put("$ws/scan.png", "\x89PNG\r\n\x1a\n" . ("x" x 20));
put("$ws/notes.png", "plain text, not a picture\n");

ok(tools::available('ocr'), "the ocr tool is offered where tesseract is installed");

# the text of the picture, the defaults: English, page mode 3
mode_of('text');
{
    my $r = tools::ocr_b8e4(["scan.png"]);
    is(parts($r), "scan.png|eng|Hello OCR\nsecond line", "ocr: the text of the picture, with its language");
    is(file_of($r), "scan.txt", "ocr: the text is saved beside the picture, as scan.txt");
    is(slurp("$ws/scan.txt"), "Hello OCR\nsecond line\n", "ocr: the file has the text (UTF-8, a final newline)");
    my @a = args_of();
    like($a[0], qr{scan\.png\z}, "ocr: the picture, named in the workspace");
    like($a[1], qr{/aicli-ocr-\d+-\d+\z}, "ocr: the output base is a temp file");
    is(join(' ', @a[2 .. $#a]), "-l eng --psm 3", "ocr: English and page mode 3 by default");
    is(leftovers(), 0, "ocr: the temp file is removed");
}

# the language and the page mode as asked; several languages joined
{
    tools::ocr_b8e4(["scan.png", "nld", "6"]);
    is(join(' ', (args_of())[2 .. 5]), "-l nld --psm 6", "ocr: a language and a page mode as asked");
    tools::ocr_b8e4(["scan.png", "eng+nld", ""]);
    is(join(' ', (args_of())[2 .. 5]), "-l eng+nld --psm 3", "ocr: several languages joined with +");
}

# no text found is said, not an empty answer
mode_of('empty');
{
    eval {tools::ocr_b8e4(["scan.png"])};
    like($@, qr/no text found in scan\.png/, "ocr: a picture with no text is said");
    is(leftovers(), 0, "ocr: and its temp file is removed");
}

# a failure of the program is an error with what it said
mode_of('fail');
{
    eval {tools::ocr_b8e4(["scan.png", "xyz"])};
    like($@, qr/Failed loading language 'xyz'/, "ocr: a failure of the program is an error with its output");
    is(leftovers(), 0, "ocr: and no temp file is left");
}

# refusals, nothing is read
mode_of('text');
{
    eval {tools::ocr_b8e4(["scan.png", "eng;rm"])};
    like($@, qr/the language is a name such as eng/, "refused: a language that is not a name");
    eval {tools::ocr_b8e4(["scan.png", "eng", "14"])};
    like($@, qr/from 0 to 13/, "refused: a page mode above 13");
    eval {tools::ocr_b8e4(["scan.png", "eng", "x"])};
    like($@, qr/from 0 to 13/, "refused: a page mode that is not a number");
    eval {tools::ocr_b8e4(["notes.png"])};
    like($@, qr/not a picture tesseract reads/, "refused: a file that is not a picture");
    eval {tools::ocr_b8e4(["missing.png"])};
    like($@, qr/not a file/, "refused: no such file");
    eval {tools::ocr_b8e4(["../outside.png"])};
    like($@, qr/outside of the workspace|not a file/, "refused: a path out of the workspace");
    eval {tools::ocr_b8e4([""])};
    like($@, qr/no picture to read/, "refused: no picture named");
}

# the OCR model: a job of the service (POST /v1/ocr/jobs), followed until its text is there. loop::http is a stand-in: the job's
# POST answers its id, its state is asked in turn (@STATES, then completed), its content is the JSON text ($CONTENT).
{
    local $::ORIG_ENV{AI_OCR_POLL} = 0.01;   # the job's state is asked again at once (a timer)
    local $::ORIG_ENV{AI_OCR} = 1;           # the model is offered (no list needed)
    local $::ORIG_ENV{AI_OCR_URL} = 'http://ocr.test:8000/rocm/';
    local $::ORIG_ENV{AI_IMAGE_URL} = '';
    my $J = JSON::XS->new->canonical(1)->utf8;
    my $PNG = "\x89PNG\r\n\x1a\n" . ("x" x 20);   # the scan.png of the tests above
    my (@REQ, $REPLY, @STATES, $CONTENT);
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
    my $reply_job = sub {
        my ($r) = @_;
        return {code => 202, error => undef, headers => {}, body => $J->encode({object => 'ocr.job', id => 'ocr_1_1', status => 'queued'})}
            if $r->{method} eq 'post';
        return {code => 200, error => undef, headers => {}, body => $CONTENT} if $r->{url} =~ m{/content\z};
        my $s = @STATES > 1 ? shift @STATES : ($STATES[0] // {status => 'completed'});
        return {code => 200, error => undef, headers => {}, body => $J->encode({id => 'ocr_1_1', %$s})};
    };
    $REPLY = $reply_job;
    my $content = sub { $J->encode({object => 'ocr', model => 'nanonets-ocr2-3b', created => 1, text => $_[0]}) };
    $CONTENT = $content->("Hello OCR\nsecond line\n");
    @STATES = ();

    # a text the service cut off says so in its last line (on the page and in the file), a whole one and an older service's do not
    {
        my %has = (length => qr/\n\n\[The text is cut off here: the model's limit for one picture is reached\. [^\n]+\]\z/,
                   repeat => qr/\n\n\[The text is cut off here: the model began to repeat itself\. [^\n]+\]\z/);
        for my $f ('length', 'repeat', 'stop', undef) {
            $CONTENT = $J->encode({object => 'ocr', text => "Hello OCR\n", defined $f ? (finish_reason => $f) : ()});
            my $r = tools::ocr_b8e4(["scan.png", "", "", "model"]);
            my $text = (tools::ocr_split($r))[2];
            if (my $re = $has{$f // ''}) {
                like($text, $re, "finish_reason $f: the text says it is cut off");
                like(slurp("$ws/".file_of($r)), qr/\AHello OCR\n\n\[The text is cut off here: /, "$f: and so does the file");
            } else {
                is($text, 'Hello OCR', 'finish_reason '.($f // 'none').': the text as it is');
            }
        }
        $CONTENT = $content->("Hello OCR\nsecond line\n");
    }

    # the request: the picture as PNG, the model, 2048 tokens and the prompt; the job's URL, then its content's
    {
        @REQ = ();
        my $r = tools::ocr_b8e4(["scan.png", "", "", "model", "only the table"]);
        is(parts($r), "scan.png|nanonets-ocr2-3b|Hello OCR\nsecond line", "model: the text of the picture, with the model's id");
        my ($post) = grep { $_->{method} eq 'post' } @REQ;
        is($post->{url}, 'http://ocr.test:8000/rocm/v1/ocr/jobs', "model: the job is started on the jobs path");
        is_deeply($J->decode($post->{data}),
            {model => 'nanonets-ocr2-3b', image => MIME::Base64::encode_base64($PNG, ''), prompt => 'only the table'},
            "model: the request: the model, the PNG, 2048 tokens and the prompt");
        is($REQ[-1]{url}, 'http://ocr.test:8000/rocm/v1/ocr/jobs/ocr_1_1/content', "model: then the content of the job is fetched");
    }

    # the default engine: the model when the server lists one with the capability ocr (else Tesseract)
    {
        delete local $::ORIG_ENV{AI_OCR};
        local $ai::AI_ENDPOINT_URL = '';
        local $ai::AI_PROVIDER = 'testprov';
        local %ai::MODEL_CAPS = ("testprov/chat-1" => ['completion'], "testprov/ocr-2" => ['ocr']);
        local @ai::MODELS = ('chat-1', 'ocr-2');
        @REQ = ();
        my $r = tools::ocr_b8e4(["scan.png"]);
        like($r, qr/\Atext of scan.png \(ocr-2\):/, "default engine: the model the server lists with the capability ocr");
        is(scalar(grep { $_->{method} eq 'post' } @REQ), 1, "default engine: the job is asked of the service");
        ok(tools::available('ocr'), "default engine: ocr is offered by the list alone");
    }
    {
        delete local $::ORIG_ENV{AI_OCR};
        local $ai::AI_ENDPOINT_URL = '';
        local $ai::AI_PROVIDER = 'testprov';
        local %ai::MODEL_CAPS = ("testprov/chat-1" => ['completion']);
        local @ai::MODELS = ('chat-1');
        @REQ = ();
        mode_of('text');
        my $r = tools::ocr_b8e4(["scan.png"]);
        is(parts($r), "scan.png|eng|Hello OCR\nsecond line", "default engine: no OCR model listed: Tesseract");
        is(scalar(@REQ), 0, "default engine: nothing is asked of the model service");
    }

    # the base address: AI_IMAGE_URL when AI_OCR_URL is unset or empty; AI_OCR_URL wins when it is set
    {
        local $::ORIG_ENV{AI_OCR_URL} = '';
        local $::ORIG_ENV{AI_IMAGE_URL} = 'http://img.test:8000/rocm/';
        @REQ = ();
        tools::ocr_b8e4(["scan.png", "", "", "model"]);
        is($REQ[0]{url}, 'http://img.test:8000/rocm/v1/ocr/jobs', "address: AI_IMAGE_URL when AI_OCR_URL is empty");
    }
    {
        local $::ORIG_ENV{AI_IMAGE_URL} = 'http://img.test:8000/rocm/';
        @REQ = ();
        tools::ocr_b8e4(["scan.png", "", "", "model"]);
        is($REQ[0]{url}, 'http://ocr.test:8000/rocm/v1/ocr/jobs', "address: AI_OCR_URL wins over AI_IMAGE_URL");
    }

    # the engine as asked: tesseract forces the program (no request); the engine words are forgiving; a bad one is refused
    {
        mode_of('text');
        @REQ = ();
        my $r = tools::ocr_b8e4(["scan.png", "eng", "3", "tesseract"]);
        is(parts($r), "scan.png|eng|Hello OCR\nsecond line", "engine tesseract: the program reads the picture, though the model is there");
        is(scalar(@REQ), 0, "engine tesseract: nothing is asked of the model service");
        mode_of('text');
        $r = tools::ocr_b8e4(["scan.png", "", "", "none"]);
        like($r, qr/\Atext of scan.png \(nanonets-ocr2-3b\):/, "engine 'none' counts as empty: the model");
        eval {tools::ocr_b8e4(["scan.png", "", "", "gpu"])};
        like($@, qr/the OCR model 'gpu' is not on the server/, "engine: a word that is no engine and no model is refused");
    }

    # an engine that is not available is said, with the other one named
    {
        local $::ORIG_ENV{AI_OCR} = 0;
        my $asked = scalar @REQ;
        eval {tools::ocr_b8e4(["scan.png", "", "", "model"])};
        like($@, qr/the OCR model is not available here.*use engine tesseract/, "engine model with AI_OCR 0: said, tesseract named");
        is(scalar(@REQ), $asked, "and nothing is asked of the model service");
    }
    {
        local $::ORIG_ENV{AI_OCR_URL} = '';
        local $::ORIG_ENV{AI_IMAGE_URL} = '';
        eval {tools::ocr_b8e4(["scan.png", "", "", "model"])};
        like($@, qr/the OCR model is not available here/, "engine model with no address: said");
    }
    {
        local $::ORIG_ENV{PATH} = File::Temp::tempdir(CLEANUP => 1);
        ok(tools::available('ocr'), "no tesseract, but the model: ocr is still offered");
        my ($res, $err) = TestAI::finish_job(ai::execute_tool('ocr', 'OCR_b8e4', ['scan.png', '', '', 'model']));
        ok(!$err, "no tesseract: the model reads") or diag($err);
        eval {tools::ocr_b8e4(["scan.png", "", "", "tesseract"])};
        like($@, qr/tesseract is not installed.*use engine model/, "no tesseract: engine tesseract is said, the model named");
    }

    # the prompt: passed to the model, at most 1000 characters; language and mode are ignored by the model
    {
        @REQ = ();
        my $r = tools::ocr_b8e4(["scan.png", "deu", "6", "model", "read the total"]);
        like($r, qr/\Atext of scan.png \(nanonets-ocr2-3b\):/, "language and mode asked: the model reads anyway");
        my $body = $J->decode((grep { $_->{method} eq 'post' } @REQ)[0]{data});
        is($body->{prompt}, 'read the total', "prompt: passed to the model");
        ok(!exists $body->{language} && !exists $body->{mode}, "language and mode: not sent, not refused");
        eval {tools::ocr_b8e4(["scan.png", "", "", "model", "x" x 1001])};
        like($@, qr/at most 1000 characters/, "prompt: over 1000 characters is refused");
    }

    # the job is a job of the chat only with the model: its progress note reads "reading" while it runs
    {
        ok(tools::_ocr_is_job(['scan.png', '', '', 'model']), "the model's read is a job");
        ok(!tools::_ocr_is_job(['scan.png', '', '', 'tesseract']), "tesseract's read is not");
        my ($res, $err) = TestAI::finish_job(ai::execute_tool('ocr', 'OCR_b8e4', ['scan.png', '', '', 'model']));
        ok(!$err, "a job of the chat reads the picture") or diag($err);
        like($res // '', qr/text of scan.png/, "and its text comes");
        mode_of('text');
        my ($res2) = ai::execute_tool('ocr', 'OCR_b8e4', ['scan.png', '', '', 'tesseract']);
        like($res2 // '', qr/text of scan.png \(eng\)/, "tesseract's text comes at once, not as a job");
    }
    {
        @REQ = ();
        @STATES = ({status => 'queued'}, {status => 'in_progress'}, {status => 'completed'});
        my @notes;
        local $tools::ASYNC = 1;
        my $job = tools::ocr_b8e4(["scan.png", "", "", "model"]);
        my ($over, @r);
        $job->{start}->(sub { @r = @_; $over = 1 }, sub { push @notes, [@_] });
        loop::run(sub { $over });
        my @texts = map { $_->[1] } grep { $_->[0] eq 'progress' } @notes;
        is_deeply(\@texts, ['queued', 'reading'], "the note: queued, then reading while the job is in progress");
        like(eval { $job->{finish}->(@r) } // $@, qr/text of scan.png/, "the job's finish gives the text");
        @STATES = ();
    }

    # the answer: a 429 says the service is busy; a failed job says why, and the hint to read with tesseract
    {
        my $saved = $REPLY;
        $REPLY = sub { {code => 429, error => 'HTTP 429', headers => {}, body => $J->encode({error => {message => '2 jobs are open'}})} };
        eval {tools::ocr_b8e4(["scan.png", "", "", "model"])};
        like($@, qr/busy with other pictures: try again.*2 jobs are open/, "a picture refused as busy says so");
        $REPLY = $saved;
    }
    {
        @STATES = ({status => 'failed', error => 'the decoder stopped'});
        eval {tools::ocr_b8e4(["scan.png", "", "", "model"])};
        like($@, qr/failed: the decoder stopped \(call ocr again with engine tesseract/, "a failed job says its reason and the tesseract hint");
        @STATES = ();
    }
    {
        my $saved = $CONTENT;
        $CONTENT = $content->("  \n\t");
        eval {tools::ocr_b8e4(["scan.png", "", "", "model"])};
        like($@, qr/no text found in scan\.png/, "a picture with no text is said");
        $CONTENT = $content->("caf\x{e9} \x{20ac} \x{65e5}\x{672c}\n");
        my $r = tools::ocr_b8e4(["scan.png", "", "", "model"]);
        my $want = "scan.png|nanonets-ocr2-3b|caf\x{e9} \x{20ac} \x{65e5}\x{672c}";
        utf8::encode($want);
        is(parts($r), $want, "non-ASCII text (é, €, 日本) comes as its bytes");
        my $f = file_of($r);
        my $want_file = "caf\x{e9} \x{20ac} \x{65e5}\x{672c}\n";
        utf8::encode($want_file);
        is(slurp("$ws/$f"), $want_file, "non-ASCII: the saved file has the same UTF-8 bytes, and a final newline");
        $CONTENT = $saved;
    }

    # GIF, BMP, TIFF and WebP are converted to PNG (the first frame) for the model: with ImageMagick only
    SKIP: {
        my $magick = tools::_magick();
        skip "ImageMagick is not installed here: the picture is not converted", 2 unless $magick;
        system($magick, '-size', '4x4', 'xc:red', "$ws/shape.gif") == 0 or die "shape.gif: no picture made";
        @REQ = ();
        my $r = tools::ocr_b8e4(["shape.gif", "", "", "model"]);
        like($r, qr/\Atext of shape\.gif/, "a GIF is read by the model");
        my ($post) = grep { $_->{method} eq 'post' } @REQ;
        my $image = MIME::Base64::decode_base64($J->decode($post->{data})->{image});
        is(substr($image, 0, 8), "\x89PNG\r\n\x1a\n", "the GIF goes to the model as PNG");
    }

    # a file that is not a picture, and a cancelled job: the DELETE goes to the service
    {
        eval {tools::ocr_b8e4(["notes.png", "", "", "model"])};
        like($@, qr/not a picture the OCR model reads here/, "not a picture: the model says so");
    }
    {
        @REQ = ();
        @STATES = ({status => 'in_progress'});   # stays in progress: the job is cancelled while it runs
        local $tools::ASYNC = 1;
        my $job = tools::ocr_b8e4(["scan.png", "", "", "model"]);
        $job->{start}->(sub {}, sub {});
        $job->{cancel}->();
        my ($del) = grep { $_->{method} eq 'delete' } @REQ;
        ok($del, "cancel: the job is cancelled in the service (DELETE)") or diag("no DELETE sent");
        is($del->{url} // '', 'http://ocr.test:8000/rocm/v1/ocr/jobs/ocr_1_1', "cancel: the DELETE is for the job's URL");
        @STATES = ();
    }

    # the upright check (tools::_ocr_turn): tesseract's orientation (the stand-in: ori.mode) turns a copy of the picture for the
    # model; the workspace's file is never changed, the copy is removed, and the note says the turn. A doubt, a failure, a missing
    # program or an upright page: the picture goes as it is, with no error
    SKIP: {
        my $magick = tools::_magick();
        skip "ImageMagick is not installed here: the picture is not turned", 11 unless $magick;
        system($magick, '-size', '8x4', 'xc:red', "$ws/wide.png") == 0 or die "wide.png: no picture made";
        my $orig = slurp("$ws/wide.png");
        my $posted = sub { my ($post) = grep { $_->{method} eq 'post' } @REQ; MIME::Base64::decode_base64($J->decode($post->{data})->{image}) };
        my $left = sub { scalar(glob(ai::tmpdir()."/aicli-ocr-upright-*")) };
        my $r;
        put("$bin/ori.mode", 'rot90');
        @REQ = ();
        $r = tools::ocr_b8e4(["wide.png", "", "", "model"]);
        my $png = $posted->();
        is(join(' x ', unpack('NN', substr($png, 16, 8))), "4 x 8", "turned: the model gets the picture turned 90 degrees (8 x 4 becomes 4 x 8)");
        like($r, qr/The picture was turned 90 degrees to read it upright\. /, "turned: the result's note for the model says so");
        is(slurp("$ws/wide.png"), $orig, "turned: the workspace's picture is not changed");
        is($left->(), 0, "turned: the turned copy is removed");
        put("$bin/ori.mode", 'rot90err');
        @REQ = ();
        $r = tools::ocr_b8e4(["wide.png", "", "", "model"]);
        like($r, qr/turned 90 degrees/, "the orientation is read from stderr too");
        put("$bin/ori.mode", 'rot0');
        @REQ = ();
        $r = tools::ocr_b8e4(["wide.png", "", "", "model"]);
        is($posted->(), $orig, "upright (Rotate 0): the picture goes as it is");
        unlike($r, qr/turned/, "upright: no note of a turn");
        put("$bin/ori.mode", 'lowconf');
        @REQ = ();
        $r = tools::ocr_b8e4(["wide.png", "", "", "model"]);
        is($posted->(), $orig, "a low confidence (1.2): the picture goes as it is");
        unlike($r, qr/turned/, "and no note of a turn");
        put("$bin/ori.mode", 'fail');
        @REQ = ();
        $r = eval {tools::ocr_b8e4(["wide.png", "", "", "model"])};
        ok(!$@ && defined $r, "a failure of the orientation (too few characters): no error, the picture is read") or diag($@);
        is($posted->(), $orig, "and the picture goes as it is");
        is($left->(), 0, "no copy is left after a failure");
        {
            local $::ORIG_ENV{PATH} = File::Temp::tempdir(CLEANUP => 1);
            @REQ = ();
            $r = eval {tools::ocr_b8e4(["wide.png", "", "", "model"])};
            ok(!$@ && defined $r, "no tesseract: the picture is read as it is") or diag($@);
            is($posted->(), $orig, "no tesseract: the picture goes as it is");
        }
        put("$bin/ori.mode", 'rot0');
    }
}

# the saved text: beside its picture (also in a folder), a taken name goes to the next free one and the earlier file stays, a write
# that fails keeps the text in the result and says why, and the note for the model is last and not part of the text
mode_of('text');
{
    mkdir "$ws/pages" or die "pages: $!";
    put("$ws/pages/p1.png", "\x89PNG\r\n\x1a\n" . ("x" x 20));
    my $r = tools::ocr_b8e4(["pages/p1.png"]);
    is(file_of($r), "pages/p1.txt", "saved beside the picture: in its folder, with the picture's name");
    is(slurp("$ws/pages/p1.txt"), "Hello OCR\nsecond line\n", "the folder's file has the text");
}
{
    my $before = slurp("$ws/scan.txt");
    my $changes = scalar(@tools::CHANGES);
    my $r = tools::ocr_b8e4(["scan.png"]);
    my $f = file_of($r);
    like($f, qr/\Ascan-\d+\.txt\z/, "a name taken: the next free one (scan-N.txt)");
    is(scalar(@tools::CHANGES), $changes, "the saved text is no change for the diff (the page shows its block)");
    is(slurp("$ws/scan.txt"), $before, "and the earlier file is not replaced");
}
{
    my $r = tools::ocr_b8e4(["scan.png"]);
    like($r, qr/\n\(The user sees this whole text in the chat already, and it is saved as scan-\d+\.txt\. Do not write it out again: say in a sentence that it is read, or answer what the user asked about it\.\)\z/,
        "the note for the model is the last line, and says the text is saved");
    my @p = tools::ocr_split($r);
    is($p[2], "Hello OCR\nsecond line", "the note is not part of the text");
    unlike($p[2], qr/The user sees/, "and the file line is not part of it either");
}
{
    put("$ws/fail.png", "\x89PNG\r\n\x1a\n" . ("x" x 20));
    no warnings 'redefine';
    local *tools::_write_whole = sub { die "cannot write fail.txt: No space left on device\n" };
    my $r = tools::ocr_b8e4(["fail.png"]);
    is(parts($r), "fail.png|eng|Hello OCR\nsecond line", "a write that fails: the text is still in the result");
    is(file_of($r), "", "and no file line is given for it");
    like($r, qr/\(The user sees this whole text in the chat already\. It is not saved as a file: cannot write fail\.txt: No space left on device\. /,
        "and the note says why it is not saved");
    ok(!-e "$ws/fail.txt", "no file is left behind");
}

# a job's OCR text, as the page's block: the text of an OCR result, without the file line and the note; other tools have none
{
    my $r = "text of scan.png (nanonets-ocr2-3b):\nHello OCR\n[aicli file] scan.txt\n(The user sees this whole text in the chat already, and it is saved as scan.txt. Do not write it out again: say in a sentence that it is read, or answer what the user asked about it.)";
    my $b = tools::ocr_block('ocr', $r);
    is_deeply($b, {name => 'scan.png', engine => 'nanonets-ocr2-3b', text => "Hello OCR"}, "the block of an OCR result: its name, engine and text");
    ok(!tools::ocr_block('bash', $r), "a block is only for the ocr tool");
    ok(!tools::ocr_block('ocr', "text of scan.png (eng):\nno note here"), "a text without the note is not an OCR result");
    ok(!tools::ocr_block('ocr', "job J1 started (ocr)"), "a job's start is no block");
}

# without the program the tool is not offered
{
    local $::ORIG_ENV{PATH} = File::Temp::tempdir(CLEANUP => 1);
    ok(!tools::available('ocr'), "no tesseract on the PATH: ocr is not offered");
}

# the real program, when it is installed: its text of a picture with text (no picture with text is made here)
SKIP: {
    local $::ORIG_ENV{PATH} = "/usr/bin:/bin";
    tools::_program('tesseract') or skip "tesseract is not installed here (the tesseract-ocr package)", 1;
    skip "no picture with text to read in the tests (a real run needs one)", 1;
}

chdir("/") or die "chdir: $!";
# which model reads: the account's choice when the server lists it, else AI_OCR_MODEL, else the first listed
{
    no warnings 'redefine';
    local *ai::models_fresh = sub {};
    local $ai::AI_PROVIDER = 'testprov';
    local @ai::MODELS = qw(chat-1 ocr-a ocr-b);
    local %ai::MODEL_CAPS = ('testprov/chat-1' => ['tools'], 'testprov/ocr-a' => ['ocr'], 'testprov/ocr-b' => ['ocr'], 'other/ocr-c' => ['ocr']);
    my %set;
    local *ai::account_settings = sub { \%set };
    is_deeply([ai::ocr_models()], [qw(ocr-a ocr-b)], "the OCR models of the chat's server, in its order");
    is(tools::_ocr_model_id(), 'ocr-a', 'no choice: the first one');
    local $::ORIG_ENV{AI_OCR_MODEL} = 'ocr-b';
    is(tools::_ocr_model_id(), 'ocr-b', 'AI_OCR_MODEL');
    $set{ocr_model} = 'ocr-a';
    is(tools::_ocr_model_id(), 'ocr-a', "the account's choice wins over it");
    $set{ocr_model} = 'chat-1';
    is(tools::_ocr_model_id(), 'ocr-a', 'a choice that is no OCR model of the server: the first one');
    is(tools::_ocr_model_named($_), 'ocr-b', "the model '$_'") for 'ocr-b', 'OCR B', 'b';
    ok(!eval {tools::_ocr_model_named('ocr'); 1}, 'a name of two models');
    like($@, qr/is not one model: ocr-a, ocr-b/, '  the error names them');
    ok(!eval {tools::_ocr_model_named('zzz'); 1}, 'an unknown name');
    like($@, qr/not on the server: ocr-a, ocr-b/, '  the error names the choices');
    is(join('|', tools::_ocr_named(@$_[0, 1])), $_->[2], "engine '$_->[0]', model '$_->[1]': $_->[2]")
        for ['', '', '|'], ['', 'surya', 'model|surya'], ['surya', '', 'model|surya'], ['tesseract', '', 'tesseract|'], ['', 'tesseract', 'tesseract|'],
            ['model', 'none', 'model|'], ['tesseract', 'surya', 'model|surya'], ['auto', '/', '|'];
    @ai::MODELS = ();
    is(tools::_ocr_model_id(), 'nanonets-ocr2-3b', 'no list: the known name');
    local @ai::ALL_MODELS = (['other', 'ocr-c'], ['testprov', 'chat-1'], ['testprov', 'ocr-b']);
    is_deeply(ui::_models_data()->{ocr}, ['ocr-b'], "the page's list has the OCR models of the chat's server");

}

# a message with a picture: the ocr tool and the note that says when to use it, only when the OCR model reads
{
    local $ai::TURN_PICTURES = 1;
    local $::ORIG_ENV{AI_OCR_URL} = 'http://ocr.test';
    local $::ORIG_ENV{AI_TOOL_CALLS} = 'native';
    local $::ORIG_ENV{AI_OCR} = 1;
    my @msgs = ({role => 'user', content => 'write this out', images => [map {+{path => "uploads/$_.png", mime => 'image/png', data => 'eA=='}} qw(a b)]});
    my $has = sub { my %n = map {($_->{function}{name} => 1)} @{provider::req(@msgs)->{tools}}; return join ',', grep {$n{$_}} qw(convert image ocr) };
    my $note = sub { return ai::picture_note_msgs(\@msgs)->[0]{content} };
    is($has->(), 'ocr', 'a picture turn with the OCR model: the ocr tool is there, image and convert are not');
    like($note->(), qr{call the ocr tool first, once for each picture, with input uploads/a\.png and uploads/b\.png, and with question}, 'the note names the tool and the pictures');
    is($msgs[0]{content}, 'write this out', 'the stored message is not changed');
    local $::ORIG_ENV{AI_OCR} = 0;
    is($has->(), '', 'tesseract only: a picture turn has no ocr tool');
    unlike($note->(), qr/ocr/, 'and the note does not name it');
}

done_testing();
