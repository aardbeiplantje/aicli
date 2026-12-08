#!/usr/bin/perl
# live speech (/live): a WAV file's audio goes to the live stream of the speech server in 80 ms pieces, one push at a time; the events
# come back as they are made and the words follow them (the tentative and revised ones grey, a replacement applied in place, a
# removal), and the done event gives the text. Against a fake speech server (t/lib/FakeStreams.pm): the pieces (their sizes, the final
# one, the close), the words as the events leave them, the errors (no live streams, no server, no audio, a word event naming no
# word, a stream that ends before its text), the cancel, the WAV format, the footer's line, and /live's printed text.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;

use ai;
use TestAI;
use FakeStreams;
use live_speech;

my $tmp = TestAI::setup();
delete local @ENV{qw(AI_PROXY HTTPS_PROXY HTTP_PROXY https_proxy http_proxy)};
my $log = "$tmp/streams.log";

sub write_file {
    my ($name, $bytes) = @_;
    my $file = "$tmp/$name";
    open(my $fh, '>:raw', $file) or die "$file: $!";
    print {$fh} $bytes;
    close($fh);
    return $file;
}

sub wav {
    my ($pcm, $ch, $rate, $bits) = @_;
    return 'RIFF'.pack('V', 36 + length $pcm).'WAVE'.'fmt '.pack('V', 16)
        .pack('vvVVvv', 1, $ch, $rate, $rate * $ch * $bits / 8, $ch * $bits / 8, $bits).'data'.pack('V', length $pcm).$pcm;
}

sub log_lines {
    open(my $fh, '<', $log) or return ();
    my @lines = <$fh>;
    close($fh);
    chomp @lines;
    return @lines;
}

# one utterance, "hello word": the second word first tentative, then replaced by a final one; the first is final at the end
my @events = (
    ['transcript.word', {word => 1, text => 'hello', status => 'tentative', start_ms => 0, end_ms => 400, replaces => undef, after => undef}],
    ['transcript.word', {word => 2, text => 'world', status => 'tentative', start_ms => 400, end_ms => 800, replaces => undef, after => 1}],
    ['transcript.word', {word => 3, text => 'word', status => 'final', start_ms => 400, end_ms => 800, replaces => 2, after => undef}],
    ['transcript.word', {word => 4, text => 'hello', status => 'final', start_ms => 0, end_ms => 400, replaces => 1, after => undef}],
    ['transcript.done', {text => 'hello word'}],
);

# the words as the server commits them: the pieces, the events in order, the done text, the stream closed
{
    unlink $log;
    my $pcm = "\x01\x00" x 5000;  # 10000 bytes: three pieces of 2560 and the last of 2320
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, events => \@events);
    my (@snaps, $text, $err, $done);
    live_speech::transcribe($pcm,
        update => sub { push @snaps, join(' ', map {"$_->{text}/$_->{status}"} @{$_[0]}) },
        done   => sub { ($text, $err) = @_; $done = 1 });
    loop::run(sub {$done});
    is($err, undef, 'a whole run has no error');
    is($text, 'hello word', 'the done text is the stream\'s text');
    is_deeply(\@snaps, ['hello/tentative', 'hello/tentative world/tentative', 'hello/tentative word/final',
        'hello/final word/final', 'hello/final word/final'], 'the words after each event: a replacement in place, the final ones');
    my @pushes = grep {m/^push /} log_lines();
    is_deeply([map {m/len=(\d+)/ && $1} @pushes], [2560, 2560, 2560, 2320], 'the pieces: 80 ms each, the last the rest');
    is_deeply([map {m/final=(\d)/ && $1} @pushes], [0, 0, 0, 1], 'only the last piece is final');
    my $t0 = time;
    loop::run(sub {(grep {$_ eq 'deleted'} log_lines()) or time - $t0 > 5});
    ok((grep {$_ eq 'deleted'} log_lines()), 'the stream is closed on the server when it is done');
    FakeStreams::stop();
}

# the footer's line: the final words plain, the others grey, the newest that fit
{
    my $grey = "\033[38;5;245m";
    my $reset = "\033[0m";
    is(live_speech::display([{text => 'a', status => 'final'}, {text => 'b', status => 'tentative'}]), "a $grey"."b$reset",
        'display: the tentative word is grey');
    is(live_speech::display([map {+{text => "w$_", status => 'final'}} 1 .. 10], 8), 'w9 w10', 'display: the newest words that fit');
    is(live_speech::display([]), '', 'display: no words, no text');
    is(live_speech::text_of([{text => 'a'}, {text => 'b'}]), 'a b', 'text_of: the words joined');
}

# the WAV file: 16-bit mono at 16 kHz is read; another format, or no WAV, is refused with the reason
{
    my $pcm = "\x01\x00" x 8;
    my ($got) = live_speech::read_wav(write_file('ok.wav', wav($pcm, 1, 16000, 16)));
    is($got, $pcm, 'read_wav: 16-bit mono at 16 kHz gives the PCM');
    my (undef, $why) = live_speech::read_wav(write_file('stereo.wav', wav($pcm, 2, 16000, 16)));
    like($why, qr/2 channel/, 'read_wav: a stereo file is refused, and says so');
    (undef, $why) = live_speech::read_wav(write_file('rate.wav', wav($pcm, 1, 8000, 16)));
    like($why, qr/8000 Hz/, 'read_wav: another rate is refused');
    (undef, $why) = live_speech::read_wav(write_file('text.wav', 'hello there'));
    like($why, qr/not a WAV file/, 'read_wav: no WAV is refused');
    (undef, $why) = live_speech::read_wav("$tmp/missing.wav");
    like($why, qr/cannot read/, 'read_wav: a missing file is refused');
}

# the errors: no server, no audio, no live streams, a word event that names no word, a stream that ends before its text
{
    my ($done, $err, $text);
    my $cb = sub { ($text, $err) = @_; $done = 1 };
    {
        local $::ORIG_ENV{AI_ASR_URL} = undef;
        live_speech::transcribe("\x01\x00" x 10, done => $cb);
        like($err, qr/no speech server is set/, 'no AI_ASR_URL: no stream, and says so');
    }
    ($done, $err) = (0, undef);
    {
        local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, events => []);
        live_speech::transcribe('', done => $cb);
        like($err, qr/no audio/, 'no audio: nothing is opened');
    }
    FakeStreams::stop();
    ($done, $err) = (0, undef);
    {
        local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, no_streams => 1);
        live_speech::transcribe("\x01\x00" x 10, done => $cb);
        loop::run(sub {$done});
        like($err, qr/no live streams/, 'a server without live streams: says so');
    }
    FakeStreams::stop();
    ($done, $err) = (0, undef);
    {
        unlink $log;
        local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, events => [
            ['transcript.word', {word => 5, text => 'x', status => 'tentative', replaces => 9, after => undef}],
        ]);
        live_speech::transcribe("\x01\x00" x 10, done => $cb);
        loop::run(sub {$done});
        like($err, qr/names no word/, 'a word event that names no word: the events are out of step');
    }
    FakeStreams::stop();
    ($done, $err) = (0, undef);
    {
        unlink $log;
        local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, events => [
            ['transcript.word', {word => 1, text => 'hello', status => 'tentative', replaces => undef, after => undef}],
        ]);
        live_speech::transcribe("\x01\x00" x 10, done => $cb);
        loop::run(sub {$done});
        like($err, qr/ended before its text/, 'a stream that ends before its done event: says so');
        is($text, 'hello', 'the words so far are the text');
    }
    FakeStreams::stop();
}

# cancel: the stream is closed, the words so far are the text, and the reason is 'cancelled'
{
    my ($done, $err);
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, events => \@events);
    my $job = live_speech::transcribe("\x01\x00" x 5000, done => sub { (undef, $err) = @_; $done = 1 });
    live_speech::cancel($job);
    ok($done, 'cancel: done is called at once');
    is($err, 'cancelled', 'cancel: the reason is cancelled');
    FakeStreams::stop();
}

# /live: the words on the footer as they come, and the text printed as /voice prints what it heard
{
    unlink $log;
    my $file = write_file('clip.wav', wav("\x01\x00" x 3000, 1, 16000, 16));
    local $::ORIG_ENV{AI_ASR_URL} = FakeStreams::start(log => $log, events => \@events);
    my $out = TestAI::capture {ai::live_file($file)};
    (my $plain = $out) =~ s/\e\[[0-9;]*m//g;
    like($plain, qr/heard: hello word/, '/live: the text is printed at the end');
    FakeStreams::stop();
    my $bad = write_file('bad.wav', wav("\x01\x00" x 100, 2, 16000, 16));
    $out = TestAI::capture {ai::live_file($bad)};
    like($out, qr/2 channel/, '/live: a file in the wrong format says why');
}

done_testing();
