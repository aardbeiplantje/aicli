#!/usr/bin/perl
# the speech model of the mic: the default (AI_ASR_MODEL, else whisper-v3:turbo, what flm serves), the models the
# recognizer lists that transcribe (its /v1/models), the account's choice on the page (kept per account, /settings/speech),
# the speech language (en by default, AI_ASR_LANGUAGE, auto for none; kept in the account's settings, t/176), and the
# model and language a recording is recognized with: the page's queue item, the worker, the recognizer's request.
use strict; use warnings;

use Test::More;
use Cwd ();
use File::Temp ();
use MIME::Base64 ();
use Socket ();
use JSON::XS ();
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::UI = 1;

use ai;
use ui;
use worker;
use TestAI;

my $tmp  = TestAI::setup();
my $root = Cwd::abs_path("$tmp/master");
mkdir $root or die "mkdir: $!";
mkdir "$root/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" or die "mkdir: $!";
$ai::ROOT = $root;
$ui::OUTBOX = [];
$ui::active = undef;
$ui::gate = 'gate-secret';
$::ORIG_ENV{AI_PROJECT_FILE} = '';
delete $::ORIG_ENV{AI_ASR_MODEL}; # the defaults are the ones this test expects
delete $::ORIG_ENV{AI_ASR_LANGUAGE};
delete $::ORIG_ENV{AI_ASR_PROMPT};

my $JSON = JSON::XS->new->utf8->canonical;
my $AAA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
my $BBB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

sub wav_of {
    my ($samples) = @_;
    my $pcm = pack('s<*', @$samples);
    return 'RIFF'.pack('V', 36 + length $pcm).'WAVE'.'fmt '.pack('V', 16)
        .pack('vvVVvv', 1, 1, 16000, 32000, 2, 16).'data'.pack('V', length $pcm).$pcm;
}
my $LOUD = wav_of([map {$_ % 2 ? 8000 : -8000} 1 .. 8000]);

# --- the default and the choice -----------------------------------------------------------
{
    is(ai::asr_model(), 'whisper-v3:turbo', 'no model set: the default is the one flm serves');
    is(ai::asr_model(''), 'whisper-v3:turbo', 'an empty choice is the default');
    is(ai::asr_model('parakeet-v3'), 'parakeet-v3', 'a chosen model is the one asked for');
    {
        local $::ORIG_ENV{AI_ASR_MODEL} = 'env-model';
        is(ai::asr_model(), 'env-model', 'AI_ASR_MODEL names the default');
        is(ai::asr_model('parakeet-v3'), 'parakeet-v3', 'and the page\'s choice comes before it');
    }
    {
        local $::ORIG_ENV{AI_ASR_MODEL} = '';
        is(ai::asr_model(), 'whisper-v3:turbo', 'an empty AI_ASR_MODEL is no model');
    }
    is((ai::asr_parts('parakeet-v3'))[0][1], 'parakeet-v3', 'the request names the chosen model');
    is((ai::asr_parts())[0][1], 'whisper-v3:turbo', 'and the default with none');

    # the language: en by default (with the language left to the recognizer it heard English as Icelandic)
    is(ai::asr_language(), 'en', 'the speech language: en by default');
    is(ai::asr_language('nl'), 'nl', 'a chosen language is the one asked for');
    is(ai::asr_language('auto'), 'auto', 'auto is kept as auto: no language is sent');
    is(ai::asr_language(''), 'en', 'an empty choice is the default');
    is(ai::asr_language('English'), 'en', 'a choice that is not a code is the default');
    {
        local $::ORIG_ENV{AI_ASR_LANGUAGE} = 'de';
        is(ai::asr_language(), 'de', 'AI_ASR_LANGUAGE names the default');
        is(ai::asr_language('nl'), 'nl', 'and the page\'s choice comes before it');
    }
    {
        local $::ORIG_ENV{AI_ASR_LANGUAGE} = '';
        is(ai::asr_language(), 'auto', 'an empty AI_ASR_LANGUAGE is auto: no language is sent');
    }
    {
        local $::ORIG_ENV{AI_ASR_LANGUAGE} = 'English';
        is(ai::asr_language(), 'en', 'an AI_ASR_LANGUAGE that is not a code is the default');
    }
    is_deeply([map {$_->[0]} ai::asr_parts('parakeet-v3')], ['model', 'language'], 'the request: the model, then the language');
    is((ai::asr_parts('parakeet-v3'))[1][1], 'en', '...and the default language');
    is_deeply([map {$_->[0]} ai::asr_parts(undef, 'auto')], ['model'], 'auto: no language field');
    is((ai::asr_parts(undef, 'nl'))[1][1], 'nl', 'a chosen language is named');

    my $f = "$tmp/speech.wav";
    ai::spew($f, "RIFFfake");
    TestAI::setup(AI_ASR_URL => 'http://127.0.0.1:52625/v1/audio/transcriptions');
    TestAI::mock_http(['{"text":"hi"}']);
    ai::transcribe($f, 'parakeet-v3');
    like($TestAI::REQUESTS[0]{data}, qr/name="model"\r\n\r\nparakeet-v3\r\n/, 'transcribe: the chosen model goes to the recognizer');
    TestAI::mock_http(['{"text":"hi"}']);
    ai::transcribe($f);
    like($TestAI::REQUESTS[-1]{data}, qr/name="model"\r\n\r\nwhisper-v3:turbo\r\n/, 'transcribe: with none, the default');
    like($TestAI::REQUESTS[-1]{data}, qr/name="language"\r\n\r\nen\r\n/, 'transcribe: with no language chosen, en is sent');
    TestAI::mock_http(['{"text":"hi"}']);
    ai::transcribe($f, undef, 'nl');
    like($TestAI::REQUESTS[-1]{data}, qr/name="language"\r\n\r\nnl\r\n/, 'transcribe: the chosen language is sent');
    TestAI::mock_http(['{"text":"hi"}']);
    ai::transcribe($f, undef, 'auto');
    unlike($TestAI::REQUESTS[-1]{data}, qr/name="language"/, 'transcribe: auto sends no language field');
}

# --- what is kept per account: beside the settings -----------------------------------------------
{
    ok(!defined ai::speech_of($AAA), 'an account with no choice has none (the default)');
    my ($kept) = ai::speech_set($AAA, 'parakeet-v3');
    is($kept, 'parakeet-v3', 'a choice is kept');
    ok(-f "$ai::BASE_DIR/locale/$AAA.speech.json", 'in the locale dir, beside the account\'s settings');
    is(ai::speech_of($AAA), 'parakeet-v3', 'and read back');
    ok(!defined ai::speech_of($BBB), 'another account is not changed');

    my ($none) = ai::speech_set($AAA, '');
    is($none, '', 'an empty choice takes it back: the default');
    ok(!-e "$ai::BASE_DIR/locale/$AAA.speech.json", 'the file is removed');

    my (undef, $bad) = ai::speech_set($AAA, 'a model <script>');
    like($bad, qr/speech model: letters/, 'a name with marks outside the list: refused');
    my (undef, $long) = ai::speech_set($AAA, 'x' x 121);
    like($long, qr/up to 120/, 'a name longer than 120 characters: refused');
    my (undef, $nofile) = ai::speech_set('../escape', 'x');
    like($nofile, qr/no account/, 'an account name that is not plain: nothing kept');
    ok(!-e "$ai::BASE_DIR/escape.speech.json", 'and no file is written outside the locale dir');

    ai::spew("$ai::BASE_DIR/locale/$AAA.speech.json", $JSON->encode({model => 'two words'})."\n");
    ok(!defined ai::speech_of($AAA), 'a kept name that is not a model name is read as none');
    ai::spew("$ai::BASE_DIR/locale/$AAA.speech.json", "{not json");
    ok(!defined ai::speech_of($AAA), 'a file that is not JSON is read as none');
    ai::speech_set($AAA, '');
}

# --- the recognizer's list: the models that transcribe -------------------------------------------
{
    local $::ORIG_ENV{AI_ASR_URL} = 'http://flm:52625/v1/audio/transcriptions';
    local $::ORIG_ENV{AI_ASR_FILE_URL};
    is(ui::_asr_list_url(), 'http://flm:52625/v1/models', 'the list is at the endpoint\'s /v1/models');
    {
        local $::ORIG_ENV{AI_ASR_URL} = 'http://elsewhere:9/recognize';
        is(ui::_asr_list_url(), undef, 'an endpoint of another path has no list this way');
    }
    {
        local $::ORIG_ENV{AI_ASR_URL};
        is(ui::_asr_list_url(), undef, 'no recognizer: no list');
    }

    ok(ui::_transcribes({id => 'whisper-v3:turbo', kind => 'transcription'}), 'a model of kind transcription transcribes');
    ok(ui::_transcribes({id => 'parakeet', capabilities => ['completion', 'transcription']}), 'or one with the capability');
    ok(!ui::_transcribes({id => 'qwen', kind => 'chat'}), 'a chat model does not');
    ok(!ui::_transcribes({kind => 'transcription'}), 'a model with no id does not');
    ok(!ui::_transcribes('whisper-v3:turbo'), 'an entry that is not an object does not');

    # check_voice asks the endpoint, then its list once the endpoint answers; the list gives the choices
    my @asked;
    local *loop::http = sub { my %a = @_; push @asked, \%a; return };
    local *loop::timer = sub { return };
    ui::check_voice();
    my ($ep) = grep {$_->{url} eq 'http://flm:52625/v1/audio/transcriptions'} @asked;
    ok($ep, 'the endpoint is asked as before');
    $ep->{on_done}->({code => 200, body => ''});
    my ($list) = grep {$_->{url} eq 'http://flm:52625/v1/models'} @asked;
    ok($list, 'and once it answers, its list is asked');
    $list->{on_done}->({code => 200, body => $JSON->encode({object => 'list', data => [
        {id => 'whisper-v3:turbo', kind => 'transcription'},
        {id => 'qwen3-4b', kind => 'chat'},
        {id => 'parakeet-v3', capabilities => ['transcription']},
    ]})});
    is_deeply(\@ui::asr_models, ['whisper-v3:turbo', 'parakeet-v3'], 'the choices are the models that transcribe');

    # a list that does not answer, or is not a list: no choice
    @asked = ();
    ui::check_voice();
    ($ep) = grep {$_->{url} eq 'http://flm:52625/v1/audio/transcriptions'} @asked;
    $ep->{on_done}->({code => 200, body => ''});
    ($list) = grep {$_->{url} eq 'http://flm:52625/v1/models'} @asked;
    $list->{on_done}->({code => 500, body => 'oops'});
    is_deeply(\@ui::asr_models, [], 'a list that does not answer: no choice');

    # the recognizer not there: no choice either
    @ui::asr_models = ('whisper-v3:turbo');
    @asked = ();
    ui::check_voice();
    ($ep) = grep {$_->{url} eq 'http://flm:52625/v1/audio/transcriptions'} @asked;
    TestAI::capture {$ep->{on_done}->({code => 0, error => 'refused'})}; # said on stderr
    is_deeply(\@ui::asr_models, [], 'a recognizer that is not reachable: no choice');
}

# --- the mic is there when one of the recognizers answers -------------------------------------------
# the live streams' endpoint (AI_ASR_URL) and the whole-recording route's (AI_ASR_FILE_URL, else AI_ASR_URL): the page's
# mic is off only when none of them answers (t/100 has the state's words for each case)
{
    my $live = 'http://live:52625/v1/audio/transcriptions';
    my $file = 'http://flm:52625/v1/audio/transcriptions';
    my @asked;
    local *loop::http = sub { my %a = @_; push @asked, \%a; return };
    local *loop::timer = sub { return };
    # check_voice, then each endpoint answers its GET with the code given (0: not reachable); returns the endpoints asked
    my $check = sub {
        my (%code) = @_;
        @asked = ();
        $ui::voice = undef;
        @ui::asr_models = ();
        my @gets;
        # the answers come in the capture too: a message of an endpoint that is not reachable is said there
        my $err = TestAI::capture {
            ui::check_voice();
            @gets = grep {$_->{method} eq 'get' && exists $code{$_->{url}}} @asked;
            $_->{on_done}->({code => $code{$_->{url}}, ($code{$_->{url}} ? () : (error => 'refused'))}) for @gets;
        };
        return ([map {$_->{url}} @gets], $err);
    };

    {
        local $::ORIG_ENV{AI_ASR_URL} = $live;
        local $::ORIG_ENV{AI_ASR_FILE_URL} = $file;
        my ($asked, $err) = $check->($live => 0, $file => 200);
        is_deeply($asked, [$live, $file], 'both endpoints are asked');
        is($ui::voice, 'ok', 'the live streams are down, the whole-recording route answers: the mic is there');
        like($err, qr/endpoint \Q$live\E is not reachable/, 'the endpoint that is down is said on stderr');
        ok((grep {$_->{url} eq 'http://flm:52625/v1/models'} @asked), 'the choices are listed from the whole-recording route');

        ($asked) = $check->($live => 200, $file => 0);
        is($ui::voice, 'ok', 'the live streams answer, the whole-recording route does not: the mic is there');

        ($asked) = $check->($live => 0, $file => 0);
        is($ui::voice, 'unreachable', 'neither answers: the mic is not there');
        is_deeply(\@ui::asr_models, [], 'and no choice of models');

        ($asked) = $check->($live => 200, $file => 200);
        is($ui::voice, 'ok', 'both answer: the mic is there');
    }
    {
        local $::ORIG_ENV{AI_ASR_URL} = $live;
        local $::ORIG_ENV{AI_ASR_FILE_URL};
        my ($asked) = $check->($live => 200);
        is_deeply($asked, [$live], 'without AI_ASR_FILE_URL only the live endpoint is asked');
        is($ui::voice, 'ok', 'and it answering is enough');
        ok((grep {$_->{url} eq 'http://live:52625/v1/models'} @asked), 'the choices are listed from it, as before');
    }
    {
        local $::ORIG_ENV{AI_ASR_URL};
        local $::ORIG_ENV{AI_ASR_FILE_URL} = $file;
        my ($asked) = $check->($file => 200);
        is_deeply($asked, [$file], 'without AI_ASR_URL only the whole-recording route is asked');
        is($ui::voice, 'ok', 'and it answering is enough: the mic works through /voice');
    }
    {
        local $::ORIG_ENV{AI_ASR_URL} = $file;
        local $::ORIG_ENV{AI_ASR_FILE_URL} = $file;
        my ($asked) = $check->($file => 200);
        is_deeply($asked, [$file], 'the same endpoint for both is asked once');
    }
    {
        local $::ORIG_ENV{AI_ASR_URL};
        local $::ORIG_ENV{AI_ASR_FILE_URL};
        my ($asked, $err) = $check->();
        is_deeply($asked, [], 'no recognizer set: nothing is asked');
        is($ui::voice, 'none', 'no recognizer set is none');
        like($err, qr/neither AI_ASR_URL nor AI_ASR_FILE_URL is set/, 'and said on stderr');
    }
}

# --- the page: /settings/speech and the state -----------------------------------------------------
sub call {
    my ($m, $path, $h, $body) = @_;
    socketpair(my $a, my $b, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC()) or die "socketpair: $!";
    $a->blocking(0); $b->blocking(0);
    my $cn = {fh => $a, out => '', req => ''};
    ui::_dispatch($cn, $m, $path, {'x-aicli-gate' => 'gate-secret', %{$h // {}}}, $body // '');
    my $raw = '';
    for (1 .. 50) {
        my $n = sysread($b, my $buf, 65536);
        if (defined $n and $n > 0) { $raw .= $buf; next }
        last if $cn->{closed} or ($raw =~ m/\r\n\r\n/ and defined $n and $n == 0);
        select(undef, undef, undef, 0.01);
    }
    close($a); close($b);
    my ($code) = $raw =~ m{\AHTTP/1\.1 (\d+)};
    my ($json) = $raw =~ m/\r\n\r\n(.*)\z/s;
    return ($code, eval {JSON::XS->new->decode($json // '')} // {});
}
my $aaa = {'x-aicli-account' => $AAA};
my $bbb = {'x-aicli-account' => $BBB};

{
    # TestAI::setup (above) resets the root of the projects: the test's root again
    $ai::ROOT = $root;
    $ui::OUTBOX = [];
    my ($code) = call('POST', '/project/new', $aaa, '{"name":"kappa"}');
    is($code, 200, 'the login has a project, and the page is on its session');

    @ui::asr_models = ('whisper-v3:turbo', 'parakeet-v3');
    my ($s, $d) = call('GET', '/state', $aaa);
    is_deeply($d->{speech}, {default => 'whisper-v3:turbo', chosen => '', choices => ['whisper-v3:turbo', 'parakeet-v3']},
        'the state: the default, no choice yet, the models to choose from');

    ($s, $d) = call('POST', '/settings/speech', $aaa, '{"model":"parakeet-v3"}');
    is($s, 200, 'POST /settings/speech: a model the recognizer lists is 200');
    is($d->{speech}{chosen}, 'parakeet-v3', 'the answer has the choice');
    is(ai::speech_of($AAA), 'parakeet-v3', 'and it is kept for the account');
    ($s, $d) = call('GET', '/state', $aaa);
    is($d->{speech}{chosen}, 'parakeet-v3', 'the state has the choice');

    ($s, $d) = call('POST', '/settings/speech', $aaa, '{"model":"not-listed"}');
    is($s, 400, 'a model the list does not have: 400');
    like($d->{error}, qr/not-listed/, '...and the error names it');
    is(ai::speech_of($AAA), 'parakeet-v3', 'and the choice is not changed by it');

    ($s) = call('POST', '/settings/speech', $aaa, '{"model":["x"]}');
    is($s, 400, 'a model that is not a name: 400');
    ($s) = call('POST', '/settings/speech', $aaa, 'not json');
    is($s, 400, 'not JSON: 400');

    ($s, $d) = call('POST', '/settings/speech', $aaa, '{"model":""}');
    is($s, 200, 'an empty model: 200');
    is($d->{speech}{chosen}, '', 'and it takes the choice back: the default');
    ok(!defined ai::speech_of($AAA), 'nothing kept');

    ($s) = call('GET', '/settings/speech', $aaa);
    is($s, 405, 'GET /settings/speech: 405');

    ($s) = call('POST', '/settings/speech', $bbb, '{"model":"parakeet-v3"}');
    is($s, 409, 'another account has no session of the page: 409, nothing kept for it');
    ok(!defined ai::speech_of($BBB), 'and nothing is kept for it');

    @ui::asr_models = ();
    ($s) = call('POST', '/settings/speech', $aaa, '{"model":"parakeet-v3"}');
    is($s, 400, 'a recognizer that lists no model: no choice, 400');
    ($s, $d) = call('GET', '/state', $aaa);
    is_deeply($d->{speech}{choices}, [], 'and the state offers none');
    is($d->{speech}{default}, 'whisper-v3:turbo', 'the default is still named');
}

# --- a recording carries the choice of its account -----------------------------------------------------
{
    @ui::asr_models = ('whisper-v3:turbo', 'parakeet-v3');
    ai::speech_set($AAA, 'parakeet-v3');
    ai::locale_set($AAA, {speech_language => 'nl'}); # the speech language is in the account's settings
    $ui::OUTBOX = [];
    my ($s) = call('POST', '/voice', {%$aaa, 'content-type' => 'audio/wav'}, $LOUD);
    is($s, 202, 'a recording is queued');
    my (undef, $item) = @{$ui::OUTBOX->[-1]};
    is($item->{asr}, 'parakeet-v3', 'with the speech model of its account');
    is($item->{lang}, 'nl', 'and its language');
    ai::locale_set($AAA, {speech_language => 'auto'});
    ($s) = call('POST', '/voice', {%$aaa, 'content-type' => 'audio/wav'}, $LOUD);
    (undef, $item) = @{$ui::OUTBOX->[-1]};
    is($item->{lang}, 'auto', 'auto is the account\'s language too: the recording goes with it, and no language is sent');
    ai::locale_set($AAA, {});

    ai::speech_set($AAA, '');
    ($s) = call('POST', '/voice', {%$aaa, 'content-type' => 'audio/wav'}, $LOUD);
    (undef, $item) = @{$ui::OUTBOX->[-1]};
    ok(!defined $item->{asr}, 'with none chosen, no model: the default');
    $ui::OUTBOX = [];
}

# --- the worker: the model goes with the recording to the recognizer ----------------------------------
{
    no warnings 'redefine';
    local $ai::AI_SESSION_DIR = File::Temp::tempdir(CLEANUP => 1);
    local $ai::EVENT_SINK = sub {};
    my @asked;
    local *ai::transcribe = sub { push @asked, [@_]; 'words' };
    local $::LOOP = 1;

    worker::_message({audio => MIME::Base64::encode_base64($LOUD, ''), asr => 'parakeet-v3', lang => 'nl'});
    is($ui::queue[-1]{asr}, 'parakeet-v3', 'the worker queues the recording with its model');
    is($ui::queue[-1]{lang}, 'nl', '...and its language');
    @ui::queue = ({audio => $LOUD, asr => 'parakeet-v3', lang => 'nl'}, {audio => $LOUD});
    my $input = ui::input();
    is($input->(), 'words', 'the recording comes out as its text');
    is($asked[0][1], 'parakeet-v3', 'recognized with the chosen model');
    is($asked[0][2], 'nl', 'and the chosen language');
    is($input->(), 'words', 'the next one too');
    is($asked[1][1], undef, 'and one with no model is recognized with the default');
    is($asked[1][2], undef, 'and with no language, the default');
    @ui::queue = ();
}

done_testing();
