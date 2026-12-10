#!/usr/bin/perl
# the live mic of the web page (ui.pm's /voice/live routes): a stream is opened for a recording, its audio comes in pieces, the
# words are read as they come, the end, the close. The account of a stream, the refusals (no token, no recognizer, a server with no
# live streams, an odd length, too long, after the end), the idle sweep. The speech server is a fake with live streams
# (t/lib/FakeStreams.pm, the live option): a word for each piece.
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

my $tmp = TestAI::setup();
my $log = "$tmp/live_streams.log";

my $TOKEN = '0123456789abcdef0123456789abcdef';
$ui::token     = $TOKEN;
$ui::html_file = "$FindBin::Bin/../ai/ui/index.html";
$ui::OUTBOX    = [];
$ui::active    = 'test-session';
$ui::gate      = 'gate-secret';

# a connection whose other end the test reads
sub conn {
    socketpair(my $a, my $b, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or die "socketpair: $!";
    $a->blocking(0);
    my $cn = {fh => $a, in => '', out => ''};
    $ui::conn{fileno($a)} = $cn;
    return ($cn, $b);
}

sub drain {
    my ($b) = @_;
    $b->blocking(0);
    my $r = '';
    while(1){
        my $n = sysread($b, my $x, 65536);
        last unless $n;
        $r .= $x;
    }
    return $r;
}

sub status_of { my ($r) = @_; return ($r =~ m{^HTTP/1\.1 (\d+) }) ? $1 : undef }
sub body_of   { my ($r) = @_; my ($h, $b) = split /\r\n\r\n/, $r, 2; return $b // '' }
sub json_of   { my ($r) = @_; my $d = eval {$::JSON->decode(body_of($r))}; return ref $d eq 'HASH' ? $d : {} }

# the event loop runs for a moment: the stream's events come in
sub pump {
    my ($secs) = @_;
    my $t = 0;
    loop::timer($secs, sub {$t = 1});
    loop::run(sub {$t});
    return;
}

# a request; the answer may come later (the stream is opened on the speech server), so the loop runs until it is written
sub request {
    my ($method, $path, %o) = @_;
    my ($cn, $b) = conn();
    my $body = $o{body} // '';
    my $head = "$method $path HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n";
    $head .= "Cookie: aicli_token=$o{cookie}\r\n" if defined $o{cookie};
    $head .= $o{raw} if defined $o{raw};
    $head .= "Content-Length: ".length($body)."\r\n\r\n";
    ui::_feed($cn, $head.$body);
    my $gave_up = 0;
    loop::timer(10, sub {$gave_up = 1});
    loop::run(sub {$cn->{close_after} or $gave_up});  # _respond sets it when the answer is written
    return drain($b);
}

my $OK = $TOKEN;
my $A = 'a' x 32;
my $B = 'b' x 32;
my $as_a = "X-Aicli-Gate: gate-secret\r\nX-Aicli-Account: $A\r\n";
my $as_b = "X-Aicli-Gate: gate-secret\r\nX-Aicli-Account: $B\r\n";
my $piece = "\x01\x00" x 1280; # 2560 bytes: 80 ms

my $r;

# --- the token, the recognizer -------------------------------------------------------
$r = request('POST', '/voice/live');
is(status_of($r), 401, 'the live mic needs the token');

{
    local $::ORIG_ENV{AI_ASR_URL} = undef;
    $r = request('POST', '/voice/live', cookie => $OK);
    is(status_of($r), 503, 'no speech recognizer: the mic is not available');
}

{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, no_streams => 1);
    $r = request('POST', '/voice/live', cookie => $OK);
    is(status_of($r), 501, 'a server with no live streams: 501, the page sends the recording whole');
    is(json_of($r)->{live}, $::JSON->false, 'and says it has no live stream');
    FakeStreams::stop();
}

# --- a stream: its audio in pieces, the words as they come, the end, the close ---------
{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    local $::ORIG_ENV{AI_ASR_LANGUAGE} = undef;  # the default speech language, en

    $r = request('POST', '/voice/live', cookie => $OK, raw => $as_a);
    is(status_of($r), 201, 'open: the stream is open');
    my $id = json_of($r)->{id};
    ok(defined $id && $id =~ m/\Al\d+_[0-9a-f]+\z/, 'open: the stream has an id of the server');
    open(my $lf, '<', $log) or die "$log: $!";
    my ($open_line) = grep {m/^open /} map {chomp; $_} <$lf>;
    close($lf);
    is($open_line, 'open language=en lookahead=none', 'open: the mic sends the speech language, the default en, and no look-ahead');

    $r = request('POST', "/voice/live/$id/audio", cookie => $OK, raw => $as_a, body => "\x01\x00\x01");
    is(status_of($r), 400, 'audio: an odd number of bytes is refused');

    for my $n (1 .. 3) {
        $r = request('POST', "/voice/live/$id/audio", cookie => $OK, raw => $as_a, body => $piece);
        is(status_of($r), 202, "audio: piece $n is queued");
    }

    # the words come as the pieces are encoded, one piece behind: the last piece waits for the next one or the end (its flag)
    my $text = '';
    for (1 .. 60) {
        pump(0.05);
        $text = json_of(request('GET', "/voice/live/$id", cookie => $OK, raw => $as_a))->{text} // '';
        last if $text =~ m/w2/;
    }
    is($text, 'w1 w2', 'the words so far are read back: one for each piece but the last');

    $r = request('POST', "/voice/live/$id/end", cookie => $OK, raw => $as_a);
    is(status_of($r), 202, 'end: the stream is ended');
    $r = request('POST', "/voice/live/$id/audio", cookie => $OK, raw => $as_a, body => $piece);
    is(status_of($r), 409, 'audio after the end: refused');

    my $got = {};
    for (1 .. 60) {
        pump(0.05);
        $got = json_of(request('GET', "/voice/live/$id", cookie => $OK, raw => $as_a));
        last if $got->{done};
    }
    is($got->{done}, $::JSON->true, 'the stream is done');
    is($got->{text}, 'w1 w2 w3', 'the done text is the stream\'s text, the last piece included');

    $r = request('DELETE', "/voice/live/$id", cookie => $OK, raw => $as_a);
    is(status_of($r), 200, 'delete: the stream is closed');
    $r = request('GET', "/voice/live/$id", cookie => $OK, raw => $as_a);
    is(status_of($r), 404, 'after the delete: the stream is gone');
    FakeStreams::stop();
}

# --- an account's streams are its own ----------------------------------------------------
{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    $r = request('POST', '/voice/live', cookie => $OK, raw => $as_a);
    my $id = json_of($r)->{id};
    ok(defined $id, 'accounts: account a opens a stream');
    is(status_of(request('GET', "/voice/live/$id", cookie => $OK, raw => $as_b)), 404, 'accounts: account b does not see it');
    is(status_of(request('GET', "/voice/live/$id", cookie => $OK)), 404, 'accounts: the local operator does not see it either');
    is(status_of(request('GET', "/voice/live/$id", cookie => $OK, raw => $as_a)), 200, 'accounts: account a does');
    is(status_of(request('DELETE', "/voice/live/$id", cookie => $OK, raw => $as_b)), 404, 'accounts: account b cannot close it');
    request('DELETE', "/voice/live/$id", cookie => $OK, raw => $as_a);
    FakeStreams::stop();
}

# --- the limit: a stream is at most the limit of audio --------------------------------------
{
    unlink $log;
    local $ui::LIVE_MAX_BYTES = 5000;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    $r = request('POST', '/voice/live', cookie => $OK, raw => $as_a);
    my $id = json_of($r)->{id};
    is(status_of(request('POST', "/voice/live/$id/audio", cookie => $OK, raw => $as_a, body => $piece)), 202, 'limit: the first piece is in');
    is(status_of(request('POST', "/voice/live/$id/audio", cookie => $OK, raw => $as_a, body => $piece)), 413, 'limit: past it, 413');
    request('DELETE', "/voice/live/$id", cookie => $OK, raw => $as_a);
    FakeStreams::stop();
}

# --- an idle stream is closed on the server ---------------------------------------------------
{
    unlink $log;
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, live => 1);
    $r = request('POST', '/voice/live', cookie => $OK, raw => $as_a);
    my $id = json_of($r)->{id};
    {
        local $ui::LIVE_IDLE = 0;
        ui::_live_sweep();
    }
    is(status_of(request('GET', "/voice/live/$id", cookie => $OK, raw => $as_a)), 404, 'idle: a stream not used is dropped');
    pump(0.3);
    ok((grep {$_ eq 'deleted'} FakeStreams::_lines($log)), 'idle: and closed on the speech server');
    FakeStreams::stop();
}

done_testing();
