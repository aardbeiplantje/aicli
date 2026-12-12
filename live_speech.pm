package live_speech;
# Live speech: a WAV file's audio goes to the speech server's live recognizer (POST /v1/audio/streams of rocm-inference with
# --nemotron). AI_ASR_URL names the server's transcriptions route, and the stream routes are beside it. The audio (16-bit mono PCM at 16
# kHz) goes one push at a time, a push answered once the server has encoded it, with all the audio that came meanwhile (whole pieces
# of 80 ms, at most 10 s). The events come back as
# server-sent events, read from before the first push: transcript.word (a word with its id, its times, its status and the word it
# replaces or follows), transcript.word_removed, and transcript.done (the whole text). Replayed in order, the word events give the
# words: a final word is settled, a tentative or revised one may still change. Everything runs on the event loop (loop::http with
# callbacks); the caller waits with loop::run and may cancel.

use strict; use warnings;
no warnings 'once';  # $::ORIG_ENV and $::JSON are the chat's

our $PIECE    = 2560;  # 80 ms of 16 kHz, 16-bit mono PCM: the stream's frame
our $PUSH_MAX = 10 * 32000;  # the most audio one push takes: 10 s (the server takes 30 s), a whole number of pieces
our $REVISE   = 8;     # seconds of audio a revision re-decodes: 0 for none, 2 to 60. At 32 s the server fell seconds behind on long speech
                       # (2026-12-10); on the ten clips 8 s and 32 s have WER 4.6% and 5.3% (none: 5.3%)
# The look-ahead is not sent: the server's model says which it takes and its default (1 for the English model, 3 for the 40-locale
# successor, which takes 0, 3, 6 or 13).
our $GREY     = "\033[38;5;245m";
our $RESET    = "\033[0m";

sub _json { return $::JSON // JSON::XS->new->canonical->allow_nonref }

sub _headers {
    my (@extra) = @_;
    return ['User-Agent: AI Chat/0.1', @extra];
}

# the stream routes' base: AI_ASR_URL without its transcriptions path; undef when it is not set
sub base_url {
    my $url = $::ORIG_ENV{AI_ASR_URL};
    return undef unless defined $url and length $url;
    $url =~ s{/v1/audio/transcriptions/*\z}{};
    return $url;
}

# The PCM of a WAV file: (pcm), or (undef, why). 16-bit mono PCM at 16 kHz is needed, the recorder's format.
sub read_wav {
    my ($file) = @_;
    open(my $fh, '<:raw', $file) or return (undef, "cannot read $file: $!");
    my $bytes = do {local $/; <$fh>};
    close($fh);
    return (undef, "$file is not a WAV file")
        unless defined $bytes and length($bytes) >= 12 and substr($bytes, 0, 4) eq 'RIFF' and substr($bytes, 8, 4) eq 'WAVE';
    my ($fmt, $data, $at) = (undef, undef, 12);
    while($at + 8 <= length $bytes){
        my $id = substr($bytes, $at, 4);
        my $size = unpack('V', substr($bytes, $at + 4, 4));
        if($id eq 'fmt '){
            $fmt = substr($bytes, $at + 8, $size);
        } elsif($id eq 'data'){
            $data = substr($bytes, $at + 8, $size);
            last;
        }
        $at += 8 + $size + ($size & 1);
    }
    return (undef, "$file: no format or no audio") unless defined $fmt and length($fmt) >= 16 and defined $data;
    my ($tag, $ch, $rate, $bits) = (unpack('v', $fmt), unpack('v', substr($fmt, 2, 2)), unpack('V', substr($fmt, 4, 4)),
                                    unpack('v', substr($fmt, 14, 2)));
    return (undef, "$file is $ch channel(s) at $rate Hz, $bits bit: 16-bit mono PCM at 16 kHz is needed")
        unless $tag == 1 and $ch == 1 and $rate == 16000 and $bits == 16;
    return substr($data, 0, length($data) & ~1);
}

# The words replayed: an event changes them in place. False when the event names a word that is not there (the events are out of step).
sub _apply {
    my ($words, $kind, $e) = @_;
    if($kind eq 'transcript.word_removed'){
        @$words = grep {$_->{word} != ($e->{word} // -1)} @$words;
        return 1;
    }
    return 1 unless $kind eq 'transcript.word';
    my $rec = +{map {($_ => $e->{$_})} qw(word text status start_ms end_ms)};
    if(defined $e->{replaces}){
        my ($at) = grep {$words->[$_]{word} == $e->{replaces}} 0 .. $#$words;
        return 0 unless defined $at;
        splice @$words, $at, 1, $rec;
        return 1;
    }
    my $at = 0;
    if(defined $e->{after}){
        my ($p) = grep {$words->[$_]{word} == $e->{after}} 0 .. $#$words;
        return 0 unless defined $p;
        $at = $p + 1;
    }
    splice @$words, $at, 0, $rec;
    return 1;
}

# A request failed: no answer, or a status that is not 2xx (loop::http's error is set for any status but 200, and the stream opens with 201)
sub _failed {
    my ($r) = @_;
    my $code = $r->{code} // 0;
    return $code < 200 || $code >= 300;
}

# why a request failed, for the message
sub _why {
    my ($r, $what) = @_;
    return "$what: the speech server has no live streams (rocm-inference with --nemotron)" if ($r->{code} // 0) == 404;
    my $d = eval {_json()->decode($r->{body} // '')};
    my $msg = ref $d eq 'HASH' && ref $d->{error} eq 'HASH' ? $d->{error}{message} : undef;
    return "$what: ".($msg // $r->{error} // "HTTP ".($r->{code} // 0));
}

sub _request {
    my ($job, %r) = @_;
    $r{headers} //= _headers();
    return loop::http(%r);
}

# Ends the transcription once. The caller's done is called now, with the text (the words so far, or the done event's text) and the
# reason it did not end (undef when it did). The transfers are taken out, and the stream closed on the server (its slot is freed), on
# the next turn of the loop: this can run inside one of the transfers' own write callbacks (the done event comes in the events), and
# a transfer cannot be removed from inside its own callback.
sub _finish {
    my ($job, $text, $err) = @_;
    return if $job->{finished}++;
    # a stream still opening keeps its open request: its answer names the stream, which _open deletes on the server
    my @reqs = grep {defined} map {$job->{reqs}{$_}} grep {$_ ne 'open' || $job->{opened}} keys %{$job->{reqs}};
    my ($id, $base) = ($job->{id}, $job->{base});
    loop::timer(0, sub {
        loop::http_abort($_) for @reqs;
        _request($job, method => 'delete', url => "$base/v1/audio/streams/$id", timeout => 15, on_done => sub {})
            if defined $id and defined $base;
    });
    # a stream that never opened: the open callback hears why (the code tells a server with no live streams, 404)
    $job->{cb}{open}->($job, $err // 'cancelled', $job->{code} // 0) if !$job->{opened} and $job->{cb}{open};
    $job->{cb}{done}->($text // $job->{text} // text_of($job->{words}), $err) if $job->{cb}{done};
    return;
}

sub _event {
    my ($job, $name, $e) = @_;
    if($name eq 'transcript.done'){
        $job->{text} = $e->{text} // '';
        $job->{cb}{update}->($job->{words}) if $job->{cb}{update};
        return _finish($job, $job->{text}, undef);
    }
    if($name eq 'transcript.word' or $name eq 'transcript.word_removed'){
        return _finish($job, undef, "a word event names no word: the events are out of step")
            unless _apply($job->{words}, $name, $e);
        $job->{cb}{update}->($job->{words}) if $job->{cb}{update};
    }
    return;
}

# the server-sent events in the body so far: whole blocks are read, the rest waits for the next chunk
sub _sse {
    my ($job, $chunk) = @_;
    $job->{buf} .= $chunk;
    while($job->{buf} =~ s/\A(.*?)\r?\n\r?\n//s){
        my $block = $1;
        my ($name) = $block =~ m/^event: ?(\S+)/m;
        my ($data) = $block =~ m/^data: ?(.*)$/m;
        next unless defined $name and defined $data;  # a comment (keep-alive) or an empty block
        my $e = eval {_json()->decode($data)};
        return _finish($job, undef, "a bad event ($name)") unless ref $e eq 'HASH';
        _event($job, $name, $e);
        return if $job->{finished};
    }
    return;
}

sub _listen {
    my ($job) = @_;
    $job->{reqs}{events} = _request($job, method => 'get', url => "$job->{base}/v1/audio/streams/$job->{id}/events",
        headers => _headers('Accept: text/event-stream'),
        on_data => sub {
            my ($h, $chunk) = @_;
            $chunk //= $h;  # the binding's arguments: the handle and the data, or the data alone
            _sse($job, $chunk) unless $job->{finished};
            return length $chunk;
        },
        on_done => sub {
            my ($r) = @_;
            return if $job->{finished};
            _finish($job, undef, _failed($r) ? _why($r, 'events') : "the stream ended before its text");
        },
    );
    return;
}

# The pending audio goes out one request at a time: the next one goes when the one before is answered, with all the audio that came
# meanwhile (whole pieces of $PIECE, at most $PUSH_MAX). The speech server takes a push between the rounds of its chat models, so one
# piece a request fell seconds behind the mic during a chat's prefill (2026-12-12). While the audio is still coming, the last piece is
# held back. At the end the rest goes out in a push that says so (?final=1). Nothing goes before the stream is open.
sub _push {
    my ($job) = @_;
    return if $job->{finished} or $job->{busy} or !defined $job->{id};
    my $len = length $job->{pending};
    my $final = $job->{ending} && $len <= $PUSH_MAX ? 1 : 0;
    my $n = $final ? $len : $job->{ending} ? $PUSH_MAX : $PIECE * int(($len - 1) / $PIECE);
    $n = $PUSH_MAX if $n > $PUSH_MAX;
    return unless $n > 0;
    my $piece = substr($job->{pending}, 0, $n, '');
    $job->{busy} = 1;
    $job->{reqs}{push} = _request($job, method => 'post',
        url => "$job->{base}/v1/audio/streams/$job->{id}/audio".($final ? '?final=1' : ''),
        data => $piece, headers => _headers('Content-Type: application/octet-stream'), timeout => 120,
        on_done => sub {
            my ($r) = @_;
            $job->{busy} = 0;
            return if $job->{finished};
            return _finish($job, undef, _why($r, 'a piece of audio')) if _failed($r);
            $job->{acked} += length $piece;
            _push($job) unless $final;
        },
    );
    return;
}

# the words as one line: the final ones plain, the rest (tentative, revised) grey; the newest that fit in $max columns
sub display {
    my ($words, $max) = @_;
    my (@shown, $width);
    for my $w (reverse @$words) {
        my $len = length($w->{text}) + (@shown ? 1 : 0);
        last if defined $max and @shown and $width + $len > $max;
        unshift @shown, $w;
        $width += $len;
    }
    return join(' ', map {$_->{status} eq 'final' ? $_->{text} : $GREY.$_->{text}.$RESET} @shown);
}

# all the words, plain
sub text_of {
    my ($words) = @_;
    return join(' ', map {$_->{text}} @{$words // []});
}

# A job: the stream's state. Its callbacks are given once: open ($job, $why, $code) when the stream is open ($why undef) or refused
# ($code: the HTTP status, 404 for a server with no live streams), update ($words) when a word event changed them, done ($text,
# $why) when it is over ($why undef when the server finished the stream). Callbacks may run before the caller gets the job back.
sub _new_job {
    my (%cb) = @_;
    return {base => base_url(), cb => \%cb, words => [], reqs => {}, finished => 0, opened => 0, buf => '',
            pending => '', busy => 0, ending => 0, total => 0, acked => 0};
}

# The seconds of audio the speech server has not taken yet: what came in (push_audio) less what it answered (a piece is answered when
# the model has run it). It grows while the GPU is busy with something else, such as a chat's prefill.
sub backlog {
    my ($job) = @_;
    return 0 unless $job and !$job->{finished};
    return ($job->{total} - $job->{acked}) / 32000;
}

# Opens a live stream (its audio comes in with push_audio, and ends with end_audio). Returns the job, for cancel().
# language: the locale of the speech, a code such as en or nl (or auto); it is sent with the open when it is given. The server's
# model decides what it takes (the English model takes en and auto).
sub open_stream {
    my (%cb) = @_;
    my $language = delete $cb{language};
    my $job = _new_job(%cb);
    $job->{language} = $language;
    if(!defined $job->{base}){
        _finish($job, undef, "no speech server is set (AI_ASR_URL)");
        return $job;
    }
    _open($job);
    return $job;
}

sub _open {
    my ($job) = @_;
    my %body = (revise => $REVISE);
    $body{language} = $job->{language} if length($job->{language} // '');
    $job->{reqs}{open} = _request($job, method => 'post', url => "$job->{base}/v1/audio/streams",
        data => _json()->encode(\%body),
        headers => _headers('Content-Type: application/json', 'Accept: application/json'), timeout => 30,
        on_done => sub {
            my ($r) = @_;
            if($job->{finished}){
                # cancelled while it was opening: the stream the server made is deleted here, or it holds a slot until its idle time
                my $d = _failed($r) ? undef : eval {_json()->decode($r->{body} // '')};
                _request($job, method => 'delete', url => "$job->{base}/v1/audio/streams/$d->{id}", timeout => 15, on_done => sub {})
                    if ref $d eq 'HASH' and defined $d->{id} and $d->{id} =~ m/\Astr_[0-9a-f]+\z/;
                return;
            }
            $job->{code} = $r->{code} // 0;
            return _finish($job, undef, _why($r, 'opening the stream')) if _failed($r);
            my $d = eval {_json()->decode($r->{body} // '')};
            return _finish($job, undef, "the speech server opened no stream")
                unless ref $d eq 'HASH' and defined $d->{id} and $d->{id} =~ m/\Astr_[0-9a-f]+\z/;
            $job->{id} = $d->{id};
            $job->{opened} = 1;
            $job->{cb}{open}->($job, undef, $job->{code}) if $job->{cb}{open};
            return if $job->{finished};  # the caller may have cancelled it
            _listen($job);
            _push($job);
        },
    );
    return;
}

# Adds audio (16-bit mono PCM at 16 kHz) to the stream: it goes out in pieces as they fill. Returns 0 when the stream is over or ending.
sub push_audio {
    my ($job, $pcm) = @_;
    return 0 if $job->{finished} or $job->{ending};
    $job->{pending} .= $pcm;
    $job->{total} += length $pcm;
    _push($job);
    return 1;
}

# No more audio: the rest goes out with the final flag, and the stream ends when the server has the whole of it. A stream that got no
# audio is closed at once, with no text.
sub end_audio {
    my ($job) = @_;
    return 0 if $job->{finished} or $job->{ending};
    $job->{ending} = 1;
    return _finish($job, '', undef) unless $job->{total};
    _push($job);
    return 1;
}

# A whole recording in one go: a stream with its audio pushed and ended. The errors are given at once, as done's reason.
sub transcribe {
    my ($pcm, %cb) = @_;
    my $job = _new_job(%cb);
    if(!defined $job->{base}){
        _finish($job, undef, "no speech server is set (AI_ASR_URL)");
    } elsif(!length $pcm){
        _finish($job, undef, "no audio to recognize");
    } else {
        _open($job);
        push_audio($job, $pcm);
        end_audio($job);
    }
    return $job;
}

# Stops a transcription: its transfers are taken out of the loop, the stream is closed, and done gets the words so far.
sub cancel {
    my ($job) = @_;
    _finish($job, undef, 'cancelled') if $job;
    return;
}

1;
