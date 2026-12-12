package FakeStreams;
# A speech server with live streams, in a forked child, for the live speech tests (live_speech.pm). The routes of rocm-inference's
# streams: POST /v1/audio/streams opens one (201, its id), POST .../audio pushes a piece (200; the push is logged: its length and
# its final flag), GET .../events is the stream's server-sent events and is sent once the final piece has been logged (each block
# is written on its own, the first in two parts, so the reader sees the blocks come in pieces), DELETE closes it (logged). With
# no_streams the recognizer has no live streams (404 on open). The events are the scripted list given to start: [name, {data}].
# Every connection is a child of its own, so the log is a file, appended to.

use strict; use warnings;

use IO::Socket::INET ();
use JSON::XS ();
use POSIX ();
use Time::HiRes ();

my $pid;

# start(log => FILE, events => [...], no_streams => 0|1, push_delay => SECONDS). Returns the AI_ASR_URL the speech server answers to (its transcriptions route).
sub start {
    my (%o) = @_;
    my $srv = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => $o{port} // 0, ReuseAddr => 1)
        or die "cannot listen: $!\n";
    my $port = $srv->sockport();
    $pid = fork() // die "fork: $!\n";
    if(!$pid){
        POSIX::setsid();
        $SIG{PIPE} = 'IGNORE';
        $SIG{CHLD} = 'IGNORE';
        while(my $c = $srv->accept()){
            my $kid = fork();
            if(defined $kid and !$kid){
                close($srv);
                eval {serve($c, \%o)};
                close($c);
                POSIX::_exit(0);
            }
            close($c);
        }
        POSIX::_exit(0);
    }
    close($srv);
    return "http://127.0.0.1:$port/v1/audio/transcriptions";
}

sub stop {
    return unless $pid;
    kill('TERM', -$pid, $pid);
    waitpid($pid, 0);
    $pid = undef;
    return;
}

sub _log {
    my ($file, $line) = @_;
    open(my $fh, '>>', $file) or return;
    print {$fh} "$line\n";
    close($fh);
    return;
}

sub _reply {
    my ($c, $code, $body) = @_;
    my $status = $code == 200 ? 'OK' : $code == 201 ? 'Created' : $code == 404 ? 'Not Found' : 'Error';
    print {$c} "HTTP/1.1 $code $status\r\nContent-Type: application/json\r\nContent-Length: ".length($body)."\r\nConnection: close\r\n\r\n$body";
    return;
}

sub _block {
    my ($name, $data) = @_;
    return "event: $name\ndata: ".JSON::XS::encode_json($data)."\n\n";
}

# the final piece is in the log: the events may go out
sub _wait_final {
    my ($file) = @_;
    for (1 .. 200) {
        if(open(my $fh, '<', $file)){
            my $log = do {local $/; <$fh>};
            close($fh);
            return 1 if defined $log and $log =~ m/final=1/;
        }
        Time::HiRes::sleep(0.05);
    }
    return 0;
}

sub _lines {
    my ($file) = @_;
    return () unless defined $file;
    open(my $fh, '<', $file) or return ();
    my @lines = <$fh>;
    close($fh);
    chomp @lines;
    return @lines;
}

# live (the option): a word event for each piece of this stream the log has, as the piece comes in (the words are w1, w2, ...),
# and the done event with the words when the final piece is in. The log is read as it grows; the stream ends when it is closed
# (its "closed" line), or after two minutes.
sub _live_events {
    my ($c, $log, $id) = @_;
    return unless defined $log;
    my ($seen, @words) = (0);
    for (1 .. 6000) {
        my @pushes = grep {m/^push .* stream=\Q$id\E$/} _lines($log);
        while($seen < @pushes){
            my $n = ++$seen;
            my $word = {word => $n, text => "w$n", status => 'final', start_ms => ($n - 1) * 80, end_ms => $n * 80,
                        replaces => undef, after => $n > 1 ? $n - 1 : undef};
            push @words, $word;
            print {$c} _block('transcript.word', $word);
            if($pushes[$n - 1] =~ m/final=1/){
                print {$c} _block('transcript.done', {text => join(' ', map {$_->{text}} @words)});
                return;
            }
        }
        return if grep {$_ eq "closed $id"} _lines($log);
        Time::HiRes::sleep(0.02);
    }
    return;
}

sub serve {
    my ($c, $o) = @_;
    $c->autoflush(1);
    my ($request, %h) = (scalar <$c>);
    return unless defined $request;  # a client that went away before its request
    while(defined(my $l = <$c>)){
        $l =~ s/\r?\n\z//;
        last unless length($l);
        my ($k, $v) = split m/:\s*/, $l, 2;
        $h{lc $k} = $v;
    }
    my $body = '';
    read($c, $body, $h{'content-length'}) if $h{'content-length'};
    my ($method, $path) = split m/ /, $request // '';
    my $log = $o->{log};
    my $id = 'str_0123456789ab';

    if($method eq 'POST' and $path eq '/v1/audio/streams'){
        return _reply($c, 404, '{"error":{"message":"no such endpoint: /v1/audio/streams"}}') if $o->{no_streams};
        my $sent = eval {JSON::XS::decode_json($body)};  # what the open sent (a key it did not send says none)
        $sent = {} unless ref $sent eq 'HASH';
        _log($log, 'open language='.($sent->{language} // 'none').' lookahead='.($sent->{lookahead} // 'none')) if $log;
        my $new = sprintf('str_%012x', int rand 2**40);  # each stream has its own id: the log is shared by the streams of a server
        return _reply($c, 201, qq({"id":"$new","object":"audio.stream","lookahead":1,"revise":32}));
    }
    if($method eq 'POST' and $path =~ m{\A/v1/audio/streams/(str_\w+)/audio(\?final=1)?\z}){
        my $final = defined $2 ? 1 : 0;
        _log($log, "push len=".length($body)." final=$final stream=$1") if $log;
        Time::HiRes::sleep($o->{push_delay}) if $o->{push_delay};  # a model that is slow (or busy): each piece takes this long
        return _reply($c, 200, qq({"id":"$1","object":"audio.stream.piece","frames":1,"decoded":1,"ended":).($final ? 'true' : 'false').'}');
    }
    if($method eq 'GET' and $path =~ m{\A/v1/audio/streams/(str_\w+)/events\z}){
        if($o->{live}){
            print {$c} "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
            return _live_events($c, $log, $1);
        }
        _wait_final($log) if $log;
        print {$c} "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
        my @events = @{ $o->{events} // [] };
        for my $i (0 .. $#events) {
            my $block = _block(@{ $events[$i] });
            if($i == 0 and length($block) > 8){
                print {$c} substr($block, 0, 8);
                Time::HiRes::sleep(0.05);
                print {$c} substr($block, 8);
            } else {
                print {$c} $block;
            }
        }
        return;
    }
    if($method eq 'DELETE' and $path =~ m{\A/v1/audio/streams/(str_\w+)\z}){
        my $closed = $1;
        _log($log, 'deleted') if $log;
        _log($log, "closed $closed") if $log;
        return _reply($c, 200, qq({"id":"$1","object":"audio.stream","deleted":true}));
    }
    return _reply($c, 404, '{"error":{"message":"no such endpoint '.$path.'"}}');
}

1;
