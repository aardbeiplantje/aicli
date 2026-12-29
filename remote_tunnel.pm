package remote_tunnel;
# The tunnel of a remote agent (see remote_hub.pm, "The tunnel"; PLAN.md, "remote agents"): a chat
# that runs on a device (its agent) has no key. Its model requests go "tunnel:/v1/..." (utils.pm's
# loop::http hands them to $loop::TUNNEL), and they reach the provider through a host of the same
# account: an enrolled agent with the tag "tunnel", the machine that has the key.
#
#   remote_tunnel::client   the agent's side: a request is posted to the hub, its answer is read
#                           back in pieces (on_data), then on_done gets it as loop::http does
#   remote_tunnel::host     the host's side: it takes a request on a held poll, makes it to the
#                           provider (its endpoint and key) and posts the answer in pieces
#
# Everything waits in the event loop: a request is never a blocking read.

package remote_tunnel::client;
use strict; use warnings;
use JSON::XS ();
use MIME::Base64 ();
use utils ();
use POSIX ();
use IO::Handle ();

my $JSON = JSON::XS->new->canonical(1)->utf8;

our $POLL_WAIT = 20;   # seconds a read is held by the hub before its 204
our $RETRY     = 2;    # seconds before a read is asked again after an error
our $RETRIES   = 3;    # errors in a row before the request fails

# the request headers the hub takes (remote_hub.pm, %TUNNEL_HEADER): never an authorization
my %KEEP = map {($_ => 1)} qw(content-type accept anthropic-version);

sub new {
    my ($class, %a) = @_;
    my $url = $a{url} // die "tunnel: the hub's URL is needed\n";
    $url =~ s{/+\z}{};
    my $token = $a{token} // die "tunnel: the agent's token is needed\n";
    return bless {url => $url, token => $token, pin => $a{pin}, poll_wait => $a{poll_wait} // $POLL_WAIT}, $class;
}

# the chat's requests to tunnel:/... go through this client from now on
sub install {
    my ($self) = @_;
    $loop::TUNNEL = sub { $self->request(@_) };
    return $self;
}

sub _auth { my ($self, @more) = @_; return ["Authorization: Bearer $self->{token}", "Accept: application/json", @more] }

# the hub's own answer for a refusal: its error text, else the status
sub _hub_error {
    my ($q) = @_;
    return $q->{error} if defined $q->{error} and $q->{code} == 0;
    my $j = eval {$JSON->decode($q->{body} // '')};
    return $j->{error} if ref($j) eq 'HASH' and defined $j->{error} and !ref($j->{error});
    return "HTTP $q->{code}";
}

# one request as loop::http takes it (%r: method, url "tunnel:/path", data, headers, on_data, on_done)
# returns the request hash, whose {abort} ends it (loop::http_abort)
sub request {
    my ($self, %r) = @_;
    my $path = $r{path} // '';
    my $req = {code => 0, error => undef, headers => {}, body => '', url => $r{url}, method => uc($r{method} // 'get'),
        on_data => $r{on_data}, on_done => $r{on_done}, data => $r{data} // ''};
    my $st = {req => $req, id => undef, from => 0, errors => 0, cur => undef, finished => 0, client => $self};
    $req->{st} = $st;
    my @h = map {/\A([^:\s]+):\s*(.*?)\s*\z/ ? [lc $1, $2] : ()} @{$r{headers} // []};
    my %hh = map {($_->[0] => $_->[1])} grep {$KEEP{$_->[0]}} @h;
    my $body = $JSON->encode({method => $req->{method}, path => $path, headers => \%hh, body => $req->{data}});
    $req->{abort} = sub {
        my ($why) = @_;
        return 0 if $st->{finished};
        $self->_end($st, 0, $why // 'cancelled', undef);
        loop::http_abort($st->{cur}, 'cancelled') if $st->{cur};
        $self->_cancel($st);
        return 1;
    };
    $st->{cur} = loop::http(method => 'POST', url => "$self->{url}/agents/tunnel", data => $body,
        headers => $self->_auth("Content-Type: application/json"), timeout => 60, pin => $self->{pin},
        on_done => sub {
            my ($q) = @_;
            return if $st->{finished};
            if (defined $q->{error} or $q->{code} != 200) {
                # the hub's own status (503: no host of the account, 403: not an agent of it) is the request's
                return $self->_end($st, ($q->{code} || 0), "the hub did not take the request: "._hub_error($q), undef);
            }
            my $j = eval {$JSON->decode($q->{body} // '')};
            return $self->_end($st, 0, "the hub's answer has no request", undef)
                unless ref($j) eq 'HASH' and defined $j->{id} and $j->{id} =~ m/\A[0-9a-f]{24}\z/;
            $st->{id} = $j->{id};
            $self->_read($st);
        });
    return $req;
}

# the next piece of the answer: a held read from the byte offset we have
sub _read {
    my ($self, $st) = @_;
    return if $st->{finished};
    $st->{cur} = loop::http(method => 'GET', url => "$self->{url}/agents/tunnel/$st->{id}?from=$st->{from}",
        data => '', headers => $self->_auth(), timeout => $self->{poll_wait} + 10, pin => $self->{pin},
        on_done => sub {
            my ($q) = @_;
            return if $st->{finished};
            return $self->_read($st) if $q->{code} == 204;
            if (defined $q->{error} or $q->{code} != 200) {
                return loop::timer($RETRY, sub { $self->_read($st) }) if ++$st->{errors} < $RETRIES;
                return $self->_end($st, 0, "the hub did not answer the read: "._hub_error($q), undef);
            }
            $st->{errors} = 0;
            my $j = eval {$JSON->decode($q->{body} // '')};
            return $self->_end($st, 0, "the hub's answer to the read is not JSON", undef) unless ref($j) eq 'HASH';
            my $piece = MIME::Base64::decode_base64($j->{data} // '');
            $st->{from} = $j->{next} + 0 if defined $j->{next};
            if (length $piece) {
                if (ref($st->{req}{on_data}) eq 'CODE') { $st->{req}{on_data}->($piece) }
                else { $st->{req}{body} .= $piece }
            }
            return $self->_end($st, $j->{status}, $j->{error}, $j->{headers}) if $j->{done};
            return $self->_read($st);
        });
    return;
}

# the request is over: loop::http's shape (code, error, headers, body), then on_done
sub _end {
    my ($self, $st, $status, $error, $headers) = @_;
    return if $st->{finished};
    $st->{finished} = 1;
    my $req = $st->{req};
    $req->{code} = ($status // 0) + 0;
    $req->{headers} = ref($headers) eq 'HASH' ? $headers : {};
    $req->{error} = defined $error ? $error : (($req->{code} != 200) ? "HTTP status $req->{code}" : undef);
    delete $req->{abort};
    $req->{on_done}->($req) if ref($req->{on_done}) eq 'CODE';
    return;
}

# a request the agent no longer wants: the hub ends it and the host stops the provider's request
sub _cancel {
    my ($self, $st) = @_;
    return unless defined $st->{id};
    loop::http(method => 'DELETE', url => "$self->{url}/agents/tunnel/$st->{id}", data => '',
        headers => $self->_auth(), timeout => 30, pin => $self->{pin}, on_done => sub {});
    return;
}

package remote_tunnel::mail;
# A mailbox of the hub (remote_hub.pm, "The mailboxes"): bytes written to one direction and read from
# the other, by the held reads and the posts of the event loop. write => "down" or "up" is what this
# side writes, read => the other one is what it reads. on_data gets the bytes that come, in order;
# on_close is called once when the other side closed its stream (or the mailbox is gone).
use strict; use warnings;
use JSON::XS ();
use MIME::Base64 ();
use utils ();

our $POLL_WAIT = 20;        # seconds a read is held by the hub before its 204
our $RETRY     = 2;         # seconds before a post or a read is tried again after an error
our $CHUNK     = 256 * 1024;

sub new {
    my ($class, %a) = @_;
    my $url = $a{url} // die "mailbox: the hub's URL is needed\n";
    $url =~ s{/+\z}{};
    my $key = $a{key} // die "mailbox: a key (agent/session) is needed\n";
    die "mailbox: the key is agent/session, '$key'\n"
        unless $key =~ m{\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}/[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}\z};
    for my $d (grep {defined} $a{write}, $a{read}) {
        die "mailbox: a direction is up or down, '$d'\n" unless $d eq 'up' or $d eq 'down';
    }
    return bless {url => $url, token => $a{token} // die("mailbox: the token is needed\n"), pin => $a{pin},
        key => $key, write => $a{write}, read => $a{read}, on_data => $a{on_data}, on_close => $a{on_close},
        keep => $a{keep} ? 1 : 0,
        poll_wait => $a{poll_wait} // $POLL_WAIT, wq => [], sending => undef, posting => 0, closing => 0,
        closed_sent => 0, from => ($a{keep} ? undef : 0), errors => 0, ended => 0, stopped => 0, cur => undef}, $class;
}

sub _auth { my ($self, @more) = @_; return ["Authorization: Bearer $self->{token}", "Accept: application/json", @more] }

sub start { my ($self) = @_; $self->_read if $self->{read}; return $self }

# bytes to the other side, in order (a post at a time, pieces of at most CHUNK)
sub write {
    my ($self, $bytes) = @_;
    return 0 if $self->{closing} or $self->{stopped} or !length($bytes // '');
    push @{$self->{wq}}, $bytes;
    $self->_pump;
    return 1;
}

# the end of what this side writes
sub close_write {
    my ($self) = @_;
    $self->{closing} = 1;
    $self->_pump;
    return;
}

# stop: no more reads or posts, and a read in progress is ended
sub stop {
    my ($self) = @_;
    $self->{stopped} = 1;
    loop::http_abort($self->{cur}, 'stopped') if $self->{cur};
    $self->{cur} = undef;
    return;
}

sub _pump {
    my ($self) = @_;
    return if $self->{posting} or $self->{stopped} or !$self->{write};
    my $body;
    if (@{$self->{wq}}) {
        my $all = join '', @{$self->{wq}};
        my $piece = substr($all, 0, $CHUNK, '');
        $self->{wq} = length($all) ? [$all] : [];
        $self->{sending} = $piece;
        $body = {data => MIME::Base64::encode_base64($piece, '')};
    } elsif ($self->{closing} and !$self->{closed_sent}) {
        $self->{closed_sent} = 1;
        $body = {close => 1};
    } else {
        return;
    }
    $self->{posting} = 1;
    $self->{cur} = loop::http(method => 'POST', url => "$self->{url}/agents/mail/$self->{key}/$self->{write}",
        data => $JSON->encode($body), headers => $self->_auth("Content-Type: application/json"), timeout => 60,
        pin => $self->{pin}, on_done => sub {
            my ($q) = @_;
            $self->{posting} = 0;
            $self->{cur} = undef;
            return if $self->{stopped};
            if (!defined $q->{error} and ($q->{code} // 0) == 413) {
                # too big for the hub: posting it again would not help, so the link ends here
                log::error("mailbox $self->{key}/$self->{write}: the hub refused a piece as too big (HTTP 413): the link ends");
                $self->{wq} = [];
                $self->{sending} = undef;
                $self->stop;
                $self->_end_read;
                return;
            }
            if (defined $q->{error} or $q->{code} != 200) {
                # the piece goes back to the front and is posted again
                if (defined $self->{sending}) { unshift @{$self->{wq}}, $self->{sending}; $self->{sending} = undef }
                $self->{closed_sent} = 0 if $body->{close};
                log::error("mailbox $self->{key}/$self->{write}: the hub did not take it: ".($q->{error} // $q->{code}));
                return loop::timer($RETRY, sub { $self->_pump });
            }
            $self->{sending} = undef;
            $self->_pump;
        });
    return;
}

sub _read {
    my ($self) = @_;
    return if $self->{stopped} or $self->{ended};
    # a kept reader (keep) with no offset yet asks for what the hub keeps: no ?from= at all
    my $from = defined $self->{from} ? "?from=$self->{from}" : '';
    $self->{cur} = loop::http(method => 'GET', url => "$self->{url}/agents/mail/$self->{key}/$self->{read}$from",
        data => '', headers => $self->_auth(), timeout => $self->{poll_wait} + 10, pin => $self->{pin}, on_done => sub {
            my ($q) = @_;
            $self->{cur} = undef;
            return if $self->{stopped};
            return $self->_read if $q->{code} == 204;
            if ($q->{code} == 410) {
                # the hub has no bytes at that offset (it restarted, or the offset is old): a kept reader starts
                # again at what the hub keeps; any other reader ends
                return $self->_end_read unless $self->{keep};
                $self->{from} = undef;
                return $self->_read;
            }
            if (defined $q->{error} or $q->{code} != 200) {
                # a kept reader is never given up: the hub may be down for a while (a redeploy)
                return loop::timer($RETRY, sub { $self->_read }) if $self->{keep} or ++$self->{errors} < 5;
                log::error("mailbox $self->{key}/$self->{read}: the hub does not answer the read: ".($q->{error} // $q->{code}));
                return $self->_end_read;
            }
            $self->{errors} = 0;
            my $j = eval {$JSON->decode($q->{body} // '')};
            return $self->_end_read unless ref($j) eq 'HASH';
            my $piece = MIME::Base64::decode_base64($j->{data} // '');
            $self->{from} = $j->{next} + 0 if defined $j->{next};
            $self->{on_data}->($piece) if length($piece) and ref($self->{on_data}) eq 'CODE';
            return $self->_end_read if $j->{closed};
            return $self->_read;
        });
    return;
}

sub _end_read {
    my ($self) = @_;
    return if $self->{ended};
    $self->{ended} = 1;
    $self->{on_close}->() if ref($self->{on_close}) eq 'CODE';
    return;
}

package remote_tunnel;

# a local socket (a worker's end of a socket pair) and a mailbox, both ways: what the socket writes goes
# to the mailbox, what the mailbox has comes out of the socket. The socket's end ends the stream (close),
# the other side's end closes the socket. %a: url, token, pin, key, write, read, on_close (optional).
sub attach {
    my ($fh, %a) = @_;
    $fh->blocking(0);
    $fh->autoflush(1);
    my $st = {out => '', retry => 0};
    my $mail;
    my $flush;
    $flush = sub {
        $st->{retry} = 0;
        while (length $st->{out}) {
            my $n = syswrite($fh, $st->{out});
            if (!defined $n) {
                last if $! == POSIX::EAGAIN() or $! == POSIX::EWOULDBLOCK();
                $st->{out} = '';   # the socket is gone: what is left is lost
                last;
            }
            substr($st->{out}, 0, $n, '');
        }
        if (length $st->{out} and !$st->{retry}) {
            $st->{retry} = 1;
            loop::timer(0.05, sub { $flush->() });
        }
        return;
    };
    $mail = remote_tunnel::mail->new(%a, on_data => sub {
        $st->{out} .= $_[0];
        $flush->();
    }, on_close => sub {
        # the peer of this socket sees its end of the stream: EOF (its owner closes it then)
        loop::unwatch($fh);
        shutdown($fh, 2);
        close($fh);
        $a{on_close}->() if ref($a{on_close}) eq 'CODE';
    });
    loop::watch($fh, sub {
        my $n = sysread($fh, my $buf, 65536);
        return if !defined $n and ($! == POSIX::EAGAIN() or $! == POSIX::EWOULDBLOCK());
        if (!$n) {
            # the socket's end: the stream ends (its writing side)
            loop::unwatch($fh);
            $mail->close_write if defined $a{write};
            # the link ends after 30 s: the other side has its close by then (a link of a gone agent is stopped at once)
            loop::timer(30, sub { $mail->stop });
            return;
        }
        $mail->write($buf);
    });
    $mail->start;
    return $mail;
}

package remote_tunnel::host;
use strict; use warnings;
use JSON::XS ();
use MIME::Base64 ();
use utils ();

our $POLL_WAIT = 20;      # seconds a poll is held by the hub before its 204
our $RETRY     = 5;       # seconds before the next poll after an error
our $TIMEOUT   = 600;     # seconds a provider's request may take
our $CHUNK     = 256 * 1024;

# endpoint: the provider's base URL (http://host:port, no /v1); key: its API key (may be empty)
sub new {
    my ($class, %a) = @_;
    my $url = $a{url} // die "tunnel host: the hub's URL is needed\n";
    $url =~ s{/+\z}{};
    my $endpoint = $a{endpoint} // die "tunnel host: the provider's endpoint is needed\n";
    $endpoint =~ s{/+\z}{};
    return bless {url => $url, token => $a{token} // die("tunnel host: the token is needed\n"), pin => $a{pin},
        endpoint => $endpoint, key => $a{key} // '', active => {}, served => 0,
        on_refused => $a{on_refused}, stopped => 0, cur => undef}, $class;
}

sub start { my ($self) = @_; $self->_poll; return $self }

# the host ends: no more polls (a poll in progress is ended). The master makes a new host with a new token when
# the hub refuses this one (see on_refused in new)
sub stop {
    my ($self) = @_;
    $self->{stopped} = 1;
    loop::http_abort($self->{cur}, "stopped") if $self->{cur};
    $self->{cur} = undef;
    return;
}

sub _auth { my ($self, @more) = @_; return ["Authorization: Bearer $self->{token}", "Accept: application/json", @more] }

sub _poll {
    my ($self) = @_;
    return if $self->{stopped};
    $self->{cur} = loop::http(method => 'GET', url => "$self->{url}/agents/tunnel/poll", data => '', headers => $self->_auth(),
        timeout => $POLL_WAIT + 10, pin => $self->{pin}, on_done => sub {
            my ($q) = @_;
            $self->{cur} = undef;
            return if $self->{stopped};
            return $self->_poll if $q->{code} == 204;
            if ($q->{code} == 403 and ref($self->{on_refused}) eq 'CODE') {
                # the hub does not know this host's token (a broker restart): the owner asks for a new one, quietly
                $self->stop;
                return $self->{on_refused}->();
            }
            if (defined $q->{error} or $q->{code} != 200) {
                log::error("tunnel host: the hub did not answer the poll: ".($q->{error} // $q->{code}));
                return loop::timer($RETRY, sub { $self->_poll });
            }
            my $job = eval {$JSON->decode($q->{body} // '')};
            if (ref($job) eq 'HASH' and ref($job->{cancel}) eq 'ARRAY') {
                # the agent cancelled these requests: their provider calls stop
                for my $id (@{$job->{cancel}}) {
                    my $st = $self->{active}{$id} or next;
                    log::info("tunnel host: request $id cancelled by its agent");
                    $self->_forget($st);
                }
                return $self->_poll;
            }
            if (ref($job) ne 'HASH' or !defined $job->{id}) {
                log::error("tunnel host: a request the hub sent is not one");
                return loop::timer($RETRY, sub { $self->_poll });
            }
            $self->_serve($job);
            $self->_poll;
        });
    return;
}

# a request of an agent: the provider's answer, posted back in pieces as it comes
sub _serve {
    my ($self, $job) = @_;
    my $id = $job->{id};
    my $method = uc($job->{method} // '');
    my $path = $job->{path} // '';
    if ($id !~ m/\A[0-9a-f]{24}\z/ or ($method ne 'GET' and $method ne 'POST')
        or $path !~ m{\A/v1/[A-Za-z0-9._~/-]{1,200}\z} or $path =~ m{\.\.}) {
        log::error("tunnel host: request refused (not a model request)");
        return $self->_post_end($id, 400, undef, "the request is refused by the host");
    }
    my $st = {id => $id, queue => [], posting => 0, ended => 0, gone => 0, done_sent => 0, status => undef,
        headers => {}, error => undef};
    my @h = ("Accept: application/json", "Content-Type: application/json");
    my $hd = ref($job->{headers}) eq 'HASH' ? $job->{headers} : {};
    for my $k (sort keys %$hd) {
        my $lk = lc $k;
        push @h, "$lk: $hd->{$k}" if $KEEP{$lk} and !ref($hd->{$k}) and $lk ne 'content-type' and $lk ne 'accept';
    }
    if (length $self->{key}) {
        # the key of the provider: the header its API takes (Anthropic's x-api-key, else a bearer token)
        if ($path =~ m{/messages\z}) { push @h, "x-api-key: $self->{key}" }
        else { push @h, "Authorization: Bearer $self->{key}" }
    }
    $self->{active}{$id} = $st;
    $self->{served}++;
    log::info("tunnel host: request $id $method $path");
    $st->{req} = loop::http(method => $method, url => $self->{endpoint}.$path, data => $job->{body} // '',
        headers => \@h, timeout => $TIMEOUT,
        on_data => sub {
            # WWW::Curl::Easy: <data>; Net::Curl::Easy: <handle>, <data> (utils::http's convention)
            my ($ch, $chunk) = @_;
            $chunk //= $ch;
            # curl takes the return value as the bytes written: all of them, or the transfer fails
            return length($chunk) if $st->{gone};
            push @{$st->{queue}}, $chunk;
            $self->_pump_later($st);
            return length($chunk);
        },
        on_done => sub {
            my ($q) = @_;
            return if $st->{gone};
            $st->{ended} = 1;
            $st->{status} = $q->{code};
            $st->{headers} = _keep_headers($q->{headers});
            $st->{error} = ($q->{code} == 0) ? ($q->{error} // 'the provider did not answer') : undef;
            $self->_pump_later($st);
        });
    return;
}

# the headers the agent needs back (rate limits, retry hints): lower-case names, short values
sub _keep_headers {
    my ($h) = @_;
    my %k;
    for my $n (keys %{$h // {}}) {
        next unless $n =~ m/\A(?:retry-after|x-ratelimit-[a-z-]+|anthropic-ratelimit-[a-z-]+|content-type)\z/;
        my $v = $h->{$n};
        $k{$n} = $v if defined $v and length($v) <= 256;
    }
    return \%k;
}

# the next pieces are posted from a timer, not from the provider's own callback: a transfer started
# inside a curl write callback never runs (checked with Net::Curl: the POST is added and not performed)
sub _pump_later {
    my ($self, $st) = @_;
    return if $st->{scheduled};
    $st->{scheduled} = 1;
    loop::timer(0, sub { $st->{scheduled} = 0; $self->_pump($st) });
    return;
}

# post the next piece (all that waits, in pieces of at most $CHUNK), or the end; one post at a time
sub _pump {
    my ($self, $st) = @_;
    return if $st->{posting} or $st->{gone} or $st->{done_sent};
    if (@{$st->{queue}}) {
        my $all = join '', @{$st->{queue}};
        my $piece = substr($all, 0, $CHUNK, '');
        $st->{queue} = length($all) ? [$all] : [];
        $st->{posting} = 1;
        return $self->_post($st, {data => MIME::Base64::encode_base64($piece, '')});
    }
    return unless $st->{ended};
    $st->{done_sent} = 1;
    my $status = $st->{status} || 502;
    $st->{posting} = 1;
    return $self->_post($st, {done => 1, status => $status + 0, headers => $st->{headers},
        (defined $st->{error} ? (error => $st->{error}) : ())});
}

sub _post {
    my ($self, $st, $body) = @_;
    my $id = $st->{id};
    loop::http(method => 'POST', url => "$self->{url}/agents/tunnel/$id/data", data => $JSON->encode($body),
        headers => $self->_auth("Content-Type: application/json"), timeout => 60, pin => $self->{pin}, on_done => sub {
            my ($q) = @_;
            $st->{posting} = 0;
            if (defined $q->{error} or $q->{code} != 200) {
                # 410: the agent cancelled it; anything else: the hub does not take it any more
                log::error("tunnel host: request $id ends: ".($q->{error} // $q->{code}));
                $self->_forget($st);
                return;
            }
            if ($st->{done_sent}) { $self->_forget($st); return }
            $self->_pump($st);
        });
    return;
}

# an answer the host never starts, with an error to the agent
sub _post_end {
    my ($self, $id, $status, $headers, $error) = @_;
    my $st = {id => $id, queue => [], posting => 1, done_sent => 1, gone => 0};
    $self->_post($st, {done => 1, status => $status, error => $error});
    return;
}

# the request is over (or the agent cancelled it): the provider's request is stopped, if it runs
sub _forget {
    my ($self, $st) = @_;
    $st->{gone} = 1;
    loop::http_abort($st->{req}, 'the agent cancelled it') if $st->{req};
    delete $self->{active}{$st->{id}};
    return;
}

1;
