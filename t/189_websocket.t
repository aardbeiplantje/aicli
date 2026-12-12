#!/usr/bin/perl
# the WebSocket of the web's live mic at the frame level (ui.pm's _ws_*, RFC 6455): the handshake's answer and its refusals, the
# frames of the page (masked, the three lengths, fragments, control frames), each protocol error closing the socket with its code,
# and the audio as it comes in (the bytes the page sent, unmasked). The speech server is the fake with live streams; the audio
# and the end are taken at the speech layer (live_speech::push_audio and end_audio are replaced for the frame tests).
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$SIG{PIPE} = 'IGNORE'; # an answer to a reader that has gone is not a signal of the test

use ai;
use ui;
use TestAI;
use FakeStreams;
use WSSocket qw(client_frame conn pump socket_of pull_socket msgs_of wait_msg);

my $tmp = TestAI::setup();
my $log = "$tmp/live_streams.log";

my $TOKEN = '0123456789abcdef0123456789abcdef';
$ui::token     = $TOKEN;
$ui::html_file = "$FindBin::Bin/../ai/ui/index.html";
$ui::OUTBOX    = [];
$ui::active    = 'test-session';
$ui::gate      = 'gate-secret';

my $OK = $TOKEN;
my $A = 'a' x 32;
my $as_a = "X-Aicli-Gate: gate-secret\r\nX-Aicli-Account: $A\r\n";

# the request of a page with one header changed (or removed, with undef)
sub request_with {
    my ($from, $to) = @_;
    my $head = "GET /voice/live HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: http://127.0.0.1:8080\r\nCookie: aicli_token=$OK\r\n"
        ."Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";
    $head =~ s/\Q$from\E/$to/ if defined $from;
    my ($cn, $b) = WSSocket::conn();
    ui::_feed($cn, $head."\r\n");
    pump(0.05);
    return WSSocket::pull_socket({cn => $cn, b => $b, bytes => '', msgs => [], closes => [], pongs => [], other => []});
}

# a fresh speech server for each socket: the fake reads its log, where a stream closed before reads as ended for the next one
sub fresh_server {
    FakeStreams::stop();
    unlink $log;
    $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    return;
}

# a socket with the live stream open (its open message has come), on a fresh speech server
sub live_socket {
    fresh_server();
    my $s = socket_of(cookie => $OK, raw => $as_a);
    wait_msg($s, 'open') or die "no open message";
    return $s;
}

# the code of the close frame the server sent (undef when it has not closed), the loop run for it
sub closed_with {
    my ($s) = @_;
    for (1 .. 80) {
        pull_socket($s);
        return $s->{closes}[0] if @{$s->{closes}};
        pump(0.05);
    }
    return undef;
}

# --- the handshake ----------------------------------------------------------------------------
{
    local $::ORIG_ENV{AI_ASR_URL} = undef;  # (no stream: the answer is the handshake and the open refusal)
    my $s = socket_of(cookie => $OK, key => 'dGhlIHNhbXBsZSBub25jZQ==');
    pump(0.05);
    pull_socket($s);
    is($s->{status}, 101, 'handshake: switched to');
    like($s->{head}, qr/^Upgrade: websocket\r\n/mi, 'handshake: the upgrade is named');
    like($s->{head}, qr/^Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK\+xOo=\r\n/m, 'handshake: the accept key of RFC 6455\'s example');
}

is(request_with('Sec-WebSocket-Version: 13', 'Sec-WebSocket-Version: 8')->{status}, 400, 'handshake: version 8 is refused (400)');
is(request_with('Sec-WebSocket-Version: 13', '')->{status}, 400, 'handshake: no version is refused (400)');
is(request_with('dGhlIHNhbXBsZSBub25jZQ==', 'abc')->{status}, 400, 'handshake: a key of the wrong length is refused (400)');
is(request_with('Upgrade: websocket', 'Upgrade: h2c')->{status}, 400, 'handshake: another upgrade is refused (400)');
is(request_with('Connection: Upgrade', 'Connection: keep-alive')->{status}, 400, 'handshake: a connection that does not upgrade is refused (400)');

# --- the frames of a live socket ---------------------------------------------------------------
{
    my @pushed;
    my $ended = 0;
    no warnings "redefine";
    local $::ORIG_ENV{AI_ASR_URL};
    local *live_speech::push_audio = sub { push @pushed, $_[1]; 1 };
    local *live_speech::end_audio = sub { $ended++; 1 };

    my $s = live_socket();
    ui::_feed($s->{cn}, client_frame(2, "\x00\x01", unmasked => 1));
    is(closed_with($s), 1002, 'frames: a frame the page sent unmasked closes the socket (1002)');

    $s = live_socket();
    ui::_feed($s->{cn}, client_frame(2, "\x00\x01", rsv => 4));
    is(closed_with($s), 1002, 'frames: reserved bits set close the socket (1002)');

    $s = live_socket();
    ui::_feed($s->{cn}, client_frame(3, "\x00\x01"));
    is(closed_with($s), 1002, 'frames: a reserved opcode closes the socket (1002)');

    $s = live_socket();
    ui::_feed($s->{cn}, client_frame(0, "\x00\x01"));
    is(closed_with($s), 1002, 'frames: a continuation with no message closes the socket (1002)');

    $s = live_socket();
    ui::_feed($s->{cn}, client_frame(9, 'p', fin => 0));
    is(closed_with($s), 1002, 'frames: a control frame split in two closes the socket (1002)');

    $s = live_socket();
    ui::_feed($s->{cn}, client_frame(9, 'x' x 126));
    is(closed_with($s), 1002, 'frames: a control frame longer than 125 bytes closes the socket (1002)');

    $s = live_socket();
    ui::_feed($s->{cn}, client_frame(9, 'hi'));
    pump(0.05);
    pull_socket($s);
    is_deeply($s->{pongs}, ['hi'], 'frames: a ping is answered with its payload');
    ok(!@{$s->{closes}}, 'frames: and the socket stays open');

    $s = live_socket();
    ui::_feed($s->{cn}, client_frame(10, 'unasked'));
    pump(0.05);
    pull_socket($s);
    ok(!@{$s->{closes}} && !@{$s->{pongs}}, 'frames: an unasked pong is ignored');

    $s = live_socket();
    ui::_feed($s->{cn}, client_frame(8, pack('n', 1000)));
    is(closed_with($s), 1000, 'frames: the page\'s close is answered with a close (1000)');

    $s = live_socket();
    ui::_feed($s->{cn}, client_frame(1, 'not json'));
    is(closed_with($s), 1003, 'frames: a text message that is not JSON closes the socket (1003)');

    $s = live_socket();
    ui::_feed($s->{cn}, client_frame(1, '{"type":"nope"}'));
    is(closed_with($s), 1003, 'frames: a message of an unknown type closes the socket (1003)');

    # the audio: each length (under 126, the 16-bit one, the 64-bit one) comes out as it went in
    $s = live_socket();
    my @datas = map { my $n = $_; join('', map { chr(($_ * 7 + $n) % 256) } 0 .. $n - 1) } (2, 126, 4000, 70000);
    ui::_feed($s->{cn}, client_frame(2, $_)) for @datas;
    pump(0.05);
    is_deeply(\@pushed, \@datas, 'audio: each message comes out as the page sent it (the three lengths, masked)');

    # a message split in frames comes out as one
    my ($head_part, $tail_part) = ("\x01\x02" x 3, "\x03\x04" x 5);
    ui::_feed($s->{cn}, client_frame(2, $head_part, fin => 0));
    ui::_feed($s->{cn}, client_frame(0, $tail_part));
    pump(0.05);
    is($pushed[-1], $head_part.$tail_part, 'audio: a message split in frames comes out whole');
    ok(!@{$s->{closes}}, 'audio: and the socket stays open');

    # the end, split in two text frames: the stream is ended once
    ui::_feed($s->{cn}, client_frame(1, '{"type":', fin => 0));
    ui::_feed($s->{cn}, client_frame(0, '"end"}'));
    pump(0.05);
    is($ended, 1, 'end: a text message split in frames is read whole, and ends the stream');
    FakeStreams::stop();
}

{
    no warnings "redefine";
    local $::ORIG_ENV{AI_ASR_URL};
    local $ui::WS_MAX_MESSAGE = 1000;
    my $s = live_socket();
    ui::_feed($s->{cn}, client_frame(2, "\x00\x01" x 501));
    is(closed_with($s), 1009, 'size: a message past the limit closes the socket (1009)');
    FakeStreams::stop();
}

done_testing();
