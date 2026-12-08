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

# start(log => FILE, events => [...], no_streams => 0|1). Returns the AI_ASR_URL the speech server answers to (its transcriptions route).
sub start {
    my (%o) = @_;
    my $srv = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => 0, ReuseAddr => 1)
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

sub serve {
    my ($c, $o) = @_;
    $c->autoflush(1);
    my ($request, %h) = (scalar <$c>);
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
        _log($log, 'open') if $log;
        return _reply($c, 201, qq({"id":"$id","object":"audio.stream","lookahead":1,"revise":32}));
    }
    if($method eq 'POST' and $path =~ m{\A/v1/audio/streams/(str_\w+)/audio(\?final=1)?\z}){
        my $final = defined $2 ? 1 : 0;
        _log($log, "push len=".length($body)." final=$final") if $log;
        return _reply($c, 200, qq({"id":"$1","object":"audio.stream.piece","frames":1,"decoded":1,"ended":).($final ? 'true' : 'false').'}');
    }
    if($method eq 'GET' and $path =~ m{\A/v1/audio/streams/(str_\w+)/events\z}){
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
        _log($log, 'deleted') if $log;
        return _reply($c, 200, qq({"id":"$1","object":"audio.stream","deleted":true}));
    }
    return _reply($c, 404, '{"error":{"message":"no such endpoint '.$path.'"}}');
}

1;
