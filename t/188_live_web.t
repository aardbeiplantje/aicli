#!/usr/bin/perl
# the live mic of the web page (ui.pm's /voice/live WebSocket): a socket per recording. The page's audio goes in as binary messages,
# the words come back as they are committed, the end is a text message, and the done message closes the socket. The refusals (no
# token, no origin of the page, no recognizer, a server with no live streams, an odd length, too long, after the end), the idle
# close, and a socket that is closed before its end (its stream is closed on the speech server). The speech server is a fake with
# live streams (t/lib/FakeStreams.pm, the live option): a word for each piece.
use strict; use warnings;

use Test::More;
use FindBin;
use Socket ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$SIG{PIPE} = 'IGNORE'; # an answer to a reader that has gone is not a signal of the test

use ai;
use ui;
use TestAI;
use FakeStreams;
use WSSocket qw(client_frame conn drain pump socket_of pull_socket msgs_of wait_msg last_words);

my $tmp = TestAI::setup();
my $log = "$tmp/live_streams.log";

my $TOKEN = '0123456789abcdef0123456789abcdef';
$ui::token     = $TOKEN;
$ui::html_file = "$FindBin::Bin/../ai/ui/index.html";
$ui::OUTBOX    = [];
$ui::active    = 'test-session';
$ui::gate      = 'gate-secret';

# a plain request (no upgrade): the answer is written, and the connection closed
sub request {
    my ($method, $path, %o) = @_;
    my ($cn, $b) = conn();
    my $head = "$method $path HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n";
    $head .= "Cookie: aicli_token=$o{cookie}\r\n" if defined $o{cookie};
    $head .= "Content-Length: 0\r\n\r\n";
    ui::_feed($cn, $head);
    my $gave_up = 0;
    loop::timer(10, sub {$gave_up = 1});
    loop::run(sub {$cn->{close_after} or $gave_up});  # _respond sets it when the answer is written
    return drain($b);
}

sub status_of { my ($r) = @_; return ($r =~ m{^HTTP/1\.1 (\d+) }) ? $1 : undef }

my $OK = $TOKEN;
my $A = 'a' x 32;
my $as_a = "X-Aicli-Gate: gate-secret\r\nX-Aicli-Account: $A\r\n";
my $piece = "\x01\x00" x 1280; # 2560 bytes: 80 ms

my ($r, $s);

# --- the handshake and the refusals --------------------------------------------------------
$r = request('GET', '/voice/live');
is(status_of($r), 401, 'the live mic needs the token');

$r = request('GET', '/voice/live', cookie => $OK);
is(status_of($r), 400, 'a plain GET of the live mic is not a socket: 400');

{
    my $sock = socket_of(cookie => $OK, origin => 'http://evil.example');
    pump(0.05);
    pull_socket($sock);
    is($sock->{status}, 403, 'a page of another site may not open the socket (403)');
}

{
    local $::ORIG_ENV{AI_ASR_URL} = undef;
    my $sock = socket_of(cookie => $OK);
    pump(0.05);
    pull_socket($sock);
    is($sock->{status}, 101, 'the socket is switched to (101)');
    my ($m) = msgs_of($sock, 'open');
    is($m && $m->{live}, $::JSON->false, 'no speech recognizer: the open message says the mic has no live stream');
    is($m && $m->{code}, 503, 'no speech recognizer: code 503');
    is_deeply($sock->{closes}, [1000], 'no speech recognizer: the socket is closed');
}

{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, no_streams => 1);
    my $sock = socket_of(cookie => $OK);
    ok(wait_msg($sock, 'open'), 'no live streams: the open message comes');
    my ($m) = msgs_of($sock, 'open');
    is($m->{live}, $::JSON->false, 'a server with no live streams: the open message says so');
    is($m->{code}, 501, 'a server with no live streams: code 501, the page sends the recording whole');
    is_deeply($sock->{closes}, [1000], 'a server with no live streams: the socket is closed');
    FakeStreams::stop();
}

# --- a stream: its audio in messages, the words as they come, the end, the close -------------
{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    local $::ORIG_ENV{AI_ASR_LANGUAGE} = undef;  # the default speech language, en

    $s = socket_of(cookie => $OK, raw => $as_a);
    ok(wait_msg($s, 'open'), 'open: the stream is open');
    my ($m) = msgs_of($s, 'open');
    is($m->{live}, $::JSON->true, 'open: the message says the stream is live');
    is($s->{status}, 101, 'open: the socket is switched to (101)');
    open(my $lf, '<', $log) or die "$log: $!";
    my ($open_line) = grep {m/^open /} map {chomp; $_} <$lf>;
    close($lf);
    is($open_line, 'open language=en lookahead=none', 'open: the mic sends the speech language, the default en, and no look-ahead');

    ui::_close($s->{cn});
    FakeStreams::stop();
}

# --- an odd length of audio ends the stream (on a server of its own) ----------------------------
{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    my $odd = socket_of(cookie => $OK, raw => $as_a);
    wait_msg($odd, 'open');
    ui::_feed($odd->{cn}, client_frame(2, "\x01\x00\x01"));
    ok(wait_msg($odd, 'done'), 'audio: an odd number of bytes ends the stream');
    like(((msgs_of($odd, 'done'))[0]{error} // ''), qr/whole number of samples/, 'audio: the reason is the odd length');
    is_deeply($odd->{closes}, [1000], 'audio: and the socket is closed');
    FakeStreams::stop();
}

{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    local $::ORIG_ENV{AI_ASR_LANGUAGE} = undef;

    my $sock = socket_of(cookie => $OK, raw => $as_a);
    wait_msg($sock, 'open');
    ui::_feed($sock->{cn}, client_frame(2, $piece)) for 1 .. 3;
    ok(wait_msg($sock, 'words'), 'words: the first words come');
    my $text = '';
    for (1 .. 60) {
        pump(0.05);
        pull_socket($sock);
        $text = last_words($sock) // '';
        last if $text =~ m/w2/;
    }
    is($text, 'w1 w2', 'words: the words so far are sent, one for each piece but the last');

    ui::_feed($sock->{cn}, client_frame(1, '{"type":"end"}'));
    ok(wait_msg($sock, 'done'), 'end: the stream is ended');
    my ($done) = msgs_of($sock, 'done');
    is($done->{text}, 'w1 w2 w3', 'the done text is the stream\'s text, the last piece included');
    is($done->{error}, undef, 'the done message has no error');
    ui::_feed($sock->{cn}, client_frame(2, $piece));
    pump(0.05);
    pull_socket($sock);
    is_deeply($sock->{closes}, [1000], 'the socket is closed after the done message');
    pump(0.3);
    ok((grep {$_ eq 'deleted'} FakeStreams::_lines($log)), 'the stream is closed on the speech server');
    FakeStreams::stop();
}

# --- the page's end with no audio: the stream is over at once, with no words ----------------------
{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    my $sock = socket_of(cookie => $OK, raw => $as_a);
    wait_msg($sock, 'open');
    ui::_feed($sock->{cn}, client_frame(1, '{"type":"end"}'));
    ok(wait_msg($sock, 'done'), 'no audio: the end ends the stream');
    is((msgs_of($sock, 'done'))[0]{text}, '', 'no audio: the done text is empty');
    FakeStreams::stop();
}

# --- the limit: a stream is at most the limit of audio -------------------------------------------
{
    unlink $log;
    local $ui::LIVE_MAX_BYTES = 5000;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    my $sock = socket_of(cookie => $OK, raw => $as_a);
    wait_msg($sock, 'open');
    ui::_feed($sock->{cn}, client_frame(2, $piece));
    pump(0.05);
    pull_socket($sock);
    ok(!msgs_of($sock, 'done'), 'limit: the first piece is in');
    ui::_feed($sock->{cn}, client_frame(2, $piece));
    ok(wait_msg($sock, 'done'), 'limit: past it, the stream ends');
    like((msgs_of($sock, 'done'))[0]{error} // '', qr/longer than 120 seconds/, 'limit: the reason is the length');
    FakeStreams::stop();
}

# --- after the end, audio is refused -------------------------------------------------------------
{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    my $sock = socket_of(cookie => $OK, raw => $as_a);
    wait_msg($sock, 'open');
    ui::_feed($sock->{cn}, client_frame(2, $piece));
    ui::_feed($sock->{cn}, client_frame(1, '{"type":"end"}'));
    ui::_feed($sock->{cn}, client_frame(2, $piece));
    ok(wait_msg($sock, 'done'), 'after the end: the stream is over');
    like((msgs_of($sock, 'done'))[0]{error} // '', qr/over/, 'after the end: the audio is refused, with the reason');
    FakeStreams::stop();
}

# --- an idle socket is closed, and its stream with it -------------------------------------------
{
    unlink $log;
    local $ui::LIVE_IDLE = 0;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    my $sock = socket_of(cookie => $OK, raw => $as_a);
    ok(wait_msg($sock, 'done'), 'idle: a socket with no audio is closed');
    like((msgs_of($sock, 'done'))[0]{error} // '', qr/idle/, 'idle: the reason is the idle time');
    pump(0.3);
    ok((grep {$_ eq 'deleted'} FakeStreams::_lines($log)), 'idle: and its stream is closed on the speech server');
    FakeStreams::stop();
}

# --- the lag: the audio the speech server has not taken yet, in whole seconds, said when it changes ----------
{
    unlink $log;
    local $ui::LIVE_LAG_EVERY = 0.05;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1, push_delay => 0.5);
    my $sock = socket_of(cookie => $OK, raw => $as_a);
    wait_msg($sock, 'open');
    ui::_feed($sock->{cn}, client_frame(2, $piece x 38));  # 3.04 s: the pieces go one at a time, each answered in 0.5 s
    ok(wait_msg($sock, 'lag'), 'lag: a stream behind the mic says so');
    is((msgs_of($sock, 'lag'))[0]{seconds}, 3, 'lag: the seconds of audio not taken yet, rounded');
    ui::_close($sock->{cn});
    pump(0.3);
    ok((grep {$_ eq 'deleted'} FakeStreams::_lines($log)), 'lag: the page closes the socket (its cancel): the stream is closed');
    FakeStreams::stop();
}

# --- the page closes the socket before its end: the stream is closed on the speech server ----------
{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    my $sock = socket_of(cookie => $OK, raw => $as_a);
    wait_msg($sock, 'open');
    ui::_feed($sock->{cn}, client_frame(2, $piece));
    ui::_close($sock->{cn});
    pump(0.3);
    ok((grep {$_ eq 'deleted'} FakeStreams::_lines($log)), 'closed by the page: its stream is closed on the speech server');
    FakeStreams::stop();
}

done_testing();
