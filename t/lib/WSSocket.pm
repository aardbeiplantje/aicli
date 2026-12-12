package WSSocket;
# The web's WebSocket for the tests (ui.pm's _ws_*): the frames of RFC 6455 (a client's frame as a browser sends it, masked unless
# unmasked is set; the frames a server sent, read back as [opcode, payload, fin, masked]), and a socket of the page: its upgrade
# request goes in through ui::_feed, and what the server sends is read from the other end of a socketpair.
use strict; use warnings;
use Exporter 'import';
use Socket ();
our @EXPORT_OK = qw(client_frame server_frames conn drain pump upgrade_req socket_of pull_socket msgs_of wait_msg last_words);

sub client_frame {
    my ($op, $data, %o) = @_;
    $data //= '';
    my $n = length $data;
    my $fin = exists $o{fin} ? $o{fin} : 1;
    my $b0 = ($fin ? 0x80 : 0) | (($o{rsv} // 0) << 4) | $op;
    my $b1 = ($o{unmasked} ? 0 : 0x80) | ($n < 126 ? $n : $n < 65536 ? 126 : 127);
    my $ext = $n < 126 ? '' : $n < 65536 ? pack('n', $n) : pack('Q>', $n);
    return pack('CC', $b0, $b1).$ext.$data if $o{unmasked};
    my $mask = $o{mask} // pack('N', int rand 4294967295);
    return pack('CC', $b0, $b1).$ext.$mask.($data ^ substr($mask x (int($n / 4) + 1), 0, $n));
}

# the whole frames at the start of $$bytes (they are taken out of it); a frame that is not whole yet stays
sub server_frames {
    my ($bytes) = @_;
    my @f;
    while (length $$bytes >= 2) {
        my ($b0, $b1) = unpack('CC', $$bytes);
        my $len = $b1 & 0x7f;
        my $hl = 2;
        if ($len == 126) { return @f if length $$bytes < 4; $len = unpack('n', substr($$bytes, 2, 2)); $hl = 4 }
        elsif ($len == 127) { return @f if length $$bytes < 10; $len = unpack('Q>', substr($$bytes, 2, 8)); $hl = 10 }
        return @f if length($$bytes) < $hl + $len;
        push @f, [$b0 & 0x0f, substr($$bytes, $hl, $len), ($b0 & 0x80) ? 1 : 0, ($b1 & 0x80) ? 1 : 0];
        substr($$bytes, 0, $hl + $len, '');
    }
    return @f;
}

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

# the event loop runs for a moment: the stream's events come in
sub pump {
    my ($secs) = @_;
    my $t = 0;
    loop::timer($secs, sub {$t = 1});
    loop::run(sub {$t});
    return;
}

# the upgrade request of a page: the key of RFC 6455's example, the origin of the page unless one is given (undef: none)
my $KEY = 'dGhlIHNhbXBsZSBub25jZQ==';
sub upgrade_req {
    my (%o) = @_;
    my $head = "GET /voice/live HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        ."Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: ".($o{key} // $KEY)."\r\n";
    $head .= "Origin: ".$o{origin}."\r\n" if defined $o{origin};
    $head .= "Cookie: aicli_token=$o{cookie}\r\n" if defined $o{cookie};
    $head .= $o{raw} if defined $o{raw};
    return "$head\r\n";
}

# a socket of the page: its upgrade request goes in; what the server sends is read back by pull_socket
sub socket_of {
    my (%o) = @_;
    $o{origin} //= 'http://127.0.0.1:8080' unless exists $o{origin};
    my ($cn, $b) = conn();
    ui::_feed($cn, upgrade_req(%o));
    return {cn => $cn, b => $b, bytes => '', msgs => [], closes => [], pongs => [], other => []};
}

# what the server has sent so far: the status of the answer, and its messages (the JSON of the text frames), closes and pongs
sub pull_socket {
    my ($s) = @_;
    $s->{bytes} .= drain($s->{b});
    if(!defined $s->{status} and $s->{bytes} =~ s/\A(HTTP\/1\.1 (\d{3}) [^\r]*\r\n(?:[^\r\n]*\r\n)*?\r\n)//){
        $s->{status} = $2;
        $s->{head} = $1;
    }
    if(defined $s->{status} and $s->{status} == 101){
        for my $f (server_frames(\$s->{bytes})){
            my ($op, $data) = @$f;
            if($op == 1){ push @{$s->{msgs}}, $::JSON->decode($data) }
            elsif($op == 8){ push @{$s->{closes}}, (length($data) >= 2 ? unpack('n', $data) : undef) }
            elsif($op == 10){ push @{$s->{pongs}}, $data }
            else { push @{$s->{other}}, $f }
        }
    }
    return $s;
}

# the page's messages of a type, as read so far
sub msgs_of { my ($s, $type) = @_; return grep {($_->{type} // '') eq $type} @{$s->{msgs}} }

# runs the loop until the socket has a message of the type (or gives up): 1 when it has one
sub wait_msg {
    my ($s, $type) = @_;
    for (1 .. 80) {
        pull_socket($s);
        return 1 if msgs_of($s, $type);
        pump(0.05);
    }
    pull_socket($s);
    return msgs_of($s, $type) ? 1 : 0;
}

# the words of the socket's words messages, the last one
sub last_words { my ($s) = @_; my @w = msgs_of($s, 'words'); return @w ? $w[-1]{text} : undef }

1;
