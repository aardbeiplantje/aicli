package ui;
# The web interface (ai.pl --ui): a small HTTP/1.1 server on the event loop,
# headless. Input comes in as POST /message and goes into the queue that
# chat_loop reads (input()); the output of the chat goes out as server-sent
# events (GET /events) through $ai::EVENT_SINK. No thread, no fork, no blocking
# call in a callback: a request is parsed, answered and the connection closed
# (or kept open for the stream), and the turn runs in the main flow.
#
# Every route needs the token that start() makes, in the cookie aicli_token
# (set by GET /?token=...) or in an Authorization: Bearer header. The listen
# address is 127.0.0.1 unless the caller asks for another one.

use strict; use warnings;
no warnings "once"; # the chat variables ($ai::AI_SESSION, $::ABORT) are set by ai.pm
use IO::Socket::IP; # IPv4 and IPv6 (a core module)
use POSIX ();
use Time::HiRes ();
use List::Util ();
use File::Basename ();
use Errno ();
use Socket ();
use IO::Socket::UNIX ();
use MIME::Base64 ();
use Digest::SHA ();  # the WebSocket handshake (a core module)
use live_speech;

our ($listen, $token, $port, $bind, $html_file, $theme_file, $highlight_file, $gate);
our $tls_ctx;  # the TLS context, when the interface is https (--tls-cert and --tls-key)
our $voice;     # the speech recognizer: undef (not checked yet), 'ok' (one of its endpoints answers), 'none' (neither AI_ASR_URL nor AI_ASR_FILE_URL set), 'unreachable'
our @asr_models; # the speech models the recognizer lists (the page's choices for the mic), see _load_asr_models
our %conn;      # fileno => connection
our @clients;   # connections that read the event stream
our %TURN_NOW;   # session => what its running answer has thought and said since the chat was last written (see _turn_note)
our @queue;     # messages waiting for chat_loop
our ($active, %worker, %model_of, %pending_rename, %pending_switch, %restart_on, $models, $ocr_models, $models_at, $OUTBOX, $IDLE, $last_error, $BROKER_SOCKET, $BROKER_ASK); # the master, see below

# a project's name in its account's directory: a letter or digit, then letters, digits, '.', '_' or '-'
our $PROJECT_RE = qr/[A-Za-z0-9][A-Za-z0-9._-]{0,62}/;
our $ACCOUNT_RE = qr/[A-Za-z0-9][A-Za-z0-9_]{0,95}/; # an account: a directory of the root (an account ID is a UUID without its dashes, see auth.pl)
# dash, so no dash in it (an account ID is a UUID without its dashes, see auth.pl)

$IDLE = 900;
$last_error = '';
our $MAX_BODY    = 1_000_000; # bytes of a request body
our $MAX_VOICE   = 20_000_000; # bytes of a recording (16 kHz mono WAV: about 2 minutes)
our $MAX_QUEUE   = 20;        # messages waiting at once
our $MAX_PENDING = 1_000_000; # bytes not yet sent to a client before it is dropped
our ($AGENT_URL, $AGENT_CHECK, %HOST, %HOST_WHY, %HOST_ASK); # the remote projects (see "remote projects" below)

my %STATUS = (
    200 => 'OK', 201 => 'Created', 202 => 'Accepted', 303 => 'See Other', 400 => 'Bad Request',
    401 => 'Unauthorized', 403 => 'Forbidden', 404 => 'Not Found',
    405 => 'Method Not Allowed', 413 => 'Payload Too Large', 415 => 'Unsupported Media Type',
    429 => 'Too Many Requests', 500 => 'Internal Server Error', 502 => 'Bad Gateway',
    409 => 'Conflict', 503 => 'Service Unavailable',
    431 => 'Request Header Fields Too Large', 501 => 'Not Implemented',
);

sub _new_token {
    open(my $fh, '<:raw', '/dev/urandom') or die "ui: no /dev/urandom: $!\n";
    read($fh, my $raw, 16) == 16 or die "ui: short read from /dev/urandom\n";
    close($fh);
    return unpack('H*', $raw);
}

# Listen and print the address with the token. port 0 takes a free port.
sub start {
    my (%o) = @_;
    $bind  = $o{bind} // '127.0.0.1';
    $token = $o{token} // _new_token();
    $gate = $::ORIG_ENV{AI_GATE_SECRET};
    $tls_ctx = $o{tls_cert} ? _tls_context($o{tls_cert}, $o{tls_key}) : undef;
    # an IPv6 address is in brackets in a URL; "::" is any IPv6 address
    $listen = IO::Socket::IP->new(
        LocalHost => $bind, LocalPort => ($o{port} // 8080), Listen => 16,
        ReuseAddr => 1, Proto => 'tcp',
    ) or die "ui: cannot listen on $bind:".($o{port} // 8080).": $!\n";
    $listen->blocking(0);
    $port = $listen->sockport;
    log::notice("web interface listening on $bind port $port");
    $html_file = File::Basename::dirname(__FILE__)."/ai/ui/index.html";
    $theme_file = File::Basename::dirname(__FILE__)."/ai/ui/theme.css";
    $highlight_file = File::Basename::dirname(__FILE__)."/ai/ui/highlight.js";
    loop::watch($listen, \&_accept);
    loop::timer(15, \&_ping);
    $ai::EVENT_SINK = \&publish;
    $active = $ai::AI_SESSION;
    # the broker's socket: named by AI_BROKER_SOCKET, or the one aicli.sh --broker mounts
    $BROKER_SOCKET = $::ORIG_ENV{AI_BROKER_SOCKET} // (-S '/run/aicli-broker/broker.sock' ? '/run/aicli-broker/broker.sock' : undef);
    # the broker's agent listener (the hosts of the bound projects, and the mailboxes of their sessions)
    $AGENT_URL = $::ORIG_ENV{AI_BROKER_AGENT_URL};
    loop::timer($AGENT_CHECK, \&_remote_tick);
    loop::timer($helpers::AUTO_TICK, \&_auto_update_tick);   # the server's automatic updates (helpers.pm)
    $SIG{PIPE} = 'IGNORE'; # a worker that went away is an end of file, not a signal
    _worker_for($active) if defined $active;
    loop::timer(60, \&_idle_check);
    check_voice();
    $log::on_error = sub { publish(failed => {text => ai::web_text($_[0])}) };
    # "any" addresses (0.0.0.0, ::) are not a place to open: the loopback is
    my $shown = ($bind eq '0.0.0.0' or $bind eq '::') ? 'localhost' : $bind;
    my $host = $shown =~ m/:/ ? "[$shown]" : $shown;
    my $scheme = $tls_ctx ? 'https' : 'http';
    print STDERR "aicli web interface: $scheme://$host:$port/?token=$token\n";
    # the phone: an address of this machine it can reach, and a QR code for it
    my $phone = $bind eq '0.0.0.0' ? (_lan_address(4) // '127.0.0.1')
              : $bind eq '::'      ? (_lan_address(6) // '::1') # no global IPv6: the loopback
              : $bind;
    my $phone_host = $phone =~ m/:/ ? "[$phone]" : $phone;
    my $phone_url = "$scheme://$phone_host:$port/?token=$token";
    # behind nginx (compose sets AI_PUBLIC_DOMAIN): the public address is the one to open
    my $public = $::ORIG_ENV{AI_PUBLIC_DOMAIN};
    my $public_url = defined $public && length $public ? "https://$public/?token=$token" : undef;
    print STDERR "aicli web interface (public): $public_url\n" if defined $public_url;
    print STDERR "aicli web interface on the phone: $phone_url\n" if !defined $public_url and $phone ne $shown;
    _qr($public_url // $phone_url);
    return $port;
}

# The address of this machine for a phone on the local network, of the family
# given (4 or 6): IPv4 from /proc/net/fib_trie, a private one first; IPv6 from
# /proc/net/if_inet6, a global one (not fe80::, not the loopback). undef when
# there is none (Linux only).
sub _lan_address {
    my ($family) = @_;
    $family //= 4;
    if($family == 6){
        open(my $fh, '<', '/proc/net/if_inet6') or return undef;
        my @addr;
        while(my $l = <$fh>){
            my ($hex) = $l =~ m/^([0-9a-f]{32})\s/ or next;
            my $a = join(':', $hex =~ m/(....)/g);
            next if $a =~ m/^fe80/i or $a eq '0000:0000:0000:0000:0000:0000:0000:0001';
            push @addr, $a;
        }
        close($fh);
        return $addr[0];
    }
    open(my $fh, '<', '/proc/net/fib_trie') or return undef;
    my ($prev, @addr, $private);
    while(my $l = <$fh>){
        if($l =~ m{/32 host LOCAL} and defined $prev and $prev =~ m/\|-- (\d+\.\d+\.\d+\.\d+)/){
            my $a = $1;
            next if $a =~ m/^127\./;
            push @addr, $a;
            $private //= $a if $a =~ m/^(?:10\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.)/;
        }
        $prev = $l;
    }
    close($fh);
    return $private // $addr[0];
}

# The QR code of an address, in the terminal, from qrencode (the dev image has
# it). Run as a child through the loop, like any program.
sub _qr {
    my ($url) = @_;
    my ($out, $exit) = utils::fork_run(sub {
        exec('qrencode', '-t', 'ANSIUTF8', '-m', '2', $url) or POSIX::_exit(127);
    }, timeout => 10);
    if(defined $exit and $exit == 0 and length($out // '')){
        print STDERR $out;
    } else {
        print STDERR "(no QR code: qrencode is not installed or failed)\n";
    }
    return;
}

sub stop {
    for my $cn (values %conn) { _close($cn) }
    loop::unwatch($listen) if $listen;
    close($listen) if $listen;
    undef $listen;
    _stop_all();
    $ai::EVENT_SINK = undef;
    $log::on_error = undef;
    return;
}

# The worker side (worker.pm, one per session): the model list and the model choice
# are work for the chat's own flow, so they go through the queue like the messages
# and run where the HTTP waits are allowed.

# the models event of the list the chat has now (the data of the event)
# the page's choices for the chat: the models the chat can talk to (not the server's image, speech, 3D, ... models)
sub _models_data {
    return {
        current => ai::current_label(),
        list    => [grep {!defined ai::chat_model_error($_)} map {ai::model_label($_)} @ai::ALL_MODELS],
        ocr     => [ai::ocr_models()], # the settings offer a choice when there is more than one
    };
}

# the models of every provider, to the page; refresh asks the providers again
sub _send_models {
    my ($refresh) = @_;
    my ($pairs, $errors);
    if($refresh or !@ai::ALL_MODELS){
        ($pairs, $errors) = ai::all_models();
    } else {
        ($pairs, $errors) = (\@ai::ALL_MODELS, []);
    }
    log::error("no model list from $_") for @$errors;
    publish(models => _models_data());
    return;
}

# the page chose a model: the provider and the model of the session change
sub _switch_model {
    my ($choice) = @_;
    my $ok = eval {
        my $pairs = @ai::ALL_MODELS ? \@ai::ALL_MODELS : (ai::all_models())[0];
        my $pair = ai::choice_pair($choice, $pairs);
        my $err = ai::set_model(@$pair);
        die $err if defined $err;
        1;
    };
    if(!$ok){
        my $msg = $@ // 'unknown error';
        $msg =~ s/\s+\z//;
        log::error("could not switch the model: $msg");
    }
    publish(state => _state());
    _send_models(0);
    return;
}

# The next input for chat_loop (the worker's): a text message as it is, a
# recording first written down and recognized (here, in the main flow: the
# recognizer is waited for, a request must not wait). The text goes to the chat
# as soon as it is ready. A "/" line is refused by the worker, not sent here.

# A revert of the chat while a turn runs: the turn is cancelled (as the stop is, see worker.pm), and the last n
# exchanges come out once it has ended, before the next input is taken (_apply_rewind, at the start of input).
our $PENDING_REWIND;

# the last n exchanges are taken out of the chat, and the page shows its history again
sub _rewind {
    my ($n) = @_;
    my @gone = eval {ai::rewind_chat($n)};
    my $err = $@;
    if (!@gone) {
        # said, not silent: the page shows the whole conversation, the model's chat can begin later
        $err =~ s/\s+\z//;
        publish(failed => {text => length($err) ? "not reverted: $err" : "nothing to revert: this exchange is not in the model's chat any more"});
        return;
    }
    publish(history => _history_data($ai::AI_SESSION));
    return;
}

sub _apply_rewind {
    return unless defined $PENDING_REWIND;
    my $n = $PENDING_REWIND;
    undef $PENDING_REWIND;
    _rewind($n);
    return;
}

sub input {
    return sub {
        _apply_rewind(); # a revert asked while the last turn ran: its exchanges go before the next input is taken
        while(1){
            loop::run(sub { @queue or !$::LOOP });
            return unless $::LOOP;
            my $item = shift @queue;
            if(ref $item eq 'HASH' and $item->{job_turn}){
                return $item; # chat_loop runs a turn for the results of the jobs
            }
            if(ref $item eq 'HASH' and $item->{restart}){
                return $item; # chat_loop makes the failed request again
            }
            if(ref $item eq 'HASH' and $item->{redo}){
                return $item; # chat_loop makes the last request again, its answer taken out
            }
            if(ref $item eq 'HASH' and exists $item->{models}){
                _send_models(1);
                next;
            }
            if(ref $item eq 'HASH' and exists $item->{model}){
                _switch_model($item->{model});
                next;
            }
            return $item unless ref $item;
            my $text = _recognize($item->{audio}, $item->{asr}, $item->{lang});
            next unless defined $text and length $text;
            ai::emit(heard => {text => $text});
            return $text;
        }
    };
}

sub _recognize {
    my ($wav, $asr, $lang) = @_; # $asr: the speech model, $lang: the language, the account chose (undef: the defaults)
    # no sound (a click on the mic and off again): the recognizer would make up a word for it ("you")
    if(ai::wav_quiet($wav)){
        ai::emit(notice => {text => 'nothing heard'});
        return undef;
    }
    my $file = "$ai::AI_SESSION_DIR/voice-web.wav";
    open(my $fh, '>:raw', $file) or do { log::error("cannot write $file: $!"); return undef };
    print {$fh} $wav;
    close($fh);
    my $text = ai::transcribe($file, $asr, $lang);
    unlink($file);
    check_voice() unless defined $text and length $text;
    return $text;
}

sub queued { return scalar @queue }

# --- the broker (broker.pl): the agents of the users (remote_hub.pm) ---
# The master asks the broker over its socket, in a child of the loop (the request waits for
# the broker's answer: the loop must not). The answer comes to a callback.

# is there a broker to ask (the socket, or the tests' stand-in)
sub broker_configured { return ($BROKER_ASK or length($BROKER_SOCKET // '')) ? 1 : 0 }

# $wait: the seconds the answer may take (a call of a tool may queue for an agent, then run)
sub _broker_ask {
    my ($req, $cb, %o) = @_;
    return $BROKER_ASK->($req, $cb) if $BROKER_ASK; # tests
    my $socket = $BROKER_SOCKET;
    return $cb->({ok => JSON::XS::false(), error => "no broker: the web interface was started without one (aicli.sh --broker)"})
        unless length($socket // '');
    loop::spawn(sub {
        my $line = eval {
            my $c = IO::Socket::UNIX->new(Peer => $socket, Type => Socket::SOCK_STREAM())
                or die "the broker is not reachable: $!\n";
            print {$c} $::JSON->encode($req)."\n";
            my $l = <$c>;
            close($c);
            die "the broker gave no answer\n" unless defined $l;
            $l;
        };
        if (defined $line) {
            print $line;
        } else {
            my $why = $@ // 'unknown error';
            $why =~ s/\s+\z//;
            print $::JSON->encode({ok => JSON::XS::false(), error => $why});
        }
    }, timeout => $o{wait} // 120, on_done => sub {
        my ($out) = @_;
        my $r = eval {$::JSON->decode($out // '')};
        $r = {ok => JSON::XS::false(), error => "the broker answered nothing usable"} unless ref($r) eq 'HASH';
        $cb->($r);
    });
    return;
}

# --- remote projects: a project may run on an agent of its account (remote_chat.pm, remote_bind.pm) ---
# The agent runs the project's sessions (its files, its bash, its jobs). This master keeps the page's copy of
# each conversation (the mirror, remote_bind.pm). An account with a project on an agent has a host here: the
# master serves the account's model requests itself (remote_tunnel::host, with this server's provider), with a
# token the broker makes for it (host_token). The broker's agent listener is AI_BROKER_AGENT_URL.
require remote_bind;
require remote_chat;
require helpers;   # the helpers of a project (helpers.pm): their tasks, their places, their reports
require helper_files;   # the files between a helper and its chat (helper_files.pm)
require health;        # the health panel's figures from the inference server (health.pm)
# the broker's agent listener, the masters' hosts (%HOST, by account) and their last reasons: declared at the top
$AGENT_CHECK = 15;   # seconds between the checks of the remote sessions' agents and of the hosts

# the bound agent of a project (its name), or undef: this server
sub _agent_of_project {
    my ($rel) = @_;
    return undef unless defined $rel and length $rel and defined $ai::BASE_DIR;
    return remote_bind::agent_of($ai::BASE_DIR, $rel);
}

# the agents of an account, from the broker: $cb->(\@agents) (each {name, online, started, ...}), or $cb->(undef, why)
# Each successful answer is kept per account ({at, on, known}): the helpers' row shows a place as offline when it is not online there.
our (%AGENTS_SEEN, %AGENTS_ASKED);   # account => the last answer; account => when it was last asked for the page (see _agents_seen_for)
sub _agents_of {
    my ($account, $cb) = @_;
    _broker_ask({op => 'agents', user => $account}, sub {
        my ($r) = @_;
        return $cb->(undef, $r->{error} // 'the broker gave no agents') unless $r->{ok};
        my $agents = $r->{agents} // [];
        my %on = map {($_->{name} => 1)} grep {$_->{online}} @$agents;
        my %known = map {($_->{name} => 1)} @$agents;
        my $was = $AGENTS_SEEN{$account};
        my $key = sub { my ($a) = @_; join("\0", (sort keys %{$a->{on}}), '', sort keys %{$a->{known}}) };
        my $stale = !_agents_fresh($account);
        my $new = $AGENTS_SEEN{$account} = {at => time(), on => \%on, known => \%known};
        publish_helpers() if $stale or $key->($was) ne $key->($new);   # the row's offline marks follow the answer
        $cb->($agents);
    });
    return;
}

# the account's last answer about its agents when it is fresh (not older than 3 x $AGENT_CHECK, at least 60 s), else undef
sub _agents_fresh {
    my ($account) = @_;
    my $seen = defined $account ? $AGENTS_SEEN{$account} : undef;
    return undef unless $seen and time() - $seen->{at} <= List::Util::max(60, 3 * $AGENT_CHECK);
    return $seen;
}

# the answer about the agents of a project's account, asked for the page when a helper of the project runs on an agent and the
# answer is not fresh. One question in flight per account, and not again within $AGENT_CHECK seconds (a broker that does not
# answer is not asked every tick). The page is drawn again when the answer comes.
sub _agents_seen_for {
    my ($acct, $rel) = @_;
    my $owner = _project_account($rel // '');
    return undef unless defined $owner and (!defined $acct or $owner eq $acct);
    return $AGENTS_SEEN{$owner} if _agents_fresh($owner);
    return $AGENTS_SEEN{$owner} unless grep {length((helpers::place_of($_) // ''))} @{_project_sessions($rel)};
    return $AGENTS_SEEN{$owner} if time() - ($AGENTS_ASKED{$owner} // 0) < $AGENT_CHECK;
    $AGENTS_ASKED{$owner} = time();
    _agents_of($owner, sub {});   # it draws the row when something changed
    return $AGENTS_SEEN{$owner};
}

# the master's host of an account: its token from the broker, and the host that serves the account's model requests
# with this server's provider. $cb->() when it runs, $cb->($why) when it cannot. A host that runs is kept.
sub _host_for {
    my ($account, $cb) = @_;
    $cb //= sub {};
    my $why = !length($AGENT_URL // '') ? "the broker's agent URL is not set (AI_BROKER_AGENT_URL)"
        : !length($ai::MAIN_ENDPOINT // '') ? 'this server has no provider endpoint for the chats on agents'
        : undef;
    if (!defined $why and $HOST{$account}) { return $cb->() }
    if (defined $why) {
        log::audit("remote host of $account: $why") if ($HOST_WHY{$account} // '') ne $why;
        $HOST_WHY{$account} = $why;
        return $cb->($why);
    }
    # one request in flight per account: the others wait for its answer (a second token would replace the first)
    if ($HOST_ASK{$account}) { push @{$HOST_ASK{$account}}, $cb; return }
    $HOST_ASK{$account} = [$cb];
    _broker_ask({op => 'host_token', user => $account}, sub {
        my ($r) = @_;
        my $waiting = delete $HOST_ASK{$account} // [];
        my $error = _host_made($account, $r);
        for my $w (@$waiting) { defined $error ? $w->($error) : $w->() }
        return;
    });
    return;
}

# the answer to host_token: the account's host is up (undef) or why not (the error text)
sub _host_made {
    my ($account, $r) = @_;
    my $error = (!$r->{ok} or !length($r->{token} // '')) ? ($r->{error} // 'the broker gave no host token') : undef;
    if (defined $error) {
        log::audit("remote host of $account: $error") if ($HOST_WHY{$account} // '') ne $error;
        $HOST_WHY{$account} = $error;
        return $error;
    }
    return undef if $HOST{$account};
    require remote_tunnel;
    my $host = remote_tunnel::host->new(url => $AGENT_URL, token => $r->{token}, endpoint => $ai::MAIN_ENDPOINT,
        key => do { no warnings 'once'; $ai::MAIN_KEY } // '', on_refused => sub { _host_refused($account) });
    $HOST{$account} = {token => $r->{token}, host => $host};
    delete $HOST_WHY{$account};
    $host->start;
    log::audit("remote host of $account is up");
    return undef;
}

# the broker refused the host's token (it restarted and lost it): the host is made again, with a new token
sub _host_refused {
    my ($account) = @_;
    delete $HOST{$account};
    log::audit("remote host of $account: the broker refused its token; a new one is asked");
    _host_for($account);
    return;
}

# a remote session's worker gets its socket to the agent: once the account's host runs and the agent is connected.
# The agent's start is kept with the worker (a restart of the agent ends the session, see _remote_tick). Until
# then the worker's messages wait (_send_to); the server's copy of the chat goes first.
sub _remote_connect {
    my ($name, $rel, $account, $agent) = @_;
    # a chat too big to copy does not start there: the agent would begin an empty one, and its copy would replace this
    # one. (At the next step of the loop: the caller still puts its message in the worker's queue)
    my $size = -s "$ai::SESSIONS_DIR/$name/chat" // 0;
    if ($size > $remote_bind::MIRROR_MAX) {
        my $mb = int($remote_bind::MIRROR_MAX / 1048576);
        loop::timer(0, sub { _worker_gone($name, "the chat is too long to run on the agent $agent (over $mb MB): "
            ."start a new session, or run the project on this server") });
        return;
    }
    _host_for($account, sub {
        my ($why) = @_;
        my $w = $worker{$name};
        return unless $w and $w->{remote} and !$w->{fh};
        return _worker_gone($name, "the chat cannot run on the agent $agent: $why") if defined $why;
        _agents_of($account, sub {
            my ($agents, $err) = @_;
            $w = $worker{$name};
            return unless $w and $w->{remote} and !$w->{fh};
            return _worker_gone($name, "the agent $agent is not reachable now: $err") unless defined $agents;
            my ($a) = grep {$_->{name} eq $agent} @$agents;
            return _worker_gone($name, "the agent $agent is not connected; start it with ai.pl --agent")
                unless $a and $a->{online};
            my ($page, $link) = remote_chat::open_session(url => $AGENT_URL, token => $HOST{$account}{token},
                agent => $agent, session => $name, project => $rel);
            $w->{fh} = $page;
            $w->{link} = $link;
            $w->{reopened} = 1;
            $w->{buf} = '';
            $w->{started} = $a->{started} // 0;
            loop::watch($page, sub { _worker_read($name) });
            my $copy = eval {remote_bind::files_of("$ai::SESSIONS_DIR/$name")} // {};
            # the model of the session: the one the server keeps for it, else the server's own (the device has none)
            my $model = _server_model($name) // $ai::SESSION_MODEL;
            _send_to($name, {mirror_in => $copy, (defined $model ? (model => $model) : ())});
            # the account's settings and the session's thinking level: the agent's copies (a change is sent later)
            _send_to($name, {account => ai::account_read($account)});
            my $thinking = _server_thinking($name);
            _send_to($name, {thinking => $thinking}) if defined $thinking;
            my @early = @{$w->{early} // []};
            $w->{early} = [];
            _send_to($name, $_) for @early;
            log::audit("session $name runs on the agent $agent of $rel");
        });
    });
    return;
}

# the model id a session keeps on the server (its file "model"), or undef
sub _server_model {
    my ($name) = @_;
    open(my $fh, '<', "$ai::SESSIONS_DIR/$name/model") or return undef;
    my $m = <$fh>;
    close($fh);
    return undef unless defined $m;
    $m = ai::clean_model_name($m);
    return length($m) ? $m : undef;
}

# the thinking level the server keeps for a session (its file "thinking": /thinking sets it), or undef for the default
sub _server_thinking {
    my ($name) = @_;
    my $t = ai::slurp("$ai::SESSIONS_DIR/$name/thinking") // return undef;
    $t =~ s/\s+//g;
    return length($t) ? $t : undef;
}

# the thinking level of a session kept in the server's copy of the session (its file "thinking", as the worker keeps it)
sub _thinking_kept {
    my ($name, $level) = @_;
    my $file = "$ai::SESSIONS_DIR/$name/thinking";
    if ($level eq 'default') {
        return unless -e $file;
        unlink($file) or log::audit("session $name: its thinking file cannot be removed: $!");
        return;
    }
    eval {ai::spew($file, $level); 1} or log::audit("session $name: its thinking cannot be kept: ".(($@ // '') =~ s/\s+\z//r));
    return;
}

# a model the page chose for a session on an agent: the server keeps it (its files, with this server's provider,
# which is what the next open of the session starts with) and the running device takes it (no list of its own)
sub _remote_model_set {
    my ($name, $id) = @_;
    my $why = ai::chat_model_error("$ai::MAIN_PROVIDER/$id");
    return $why if defined $why;
    my $dir = "$ai::SESSIONS_DIR/$name";
    my $ok = eval { ai::spew("$dir/model", $id); ai::spew("$dir/provider", $ai::MAIN_PROVIDER); 1 };
    return undef if $ok;
    (my $err = $@ // 'unknown error') =~ s/\s+\z//;
    return $err;
}

# the worker of a session that runs on an agent: no process here; its socket is made by _remote_connect
sub _remote_worker_for {
    my ($name, $rel, $agent) = @_;
    my ($account) = $rel =~ m{\A([^/]+)/} or return undef;
    my $w = {remote => $agent, fh => undef, buf => '', busy => 0, pending => 0, seen => time(), closing => 0, early => []};
    $worker{$name} = $w;
    _remote_connect($name, $rel, $account, $agent);
    return $worker{$name};
}

# an idle worker ends now (its socket closes, a local one is reaped): the next message starts it again, where the
# project runs then
sub _end_worker {
    my ($name) = @_;
    my $w = delete $worker{$name} or return;
    if ($w->{fh}) {
        loop::unwatch($w->{fh});
        close($w->{fh}) or log::audit("session $name: closing its socket: $!");
    }
    waitpid($w->{pid}, 0) if $w->{pid};
    return;
}

# a project's binding to an agent (or to this server, with an empty name), and its idle sessions end. A busy
# session refuses it (409). Returns (code, error) on a refusal, else ().
sub _set_project_agent {
    my ($rel, $agent) = @_;
    # a helper's session is not the project's chat: its task does not refuse the binding, and the binding does not end it
    my @sessions = grep {!ai::helper_info($_)} @{_project_sessions($rel)};
    return (409, "a session of '$rel' is busy: wait for its answer first")
        if grep {$worker{$_} and ($worker{$_}{busy} or $worker{$_}{pending})} @sessions;
    my $err = remote_bind::set_agent($ai::BASE_DIR, $rel, $agent);
    return (500, "could not keep where '$rel' runs: $err") if defined $err;
    _end_worker($_) for @sessions;
    _host_for(_project_account($rel)) if length $agent;
    return;
}

# the automatic updates of the older agents: the first check a minute after the start, then each minute (helpers.pm)
sub _auto_update_tick {
    helpers::auto_update_tick();
    loop::timer($helpers::AUTO_TICK, \&_auto_update_tick);
    return;
}

# the time passes for the remote sessions: an agent that is gone, or that started again (its sessions are gone with
# its old process), ends the session on the page; the hosts of the bound accounts are kept (or made again)
sub _remote_tick {
    my %by;
    for my $name (sort keys %worker) {
        my $w = $worker{$name};
        next unless $w->{remote} and $w->{fh};
        push @{$by{_project_account(ai::session_project($name) // '') // ''}}, $name;
    }
    for my $account (sort keys %by) {
        _agents_of($account, sub {
            my ($agents, $err) = @_;
            return unless defined $agents;   # the broker did not answer: no session ends for that
            for my $name (@{$by{$account}}) {
                my $w = $worker{$name} or next;
                next unless $w->{remote} and $w->{fh};
                my ($a) = grep {$_->{name} eq $w->{remote}} @$agents;
                # an agent that updates itself (helpers.pm): the session ends with a note, not as a failure
                my $auto = helpers::auto_updating($w->{remote});
                if (!$a or !$a->{online}) {
                    _worker_gone($name, $auto ? "the agent $w->{remote} updates itself, which takes a few minutes: a message after that continues here"
                        : "the agent $w->{remote} is not connected: the session ended (start the agent with ai.pl --agent)");
                } elsif (($a->{started} // 0) != $w->{started}) {
                    _worker_gone($name, $auto ? "the agent $w->{remote} updates itself, which takes a few minutes: a message after that continues here"
                        : "the agent $w->{remote} started again: the session ended (its next message starts it again)");
                }
            }
        });
    }
    # the page's accounts: their agents are asked when the page's project has a helper on one (the row's offline marks)
    _agents_seen_for($_->{account}, _active_rel() // '') for @clients;
    # the hosts: each account with a project on an agent has one (a refused or lost one is made again)
    for my $account (sort keys %{remote_bind::accounts_bound($ai::BASE_DIR)}) {
        _host_for($account) unless $HOST{$account};
    }
    loop::timer($AGENT_CHECK, \&_remote_tick);
    return;
}

# --- the master: one worker process per session (worker.pm) --------------------
# This process is the master: the HTTP interface, the token and the event stream.
# Each session that is used has a worker, a process of its own with its chat
# (worker::serve), and a socket to the master. Messages go to the worker of the
# active session, the one the page shows. The others run on: a busy one shows as
# busy in the list, its failures reach the page, and its conversation is read back
# when the page switches to it.


# an event of the stream as text
sub _frame {
    my ($type, $data) = @_;
    return "event: $type\ndata: ".$::JSON->encode($data // {})."\n\n";
}

# the state of the page: the active session, and what its worker says
# the tool calls of a session and the seconds they took, from its usage file (see ai::tool_stat)
sub _tool_totals {
    my ($name) = @_;
    my ($calls, $secs) = (0, 0);
    if (length($name // '') and open(my $fh, '<:raw', "$ai::SESSIONS_DIR/$name/usage")) {
        local $/;
        my $u = eval {JSON::XS::decode_json(scalar <$fh>)};
        close($fh);
        for my $t (ref($u) eq 'HASH' && ref($u->{tools}) eq 'HASH' ? values %{$u->{tools}} : ()) {
            $calls += $t->{calls} // 0;
            $secs  += $t->{seconds} // 0;
        }
    }
    return {tools => $calls, seconds => $secs + 0};
}

# the account whose locale settings the page shows and keeps: the one of the active session's project. undef when the
# page has no session of an account (none active, the root, or another account's session)
sub _locale_of {
    my ($acct) = @_;
    return undef unless defined $active;
    my $rel = _active_rel();
    return undef unless defined $rel and _owns($acct, $rel);
    my $owner = _project_account($rel);
    return (defined $owner and defined ai::locale_file($owner)) ? $owner : undef;
}

# the device's position of that account while it is fresh, with its age in seconds (null when there is none)
sub _position_data {
    my ($acct) = @_;
    my $owner = _locale_of($acct);
    return undef unless defined $owner;
    my $fix = ai::position_of($owner) or return undef;
    return {lat => $fix->{lat}, lon => $fix->{lon}, accuracy => $fix->{accuracy}, age => time() - $fix->{time}};
}

# the locale settings of that account, as kept (null when there is none to show), with the default the speech
# language has (its placeholder on the page: en, or AI_ASR_LANGUAGE) and the thinking's (AI_THINKING, '' for the
# server's own)
sub _locale_data {
    my ($acct) = @_;
    my $owner = _locale_of($acct);
    return undef unless defined $owner;
    return {%{ai::locale_settings($owner)}, speech_language_default => ai::asr_language(),
        thinking_default => ai::thinking_norm($::ORIG_ENV{AI_THINKING}) // '',
        vision_model_default => "the chat's model",
        ocr_model_default => $::ORIG_ENV{AI_OCR_MODEL} // '',
        agent_model_default => "the main chat's model",
        asr_model_default => ai::model_setting('asr_model', 'AI_ASR_MODEL')};
}

sub _master_state {
    my ($acct) = @_;
    # another account's session is not named to this one
    if (!_visible($acct, _active_rel())) {
        return {session => '', project => '', model => '', busy => \0, queued => 0, voice => $voice // 'unknown'};
    }
    my $name = $active // '';
    my $w = $worker{$name};
    return {
        session => $name,
        project => (length($name) ? (ai::session_project($name) // '') : ''), # account/project, for the page's line
        locale  => _locale_data($acct), # the units and the place of the account (the page's settings)
        position => _position_data($acct), # the device's position, while it is fresh (the page's "use my position")
        speech  => _speech_data($acct), # the mic's speech model: the account's choice, the default, the recognizer's list
        model   => $model_of{$name} // '',
        thinking => (length($name) ? ai::thinking_session("$ai::SESSIONS_DIR/$name") : ''), # the session's own ('' the default): the menu
        tools   => _tool_totals($name), # the session's tool calls and their time (the page's header)
        busy    => ($w && $w->{busy}) ? \1 : \0,
        queued  => $w ? $w->{pending} : 0,
        voice   => $voice // 'unknown',
        # a rename the model asked for, done when its answer is over (the page shows it at a refresh)
        restart => ($restart_on{$name} ? 1 : 0), # the session's last request failed: the page offers a restart
        jobs    => ($w && $w->{joblist}) ? $w->{joblist} : {list => [], now => time()}, # the page's status of the jobs
        # the agent the active session's project runs on ('' this server): the page's "runs on" menu
        project_agent => (length($name) ? (_agent_of_project(ai::session_project($name)) // '') : ''),
        (defined $pending_rename{$name} ? (rename => $pending_rename{$name}) : ()),
        (defined $pending_switch{$name} ? (switch => $pending_switch{$name}) : ()),
    };
}

sub _busy_list {
    my ($acct) = @_;
    return [sort grep {$worker{$_}{busy} and _visible($acct, ai::session_project($_))} keys %worker];
}

sub _models_out {
    return {current => $model_of{$active // ''} // '', list => $models // [], ocr => $ocr_models // []};
}

# the sessions to choose from: the list, the active one, the busy ones
sub _sessions_data {
    my ($acct) = @_;
    my $seen = _visible($acct, _active_rel());
    return {
        current  => $seen ? ($active // '') : '',
        list     => [grep {_visible($acct, $_->{project}) and !helpers::deleting($_->{name})} @{ai::session_choices()}],
        busy     => _busy_list($acct),
        project  => ($seen && defined $active) ? ai::session_project($active) : '',
        # the root first, for the local operator only
        projects => [(defined $acct ? () : ('')), grep {_visible($acct, $_)} @{ai::project_dirs()}],
    };
}

# the conversation of a session as the page shows it: what the user typed, what the model
# answered, and its tool calls with their results (not summaries), the last $HISTORY_MAX items
our $HISTORY_MAX = 200;
our $HISTORY_BYTES = 400 * 1024; # what the history may take in the page's stream
our $ITEM_TEXT_MAX = 65536;      # characters of one text of the history (the chat keeps the rest)
our $EVENT_MAX = 500_000;        # bytes of an event sent to the page before its long texts are cut
our $EVENT_TEXT_MAX = 200_000;   # characters kept of such a text

# a text of the history that is too long for the page is cut
sub _clip_history_item {
    my ($item) = @_;
    for my $key (qw(text result full)) {
        next unless defined $item->{$key} and length($item->{$key}) > $ITEM_TEXT_MAX;
        $item->{$key} = substr($item->{$key}, 0, $ITEM_TEXT_MAX)."\n(cut: the chat has the rest)";
    }
    return;
}

# the results of the tool calls of timeline entries, by the answer that made them: {entry => {call id => content}}
sub _results_of {
    my ($ents) = @_;
    my (%res, $scope);
    for my $e (0 .. $#$ents) {
        my $m = $ents->[$e]{m};
        if (($m->{role} // '') eq 'assistant') { $scope = $res{$e} = {}; next }
        next unless ($m->{role} // '') eq 'tool' and defined $m->{tool_call_id} and $scope;
        $scope->{$m->{tool_call_id}} = $m->{content} // '';
    }
    return \%res;
}

# the items the page shows for one timeline entry, as cheap descriptors: {kind => user|answer|tool, e, j (the call)}
sub _describe_entry {
    my ($ents, $e) = @_;
    my $m = $ents->[$e]{m};
    return ({kind => 'ocr', e => $e}) if _job_ocr($m); # a job's OCR text: a block of its own (not a message)
    return ({kind => 'user', e => $e}) if ai::is_user_input($m);
    return () unless ($m->{role} // '') eq 'assistant';
    my @d;
    push @d, {kind => 'answer', e => $e} if length($m->{content} // '');
    push @d, {kind => 'tool', e => $e, j => $_} for 0 .. $#{$m->{tool_calls} // []};
    return @d;
}

# a job's OCR text in the chat: the job's message "[job J1 (ocr): done]" and the result (ai::ocr_result). {name, engine, text}, or none
sub _job_ocr {
    my ($m) = @_;
    return unless ($m->{role} // '') eq 'user';
    my ($r) = ($m->{content} // '') =~ m/\A\[job J\d+ \(ocr\): done\]\n(.*)\z/s or return;
    my ($name, $engine, $text) = tools::ocr_split($r) or return;
    return {name => ai::web_text($name), engine => ai::web_text($engine), text => ai::web_text($text)};
}

# one item from its descriptor (reads the files a tool line shows: only what is sent is drawn)
sub _render_desc {
    my ($x, $ents, $res, $meta, $root, $job_file, $dir) = @_;
    my $m = $ents->[$x->{e}]{m};
    if ($x->{kind} eq 'ocr') {
        my $o = _job_ocr($m) // {};
        return {role => 'ocr', %$o};
    }
    if ($x->{kind} eq 'user') {
        # the talk with a helper that a message carries (helpers::note_for_chat) is a note of the message, not its text
        my ($text, @notes) = defined $m->{content} ? helpers::strip_notes($m->{content}) : (undef);
        my $item = {role => 'user', text => $text};
        $item->{notes} = [@notes] if @notes;
        # the pictures the message names (its upload line) are shown with it, as they were when they came: the files that are there
        if (defined $root) {
            my @pics;
            for my $rel (ai::uploaded_names($m->{content})) {
                my $file = "$root/$rel";
                next unless -f $file and !-l $file and tools::_image_type(tools::_read_bytes($file, 16));
                push @pics, {path => $rel, v => tools::file_version($root, $rel)};
            }
            $item->{files} = \@pics if @pics;
        }
        return $item;
    }
    if ($x->{kind} eq 'answer') {
        my $out = {role => 'assistant', text => $m->{content}};
        my $mm = $meta->{$x->{e}};
        if ($mm) {
            $out->{thinking} = $mm->{thinking} if length $mm->{thinking};
            $out->{usage} = $mm->{usage} if length $mm->{usage};
        }
        return $out;
    }
    my $tc = $m->{tool_calls}[$x->{j}];
    return _tool_item($tc, ($res->{$x->{e}} // {})->{$tc->{id} // ''}, $root, $job_file, $dir);
}

# The page's plan for a session: the items the page can show, as descriptors, and what drawing them needs. Nothing is
# drawn here. The timeline (ai::chat_timeline) has each message once, the archive's and the chat's; the answers' meta
# is matched by the index in the chat (ai::meta_of's rule), else by the answer's key, the lines of one key in order.
sub _history_plan {
    my ($name) = @_;
    my $dir  = "$ai::SESSIONS_DIR/".($name // '');
    my $plan = {name => $name, dir => $dir, ents => [], res => {}, meta => {}, items => [], root => undef, job_file => {}};
    return $plan unless defined $name and -f "$dir/chat";
    my @ents = eval {ai::chat_timeline($dir)};
    if ($@) { log::error("the history of $name: $@"); return $plan }
    $plan->{ents} = \@ents;
    $plan->{root} = _project_dir($name);
    $plan->{job_file} = jobs::files_in($dir); # the files of the session's jobs: a job's start call has its picture
    $plan->{res} = _results_of(\@ents);

    my @lines = ai::meta_lines($dir);
    my (%by_index, %used, %queue);
    for my $n (0 .. $#lines) { push @{$by_index{$lines[$n]{i}}}, $n }
    my (%pick, %answer_key);
    for my $e (0 .. $#ents) {
        next unless ($ents[$e]{m}{role} // '') eq 'assistant';
        my $key = $answer_key{$e} = ai::_answer_key($ents[$e]{m}{content});
        next unless defined $ents[$e]{chat_index};
        my ($n) = grep {!$used{$_} and $lines[$_]{k} eq $key} reverse @{$by_index{$ents[$e]{chat_index}} // []};
        next unless defined $n;
        $used{$n} = 1;
        $pick{$e} = $n;
    }
    for my $n (0 .. $#lines) { push @{$queue{$lines[$n]{k}}}, $n unless $used{$n} }
    for my $e (0 .. $#ents) {
        next unless ($ents[$e]{m}{role} // '') eq 'assistant';
        my $n = exists $pick{$e} ? $pick{$e} : shift @{$queue{$answer_key{$e}} // []};
        next unless defined $n;
        $plan->{meta}{$e} = {thinking => $lines[$n]{thinking}, usage => $lines[$n]{usage}};
    }

    # the items in order; a compaction marks the next item; the taken-out groups follow the item before them
    my (@items, @leading, $carry);
    for my $e (0 .. $#ents) {
        $carry = 1 if $ents[$e]{compacted};
        for my $x (_describe_entry(\@ents, $e)) {
            if ($carry) { $x->{compacted} = 1; $carry = 0 }
            push @items, $x;
        }
        for my $g (@{$ents[$e]{gone} // []}) {
            if (@items) { push @{$items[-1]{gone}}, $g } else { push @leading, $g }
        }
    }
    $items[0]{gone_before} = \@leading if @items and @leading;
    $plan->{items} = \@items;
    return $plan;
}

# the item at index $k of a plan, clipped; with gone => 1, the groups taken out after it (and before the first one)
sub _plan_items {
    my ($plan, $k, %o) = @_;
    my $x = $plan->{items}[$k];
    my $item = _render_desc($x, $plan->{ents}, $plan->{res}, $plan->{meta}, $plan->{root}, $plan->{job_file}, $plan->{dir});
    $item->{compacted} = \1 if $x->{compacted};
    _clip_history_item($item);
    my @out;
    if ($o{gone}) {
        push @out, map {_gone_item($_, $plan)} @{$x->{gone_before} // []} if $k == 0;
        push @out, map {_gone_item($_, $plan)} @{$x->{gone} // []};
    }
    return ($item, @out);
}

# a group taken out (revert, redo, restart) as the page shows it: its messages drawn in the group's own order
sub _gone_item {
    my ($g, $plan) = @_;
    my @ents = map {{m => $_}} @{$g->{messages}};
    my $res = _results_of(\@ents);
    my @messages;
    for my $e (0 .. $#ents) {
        for my $x (_describe_entry(\@ents, $e)) {
            my $item = _render_desc($x, \@ents, $res, {}, $plan->{root}, $plan->{job_file}, $plan->{dir});
            _clip_history_item($item);
            push @messages, $item;
        }
    }
    return {role => 'gone', how => $g->{how}, messages => \@messages};
}

# The items of a plan that end before item $end (the newest when undef): at most HISTORY_MAX items and HISTORY_BYTES of JSON,
# and at least one item. Returns (index of the first item, the items). The taken-out groups (gone => 1) do not count.
sub _history_slice {
    my ($plan, $end, %o) = @_;
    my $count = scalar @{$plan->{items}};
    $end = $count if !defined $end or $end > $count;
    my ($used, $from, @out) = (0, $end);
    for (my $k = $end - 1; $k >= 0; $k--) {
        last if $end - $k > $HISTORY_MAX;
        my @here = _plan_items($plan, $k, %o);
        my $n = 0;
        $n += length($::JSON->encode($_)) for @here;
        last if $used + $n > $HISTORY_BYTES and $from < $end;
        ($used, $from) = ($used + $n, $k);
        unshift @out, @here;
    }
    return ($from, \@out);
}

# the conversation of a session as the page shows it on its start: the newest items that fit (see _history_slice)
sub _history_data {
    my ($name) = @_;
    my $plan = _history_plan($name);
    my ($from, $messages) = _history_slice($plan, undef);
    return {
        session  => $name // '',
        more     => $from > 0 ? \1 : \0,
        before   => $from,
        messages => $messages,
    };
}

# the page of the history before item $before (GET /history): the same limits, the taken-out groups come with their items
sub _history_page {
    my ($name, $before) = @_;
    my $plan = _history_plan($name);
    my ($from, $messages) = _history_slice($plan, $before, gone => 1);
    return {session => $name, more => $from > 0 ? \1 : \0, before => $from, messages => $messages};
}

# a tool call of the chat as the page shows it: its line (the name and the first line of its
# arguments, as the live line), and its result (clipped as the live one is), when there is one.
# A call that wrote a file (not an error) has the file in its `files`, as the live page shows it. A slow tool's call answers its
# job's id, and the file comes with the job: the call that started the job has the job's file (job_file: id => [files], see jobs::files_in).
sub _tool_item {
    my ($tc, $result, $root, $job_file, $dir) = @_;
    my $fn = $tc->{function} // {};
    my $c = eval { ai::native_call({id => $tc->{id}, name => $fn->{name} // '', arguments => $fn->{arguments}}) } // {};
    my $line = ai::web_text("\x{e2}\x{97}\x{8f} ".($c->{k} // $fn->{name} // '?')." ".(eval { ai::tool_summary($c) } // ''));
    my $item = {role => 'tool', text => $line};
    my $full = eval { ai::call_full($c) } // '';
    $item->{full} = ai::web_text($full) if length $full; # the whole call, when the page opens the line
    if (defined $result) {
        # the output as the page shows it (ai::output_view): its line, and the output on a click. A long one is in the session's
        # outputs/ folder under the call's id; a short one is the stored result itself, which is whole below the model's cut.
        my $is_error = $result =~ m/\A\[ERROR\]/ ? 1 : 0;
        my $key = length($tc->{id} // '') ? ai::output_key($tc->{id}) : undef;
        my $saved = (defined $key and defined $dir) ? "$dir/outputs/$key.txt" : undef;
        if (defined $saved and -f $saved) {
            my $whole = ai::to_text(tools::_read_bytes($saved));
            $item->{result} = ai::web_text(ai::output_summary($whole, $is_error));
            $item->{output} = $key;
        } else {
            my $whole = ai::to_text($result);
            $item->{result} = ai::web_text(ai::output_summary($whole, $is_error));
            $item->{result_full} = ai::web_text($whole) if length $whole;
        }
        if (defined $root and $result !~ m/\A\[ERROR\]/) {
            my $k = $c->{k} // '';
            my @files = tools::offered_files($k, $c->{args}, $root, $result);
            if (!@files and $result =~ m/\Ajob (J\d+) started \(/ and defined $job_file->{$1}) {
                @files = @{$job_file->{$1}}; # the job's files (the job may have ended since: a file is there or it is not)
            }
            my @there = grep {-f "$root/$_"} @files;
            $item->{files} = [map {+{path => $_, v => tools::file_version($root, $_)}} @there] if @there;
        }
        # an OCR read by tesseract: its text is a block of its own, after the result (the job's text is the job's message)
        if (($c->{k} // '') eq 'ocr' and $result !~ m/\A\[ERROR\]/) {
            my ($name, $engine, $text) = tools::ocr_split($result);
            $item->{ocr} = {name => ai::web_text($name), engine => ai::web_text($engine), text => ai::web_text($text)} if defined $name;
        }
    }
    return $item;
}

# the worker of a session: started when it has none (a fork; the child is a
# worker, see worker.pm). undef when it cannot be started.
sub _worker_for {
    my ($name) = @_;
    return $worker{$name} if $worker{$name};
    if ($OUTBOX) {
        return $worker{$name} = {fake => 1, busy => 0, pending => 0, seen => time(), closing => 0};
    }
    return undef unless ai::valid_session_name($name // '') and -d "$ai::SESSIONS_DIR/$name";
    # a project bound to an agent runs there: no worker process here (see _remote_worker_for). A helper runs at the place its
    # file names (helpers.pm), which may be this server while its project's chat runs on an agent
    my $rel = ai::session_project($name);
    my $agent = helpers::place_of($name) // _agent_of_project($rel);
    return _worker_hello($name, _remote_worker_for($name, $rel, $agent)) if defined $agent and length $agent;
    require worker;
    require Socket;
    socketpair(my $mine, my $theirs, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or do { log::error("no socket for session $name: $!"); return undef };
    my $project = _project_dir($name);
    my $pid = fork();
    if (!defined $pid) {
        log::error("cannot start the session $name: $!");
        close($mine);
        close($theirs);
        return undef;
    }
    if (!$pid) {
        # the worker: none of the master's sockets, timers or transfers
        loop::forget();
        close($mine);
        my $ok = eval {worker::serve($theirs, session => $name, project => $project); 1};
        print STDERR "session $name: $@" unless $ok;
        POSIX::_exit($ok ? 0 : 1);
    }
    close($theirs);
    $mine->autoflush(1);
    my $w = {pid => $pid, fh => $mine, buf => '', busy => 0, pending => 0, seen => time(), closing => 0};
    $worker{$name} = $w;
    loop::watch($mine, sub { _worker_read($name) });
    return _worker_hello($name, $w);
}

# the worker's first message: whether its session may use helpers, or what it is (helpers.pm)
sub _worker_hello {
    my ($name, $w) = @_;
    helpers::hello($name);
    return $w;
}

# the directory of a session's project, when it is still there (else the root)
sub _project_dir {
    my ($name) = @_;
    my $dir = ai::project_path(ai::session_project($name));
    return (defined $dir and -d $dir) ? $dir : $ai::ROOT;
}

# A login's page starts in its own work: when the active session is not the account's (the last
# login's, or none), the account's newest session becomes the active one, or a new session is made in
# its first project. With no project of its own the page stays empty: its project menu makes one.
# The local operator (no account) keeps what it had.
sub _home {
    my ($acct) = @_;
    return unless defined $acct;
    return if defined $active and _owns($acct, _active_rel());
    my ($newest) = grep {_owns($acct, $_->{project}) and !$_->{helper}} @{ai::session_choices()};
    return _activate($newest->{name}) if $newest;
    my ($first) = grep {_owns($acct, $_)} @{ai::project_dirs()};
    return _project($first) if defined $first;
    return;
}

# the page chose a project: its newest session becomes the active one, or a new
# session is made in it. Returns 1, or 0 with the reason in $last_error.
sub _project {
    my ($rel) = @_;
    $last_error = '';
    if (length($rel) and !grep {$_ eq $rel} @{ai::project_dirs()}) {
        $last_error = "there is no project '$rel'";
        return 0;
    }
    my ($newest) = grep {$_->{project} eq $rel and !$_->{helper}} @{ai::session_choices()};
    return _activate($newest->{name}) if $newest;
    return _activate(undef, new => 1, project => $rel);
}

# a message to the worker of a session
sub _send_to {
    my ($name, $msg) = @_;
    return push(@$OUTBOX, [$name, $msg]) if $OUTBOX;
    my $w = $worker{$name} or return 0;
    # a remote session's socket is made later (_remote_connect): its messages wait for it
    if ($w->{remote} and !$w->{fh}) { push @{$w->{early}}, $msg; return 1 }
    # a remote session: straight into its link (the page's end of the socket is read by this process only)
    return $w->{link}->write($::JSON->encode($msg)."\n") ? 1 : 0 if $w->{remote} and $w->{link};
    return 0 unless $w->{fh};
    return print({$w->{fh}} $::JSON->encode($msg)."\n") ? 1 : 0;
}

# a message for the active session's worker. Returns the number of messages it has
# waiting, undef when there is no worker, -1 when it is full (text and recordings).
sub _to_active {
    my ($msg) = @_;
    return undef unless defined $active;
    my $w = _worker_for($active) or return undef;
    my $counts = exists $msg->{text} || exists $msg->{audio};
    return -1 if $counts and $w->{pending} >= $MAX_QUEUE;
    _send_to($active, $msg) or return undef;
    $w->{pending}++ if $counts;
    return $w->{pending};
}

# an account's data (its settings, its device's position) to the workers of its sessions, after a change: a worker
# reads them once, at its start, since its sandbox may not let it read them later (AI_SANDBOX_READ)
sub _send_account {
    my ($owner) = @_;
    my $data = ai::account_read($owner);
    for my $name (sort keys %worker) {
        next unless (_project_account(ai::session_project($name)) // '') eq $owner;
        _send_to($name, {account => $data});
    }
    return;
}

# whether the master's model list is older than AI_MODELS_MAX_AGE seconds (60 by default; 0: always; off: never)
sub _models_stale {
    my $max = $::ORIG_ENV{AI_MODELS_MAX_AGE} // 60;
    return 0 if $max =~ m/\A(?:off|never|no)\z/i;
    $max = 60 unless $max =~ m/\A\d+\z/;
    return 1 unless defined $models_at;
    return time() - $models_at >= $max ? 1 : 0;
}

sub _ask_models {
    return _to_active({models => 1});
}

# bytes from a worker: one event per line
# the text of a remote session's end that the agent made (it started again, or went away): the page says to send again
sub _remote_ended {
    my ($w) = @_;
    return undef unless $w->{remote};
    return "the agent $w->{remote} ended the session (it started again or went away): send the message again";
}

sub _worker_read {
    my ($name) = @_;
    my $w = $worker{$name} or return;
    my $n = sysread($w->{fh}, my $buf, 65536);
    if (!defined $n) {
        return if $!{EINTR};
        return _worker_gone($name, _remote_ended($w));
    }
    return _worker_gone($name, _remote_ended($w)) unless $n;
    $w->{buf} .= $buf;
    $w->{seen} = time();
    while ($w->{buf} =~ s/^([^\n]*)\n//) {
        my $ev = eval {$::JSON->decode($1)};
        _worker_event($name, $ev) if ref($ev) eq 'HASH';
    }
    return;
}

# an event of a worker: what the page shows of it, and what the master keeps
sub _worker_event {
    my ($name, $ev) = @_;
    my $w = $worker{$name} or return;
    my $type = $ev->{event} // return;
    my $data = ref($ev->{data}) eq 'HASH' ? $ev->{data} : {};
    my $is_active = defined $active && $name eq $active;
    # a helper's request (helpers.pm checks and answers it; the page does not show it) and the progress of a helper's tool
    # for the asking chat
    if ($type eq 'helper') {
        helpers::from_worker($name, $data);
        return;
    }
    helpers::progress($name, $data) if $type eq 'tool';
    _turn_note($name, $type, $data);
    # the pieces of a file copy (helper_files.pm): the master's own transfers, by xid
    if ($type eq 'file_data' or $type eq 'file_ack') {
        helper_files::on_event($type, $name, $data);
        return;
    }
    # a file a helper's tool made while its task runs: the task's report names it (a remote helper's file is refused below)
    helpers::note_file($name, $data->{path}) if $type eq 'file' and helpers::running($name);
    if ($w->{remote}) {
        # a session on an agent: the device's copy of the chat is kept here (remote_bind.pm). The events that name
        # paths or make sessions are the device's own, so they are not taken: they are not this server's to do
        if ($type eq 'mirror') {
            # the device compacted its own chat: what it took out goes to this session's archive before the copy is stored
            ai::archive_replaced("$ai::SESSIONS_DIR/$name", MIME::Base64::decode_base64($data->{chat}))
                if defined $data->{chat} and !ref $data->{chat} and $data->{chat} =~ m{\A[A-Za-z0-9+/]*=*\z};
            my ($written, $err) = remote_bind::store_files("$ai::SESSIONS_DIR/$name", $data);
            if (defined $err) {
                log::audit("session $name: the mirror from the agent $w->{remote} refused: $err");
            } elsif ($is_active and (!$w->{busy} or $w->{reopened})) {
                # the end of a turn is not a redraw (the page has the turn); a copy after an open is shown
                publish(history => _history_data($name));
            }
            delete $w->{reopened};
            return;
        }
        if ($type =~ m/\A(?:create|switch|rename|file)\z/) {
            log::audit("session $name: the agent $w->{remote} asked for $type: not done on this server");
            return;
        }
    }
    if ($type eq 'jobs') {
        # the worker's jobs in progress (and their results not in the chat yet): an idle worker with any is kept; the list
        # is the page's status of the jobs, sent when it is the active session's
        $w->{jobs} = $data->{pending} // 0;
        $w->{joblist} = {list => $data->{list} // [], now => $data->{now} // time()};
        publish(jobs => $w->{joblist}) if $is_active;
        helpers::check($name);  # a helper whose only work left is its job results ends its task
        return;
    }
    if ($type eq 'jobdetail') {
        # a job of the page's session, whole (the page asked for it: its detail)
        publish(jobdetail => $data) if $is_active;
        return;
    }
    if ($type eq 'create') {
        # the model's new session in its project: made now (the name is the worker's)
        _create_session($name, $data->{name} // '');
        return;
    }
    if ($type eq 'switch') {
        # the model's switch of the page to another session of its project, done when the turn is over
        my $to = $data->{to} // '';
        $pending_switch{$name} = $to if length $to;
        publish(state => _master_state()) if $is_active;
        return;
    }
    if ($type eq 'restart') {
        # a request of the session's turn failed (on: the page offers its restart), or a restart took the cut
        # answer out of the chat (drop: the page shows the chat again, as after a switch)
        if (exists $data->{on}) {
            $restart_on{$name} = $data->{on} ? 1 : 0;
            publish(restart => {on => $restart_on{$name}}) if $is_active;
        }
        publish(history => _history_data($name)) if $is_active and $data->{drop};
        return;
    }
    if ($type eq 'rename') {
        # the model's rename: kept until the session's turn is over (see _apply_rename)
        my $to = $data->{to} // '';
        $pending_rename{$name} = $to if length $to;
        publish(state => _master_state()) if $is_active;
        return;
    }
    if ($type eq 'file') {
        # a file a tool wrote: the page offers it (a download, a picture or a sound inline), by its session. A helper on this
        # server writes in the project its chat asked from, so its file is offered in that chat (GET /file finds it there:
        # the same project and directory); the page shows the chat it is in
        my $by = $is_active ? $name : _asker_shows($name);
        publish(file => {path => $data->{path} // '', session => $by,
                (length($data->{v} // '') ? (v => $data->{v}) : ())})
            if defined $by and length($data->{path} // '');
        return;
    }
    if ($type eq 'ocr') {
        # the text of an OCR read: a block of its own on the page (the text, never the note for the model), by its session
        my $by = $is_active ? $name : _asker_shows($name);
        publish(ocr => {session => $by, name => $data->{name} // '', engine => $data->{engine} // '', text => $data->{text} // ''})
            if defined $by;
        return;
    }
    if ($type eq 'turn') {
        my $start = ($data->{state} // '') eq 'start';
        $w->{busy} = $start ? 1 : 0;
        $w->{pending}-- if $start and $w->{pending} > 0;
        publish_each(busy => sub { {list => _busy_list($_[0])} });
        _apply_pending($name) if !$start and !$w->{pending};
        helpers::turn_event($name, $start);      # a helper's page state: its turn (a task or a talk) starts or ends
        helpers::turn_started($name) if $start;  # a task cancelled before its turn began is stopped now
        helpers::check($name) if !$start;   # a helper's task is over when its turn ended with nothing left
    } elsif ($type eq 'state') {
        $model_of{$name} = $data->{model} // '';
    } elsif ($type eq 'model') {
        $model_of{$name} = $data->{text} // '';
    } elsif ($type eq 'models') {
        $models = $data->{list} // [];
        $ocr_models = $data->{ocr} // [];
        $models_at = time();
        publish(models => _models_out()) if $is_active;
        return;
    }
    helpers::note_failed($name, $data->{text}) if $type eq 'failed'; # a helper's task says it when the helper gives no answer
    return publish(failed => $data, session => $name) if $type eq 'failed'; # a session's failure: its account
    return unless $is_active;
    return publish(state => _master_state()) if $type eq 'state';
    return publish($type => $data);
}

# the chat a helper on this server works for, when the page is in it (the helper's file is shown there), else undef
sub _asker_shows {
    my ($name) = @_;
    return undef unless defined $active and defined helpers::place_of($name) and helpers::place_of($name) eq '';
    my $asker = helpers::asker_of($name);
    return (defined $asker and $asker eq $active) ? $asker : undef;
}

# a worker is gone: its socket reached the end. A turn that was running ends on the page.
sub _worker_gone {
    my ($name, $why) = @_;
    my $w = delete $worker{$name} or return;
    delete $TURN_NOW{$name};
    helpers::worker_gone($name, $why);  # a helper's task fails with the reason (nothing for any other session)
    publish_helpers() if helpers::record($name);
    _apply_pending($name) unless $w->{closing};
    $w->{link}->stop if $w->{link};   # the link of a session that is over (its agent is gone, or it ended) stops now
    if ($w->{fh}) {
        loop::unwatch($w->{fh});
        close($w->{fh});
    }
    waitpid($w->{pid}, 0) if $w->{pid};
    my $is_active = defined $active && $name eq $active;
    publish(turn => {state => 'end'}) if $w->{busy} and $is_active;
    publish(jobs => {list => [], now => time()}) if $is_active and $w->{joblist};
    publish(failed => {text => $why // "the session '$name' stopped"}, session => $name) unless $w->{closing};
    publish_each(busy => sub { {list => _busy_list($_[0])} });
    return;
}

# a session the model asked for: made in the project of the session that asked, with the
# project's files as a new session has them (the name is checked; a taken one is refused)
sub _create_session {
    my ($from, $new) = @_;
    my $rel = ai::session_project($from) // '';
    if (!ai::valid_session_name($new) or -e "$ai::SESSIONS_DIR/$new") {
        log::audit("session $from: making a session '$new' refused (the name is not free)");
        return 0;
    }
    my $dir = ai::project_path($rel);
    # a made-up name is ours: removed at the end when nothing was said. A name that was given is kept, empty or not
    $ai::AUTO_SESSION{$new} = 1 if ai::is_auto_name($new);
    ai::in_project($dir, sub { ai::init_session($new) });
    ai::spew("$ai::SESSIONS_DIR/$new/cwd", "$dir\n");
    log::audit("session $from: made $new in ".(length($rel) ? $rel : 'the root'));
    publish_each(sessions => sub { _sessions_data($_[0]) });
    publish_helpers();
    return 1;
}

# what the model asked for its session, when the session's turn is over: the page switches to
# the other session if the page is still on this one; then the rename (the page follows it)
sub _apply_pending {
    my ($name) = @_;
    helpers::restart_after_turn($name);   # a restart the chat asked of its own agent (helpers.pm)
    if (defined(my $to = delete $pending_switch{$name})) {
        if (defined $active and $name eq $active) {
            if (_activate($to)) {
                log::audit("session $name: the page switched to $to");
            } else {
                log::audit("session $name: switch to $to refused ($last_error)");
                publish(failed => {text => "the switch to $to did not happen: $last_error"}, session => $name);
            }
        }
    }
    _apply_rename($name);
}

# the model's rename of its session, when the session has no turn and no queued input: the
# session is renamed (the worker is ended first; the page follows). A refusal is a failure
# of the session, shown on the page and kept in the audit lines.
sub _apply_rename {
    my ($name) = @_;
    my $to = delete $pending_rename{$name};
    return unless defined $to;
    my $err = _rename_session($name, $to);
    if (defined $err) {
        log::audit("session $name: rename to $to refused ($err)");
        publish(failed => {text => "the rename to $to did not happen: $err"}, session => $name);
        return;
    }
    log::audit("session $name renamed to $to");
    return;
}

# the worker ends: its socket is shut for writing (the end for it), after its turn
sub _stop_worker {
    my ($name) = @_;
    my $w = $worker{$name} or return;
    $w->{closing} = 1;
    shutdown($w->{fh}, 1) if $w->{fh};
    return;
}

# workers that sit idle for $IDLE seconds are stopped; the active one is kept
sub _idle_check {
    my $now = time();
    for my $name (keys %worker) {
        my $w = $worker{$name};
        next if $w->{busy} or $w->{closing} or $w->{fake} or ($w->{jobs} // 0) or helpers::running($name);
        next if defined $active and $name eq $active;
        next if $now - $w->{seen} < $IDLE;
        _stop_worker($name);
    }
    loop::timer(60, \&_idle_check);
    return;
}

# the page chose a session, or a new one: it becomes the active one, its worker is
# started (or kept), and the page is sent its state, conversation and the list.
# Returns 1, or 0 with the reason in $last_error.
sub _activate {
    my ($name, %o) = @_;
    $last_error = '';
    my $ok = eval {
        if ($o{new}) {
            # a new session is made in a project: the one asked for, else the active one's
            my $rel = $o{project} // (defined $active ? ai::session_project($active) : '');
            die "there is no project '$rel'\n" if length($rel) and !grep {$_ eq $rel} @{ai::project_dirs()};
            my $dir = ai::project_path($rel);
            $name = "session-".ai::new_session_id();
            $ai::AUTO_SESSION{$name} = 1; # ours: removed at the end when nothing was said
            ai::in_project($dir, sub { ai::init_session($name) });
            ai::spew("$ai::SESSIONS_DIR/$name/cwd", "$dir\n");
        } elsif (!ai::valid_session_name($name // '') or !-d "$ai::SESSIONS_DIR/$name" or helpers::deleting($name)) {
            die "there is no session '".($name // '')."'\n";
        }
        my ($prev_provider, $prev_model) = ($ai::AI_PROVIDER, $ai::SESSION_MODEL);
        ai::use_session($name);
        # a session with no model of its own keeps the one the page was using
        if (!length($ai::SESSION_MODEL // '') and length($prev_model // '')) {
            my $err = ai::set_model($prev_provider, $prev_model);
            die $err if defined $err;
        }
        1;
    };
    if (!$ok) {
        my $msg = $@ // 'unknown error';
        $msg =~ s/\s+\z//;
        $last_error = $msg;
        log::error("could not switch the session: $msg");
        return 0;
    }
    $active = $name;
    $model_of{$name} = ai::current_label();
    if (!_worker_for($name)) {
        $last_error = "the session $name cannot be started";
        return 0;
    }
    _send_to($name, {state => 1});
    publish(state => _master_state());
    publish(history => _history_data($name));
    publish(@$_) for _turn_events($name);   # its turn runs: what it said so far
    publish_each(sessions => sub { _sessions_data($_[0]) });
    publish_helpers();
    return 1;
}

# a worker that is asked to stop, and the workers still there after a while, killed
# a session is removed with its conversation, its archive and its meta. A busy one is refused
# (the caller says so); an idle worker is stopped first (its socket closes, it ends). When the
# session is the active one, a new session is made, as /session {new: true} does.
sub _delete_session {
    my ($name) = @_;
    my $rel = ai::session_project($name); # the new session of the page stays in this project
    _stop_worker($name) if $worker{$name};
    delete $model_of{$name};
    require File::Path;
    my $err;
    File::Path::remove_tree("$ai::SESSIONS_DIR/$name", {error => \$err});
    return "could not remove the session: ".join('; ', map { (values %$_)[0] } @$err) if @$err;
    if (defined $active and $active eq $name) {
        $active = undef;
        return ($last_error || 'no session could be made') unless _activate(undef, new => 1, project => $rel);
    }
    publish_each(sessions => sub { _sessions_data($_[0]) });
    publish_helpers();
    return undef;
}

# a helper of the account that is not being deleted: its session name, or undef (the same answer for another account's, a chat)
sub _helper_of {
    my ($acct, $name) = @_;
    return undef unless -d "$ai::SESSIONS_DIR/$name" and _owns($acct, ai::session_project($name));
    return undef unless defined helpers::place_of($name) and !helpers::deleting($name);
    return $name;
}

# why an offline delete keeps a helper: undef when its agent is not connected by a fresh answer of the broker (an agent the broker
# does not know any more is one that never comes back), else the reason
sub _offline_why {
    my ($acct, $name) = @_;
    my $place = helpers::place_of($name) // '';
    return 'it runs on this server, which is not an agent' unless length $place;
    my $seen = _agents_fresh(_project_account(ai::session_project($name) // ''));
    return 'the answer about its agent is old: nothing is known about it now' unless $seen;
    return 'the agent is connected' if $seen->{on}{$place};
    return undef;
}

# a helper is deleted (the page's delete, /helper/delete, and a session delete of a helper). Its running and waiting tasks end
# (helpers::deleted: the asking chat gets the error once). Its worker ends at once when it is remote (no agent or broker is asked:
# the connection being made finds no worker and does nothing) or idle; a busy local one is told to abort and stopped, and it is
# killed after $HELPER_KILL seconds. The directory goes only when the worker is gone (a timer every 0.2 s), so nothing writes into
# it after that. The page moves to the helper's chat first (or to a new session when there is none). Returns undef, or the error.
our $HELPER_KILL = 5;   # seconds a busy local helper's worker has to end after its abort, then it is killed (a test sets it)
sub _delete_helper {
    my ($name) = @_;
    my $rel = ai::session_project($name) // '';
    my $chat = helpers::chat_of($name);
    my $ended = helpers::deleted($name);
    # the page never stays on a removed session: its chat, else a new session of the project
    if (defined $active and $active eq $name) {
        $active = undef;
        if (!defined $chat or !_activate($chat)) {
            return ($last_error || 'no session could be made') unless _activate(undef, new => 1, project => $rel);
        }
    }
    my $w = $worker{$name};
    if ($w and $w->{remote}) {
        delete $worker{$name};
        if ($w->{fh}) {
            loop::unwatch($w->{fh});
            close($w->{fh});
        }
        $w->{link}->stop if $w->{link};
        _remove_helper_dir($name, $ended);
        return undef;
    }
    if ($w) {
        _send_to($name, {abort => 1}) if $w->{busy} or $w->{pending};
        _stop_worker($name);
        my $started = Time::HiRes::time();
        my $killed = 0;
        my $tick;
        $tick = sub {
            my $cur = $worker{$name};
            if (!$cur) {
                undef $tick;   # it refers to itself
                return _remove_helper_dir($name, $ended);
            }
            if (!$killed and Time::HiRes::time() - $started >= $HELPER_KILL and $cur->{pid}) {
                $killed = 1;
                log::audit("helper "._name_of_helper($name)." did not end after its abort: its worker is killed");
                kill('KILL', $cur->{pid}) or log::audit("helper $name: killing its worker: $!");
            }
            loop::timer(0.2, $tick);
        };
        loop::timer(0.2, $tick);
        return undef;
    }
    _remove_helper_dir($name, $ended);
    return undef;
}

# the helper's name for a line of the audit (its file's name, else the session)
sub _name_of_helper { my ($name) = @_; my $r = helpers::record($name); return $r ? ($r->{name} // $name) : $name }

# the helper's directory goes, with its entries in the master; one audit line, and the lists are published
sub _remove_helper_dir {
    my ($name, $ended) = @_;
    my $dir = "$ai::SESSIONS_DIR/$name";
    my $called = _name_of_helper($name);   # while its file is there
    my $err;
    require File::Path;
    File::Path::remove_tree($dir, {error => \$err}) if -d $dir;
    if (@{$err // []}) {
        log::audit("helper $name: its directory cannot be removed: ".join('; ', map {(values %$_)[0]} @$err));
    } else {
        log::audit("helper $called deleted on the page ($ended task(s) ended)");
    }
    delete $helpers::DELETING{$name};
    delete $model_of{$name};
    publish_each(sessions => sub { _sessions_data($_[0]) });
    publish_helpers();
    return undef;
}

# a session gets another name: its idle worker is stopped first (the directory moves under it),
# and the active one is opened under the new name. Returns the new name, or an error text.
# the sessions of a project (their names), from the session directories
sub _project_sessions {
    my ($rel) = @_;
    return [grep {(ai::session_project($_) // '') eq $rel} @{ai::get_sessions()}];
}

# audit line for a project request: who (the account, or the local operator), what, the project,
# and the answer (a refusal with its reason too)
sub _audit_project {
    my ($acct, $action, $name, $code, $err) = @_;
    my $who = defined $acct ? "account $acct" : 'local operator';
    my $what = $name // '-';
    log::audit("project $action $what by $who: ".($code == 200 ? 'ok' : "refused $code".(defined $err ? " ($err)" : '')));
    return $code;
}

# is there a project of this name (a directory of the root, an account's project)?
sub _is_project {
    my ($rel) = @_;
    return defined $rel && defined $ai::ROOT && $rel =~ m{\A$ACCOUNT_RE/$PROJECT_RE\z} && -d "$ai::ROOT/$rel" && !-l "$ai::ROOT/$rel";
}

# another project of an account, for the page to move to when its own project is deleted: the one of
# the newest session, else the first project; undef when the account has no other project
sub _other_project {
    my ($rel, $acct) = @_;
    my ($newest) = grep {$_->{project} ne $rel and _owns($acct, $_->{project}) and !$_->{helper}} @{ai::session_choices()};
    return $newest->{project} if $newest;
    my ($first) = grep {$_ ne $rel and _owns($acct, $_)} @{ai::project_dirs()};
    return $first;
}

# delete a project: its sessions go with it and its files. Refused while a session of it is busy,
# and with files or sessions in it only when $force (the page asks first). When the page is on one of
# its sessions, the page moves to another project of the account first (with none, the page has no project until one is made).
# Answers (status, error): 200 and no error when it is gone.
sub _delete_project {
    my ($rel, $force, $acct) = @_;
    my $sessions = _project_sessions($rel);
    for my $s (@$sessions) {
        return (409, "a session of '$rel' is busy: wait for its answer first") if $worker{$s} and $worker{$s}{busy};
    }
    opendir(my $dh, "$ai::ROOT/$rel") or return (500, "cannot read the project: $!");
    my @files = grep {!m/\A\.\.?\z/} readdir($dh);
    closedir($dh);
    if ((@$sessions or @files) and !$force) {
        return (409, "'$rel' has ".scalar(@$sessions)." sessions and ".scalar(@files)." files in it: it is deleted with them when you confirm");
    }
    # the page leaves the project before its sessions go: deleting the page's session would make a
    # new one in the project, which would stay behind when the directory is removed
    if (defined $active and (ai::session_project($active) // '') eq $rel) {
        my $other = _other_project($rel, $acct);
        if (defined $other) {
            _project($other) or return (500, $last_error || "could not switch the page to '$other'");
        } else {
            # the account's last project: the page has none until one is made
            $active = undef;
            publish_each(state => sub { _master_state($_[0]) });
        }
    }
    for my $s (@$sessions) {
        my $err = _delete_session($s);
        return (500, $err) if defined $err;
    }
    require File::Path;
    my $err;
    File::Path::remove_tree("$ai::ROOT/$rel", {error => \$err});
    return (500, "could not remove '$rel': ".join('; ', map { (values %$_)[0] } @$err)) if @$err;
    # the project's binding to an agent goes with it
    if (my $berr = remote_bind::move_project($ai::BASE_DIR, $rel, undef)) { log::error("project $rel: $berr") }
    log::info("project $rel deleted");
    publish_each(sessions => sub { _sessions_data($_[0]) });
    return (200, undef);
}

# rename a project in its account. Its sessions come along: their workers are stopped (a busy one
# refuses the rename), each session's cwd file is pointed at the new directory, and the page
# goes back to its session when that one was in the project. A session's stored system prompt
# keeps the old name: a conversation's start is never rewritten (the prompt cache).
sub _rename_project {
    my ($old, $new) = @_;
    my $sessions = _project_sessions($old);
    for my $s (@$sessions) {
        return (409, "a session of '$old' is busy: wait for its answer first") if $worker{$s} and $worker{$s}{busy};
    }
    return (409, "there is a project '$new' already") if -e "$ai::ROOT/$new";
    my $was_active = (defined $active and grep {$_ eq $active} @$sessions) ? $active : undef;
    for my $s (@$sessions) { _stop_worker($s) }
    if (!rename("$ai::ROOT/$old", "$ai::ROOT/$new")) {
        return (500, "could not rename '$old': $!");
    }
    for my $s (@$sessions) {
        my $file = "$ai::SESSIONS_DIR/$s/cwd";
        if (open(my $fh, '>', $file)) { print {$fh} "$ai::ROOT/$new\n"; close($fh) }
        else { log::error("cannot point session $s at $new: $!") }
    }
    if (defined $was_active) {
        $active = undef;
        _activate($was_active) or return (500, $last_error || "the page could not go back to '$was_active'");
    }
    # the binding to an agent follows the project
    if (my $berr = remote_bind::move_project($ai::BASE_DIR, $old, $new)) { log::error("project $old: $berr") }
    log::info("project $old renamed to $new");
    publish_each(sessions => sub { _sessions_data($_[0]) });
    return (200, undef);
}

sub _rename_session {
    my ($old, $new) = @_;
    return "there is no such session" unless -d "$ai::SESSIONS_DIR/$old";
    return "the session '$new' exists" if -e "$ai::SESSIONS_DIR/$new";
    return "the helper has a task: wait for it, then rename it" if helpers::busy_task($old);
    _stop_worker($old) if $worker{$old};
    if (!rename("$ai::SESSIONS_DIR/$old", "$ai::SESSIONS_DIR/$new")) {
        return "could not rename the session: $!";
    }
    helpers::renamed($old, $new);   # the helpers' files and the live tasks name the chat by its new name
    delete $model_of{$old};
    if (defined $active and $active eq $old) {
        $active = undef;
        return ($last_error || 'the session could not be opened under its new name') unless _activate($new);
    }
    publish_each(sessions => sub { _sessions_data($_[0]) });
    publish_helpers();
    return undef;
}

sub _stop_all {
    delete $worker{$_} for grep {$worker{$_}{fake}} keys %worker;
    _stop_worker($_) for keys %worker;
    my $t0 = time();
    loop::run(sub { !%worker or time() - $t0 > 10 });
    for my $name (keys %worker) {
        kill 'KILL', $worker{$name}{pid} if $worker{$name}{pid};
        _worker_gone($name);
    }
    return;
}

# --- the event stream -------------------------------------------------------

# Send one event to all clients that read the stream.
our $RELAY; # set by a session worker: called as ($type, $data) for each event

# The account of a request: the login's account ID (nginx sends it, with the gate secret). undef is the
# local operator (the token without nginx, e.g. a local ai.pl --ui): every session and project.
# A login without a usable name is '': it owns nothing.
sub _account {
    my ($h) = @_;
    return undef unless defined $gate and length($gate) and ($h->{'x-aicli-gate'} // '') eq $gate;
    # the account ID nginx sends (a UUID without its dashes, from the login's passwd comment)
    my $a = $h->{'x-aicli-account'} // '';
    return $a =~ m/\A[0-9a-f]{32}\z/ ? $a : '';
}


# the roles of a login, as nginx sends them (X-Aicli-Roles, from auth.pl's X-Roles): trusted only with the gate's secret, as the account is.
# A client cannot send them itself: nginx sends the header from the login, or not at all.
sub _roles {
    my ($h) = @_;
    return () unless defined $gate and length($gate) and ($h->{'x-aicli-gate'} // '') eq $gate;
    return grep {length} split /,/, ($h->{'x-aicli-roles'} // '');
}

# may a request see what the operator sees (the models that run, the activity)? The local operator (no account), or a login with
# the aicli-operator role
sub _operator {
    my ($h, $acct) = @_;
    return 1 unless defined $acct;
    return scalar(grep {$_ eq 'aicli-operator'} _roles($h)) ? 1 : 0;
}

# the account of a project (account/project): its first part, or undef for the root and others
sub _project_account {
    my ($rel) = @_;
    return undef unless defined $rel and $rel =~ m{\A([^/]+)/};
    return $1;
}

# may an account see a project's events and lists? the local operator may see all; no project
# (nothing is active) is seen by all
sub _visible {
    my ($acct, $rel) = @_;
    return 1 unless defined $acct;
    return 1 unless defined $rel;
    my $owner = _project_account($rel);
    return defined $owner && $owner eq $acct ? 1 : 0;
}

# may an account use a project (make or switch its sessions)? Nothing is used
# for the root or for a project that is not there
sub _owns {
    my ($acct, $rel) = @_;
    return 1 unless defined $acct;
    my $owner = _project_account($rel);
    return defined $owner && $owner eq $acct ? 1 : 0;
}

# the name of the active session for an account: '' when it may not see it
sub _shown_active { my ($acct) = @_; return _visible($acct, _active_rel()) ? $active : undef }

# the project of the active session, or undef when none is active
sub _active_rel { return defined $active ? ai::session_project($active) : undef }

# The events of the last minutes are kept with an ID each, so that a page whose connection was cut (a phone that slept or changed
# its network) gets what it missed and goes on where it was, instead of the whole chat again. An ID is BOOT-NUMBER: one of
# another start of this server, or one older than what is kept, gets the whole chat.
our $EV_KEEP   = 900;         # seconds the events are kept with no page connected
our $EV_MAX    = 2_000_000;   # bytes kept
our $EV_REPLAY = 600_000;     # bytes a page gets as missed events, more is the whole chat (below $MAX_PENDING)
our $EV_BOOT;                 # this start
our ($EV_ID, $EV_BYTES, $EV_LEFT) = (0, 0, 0);  # the last number, the bytes kept, when a page left
our @EV;                      # {id, type, rel, body, text (of the streamed text and thinking)}
sub _ev_id {
    $EV_BOOT //= sprintf('%x%05x', time(), $$ & 0xfffff);
    return "id: $EV_BOOT-$EV_ID\n";
}
sub _ev_keep {
    my ($type, $rel, $data, $body) = @_;
    $EV_ID++;
    push @EV, {id => $EV_ID, type => $type, rel => $rel, body => $body,
        ($type eq 'text' or $type eq 'think') ? (text => $data->{text} // '') : ()};
    $EV_BYTES += length $body;
    while (@EV > 1 and $EV_BYTES > $EV_MAX) { $EV_BYTES -= length((shift @EV)->{body}) }
    return _ev_id();
}
# what an account's page missed since the event $last, as one string of events (pieces of one text joined), or undef when that
# is not known any more
sub _ev_missed {
    my ($acct, $last) = @_;
    my ($boot, $n) = ($last // '') =~ m/\A([0-9a-f]{1,32})-(\d{1,15})\z/ or return undef;
    return undef unless defined $EV_BOOT and $boot eq $EV_BOOT and $n <= $EV_ID;
    return undef if $n < (@EV ? $EV[0]{id} - 1 : $EV_ID);
    my ($out, $type, $text) = ('', '', '');
    my $end = sub {
        $out .= _frame($type => {text => $text}) if length $type;
        ($type, $text) = ('', '');
    };
    for my $e (@EV) {
        next if $e->{id} <= $n or !_visible($acct, $e->{rel});
        if (defined $e->{text}) {
            $end->() if $type ne $e->{type};
            $type = $e->{type};
            $text .= $e->{text};
            next;
        }
        $end->();
        $out .= $e->{body};
        return undef if length($out) > $EV_REPLAY;
    }
    $end->();
    return length($out) > $EV_REPLAY ? undef : $out;
}

# The answer that comes in now, by session: what it has thought and said since the chat's file was last written. A page that
# opens the chat in the middle of a turn gets it after the history, which does not have it yet.

sub _turn_note {
    my ($name, $type, $data) = @_;
    if ($type eq 'turn') {
        if (($data->{state} // '') eq 'start') { $TURN_NOW{$name} = {think => '', text => ''} } else { delete $TURN_NOW{$name} }
        return;
    }
    my $t = $TURN_NOW{$name} or return;
    if ($type eq 'think' or $type eq 'text') {
        delete $t->{wait};
        $t->{$type} .= $data->{text} // '';
    } elsif ($type eq 'wait') {
        $t->{wait} = $data->{text};
    } elsif ($type =~ m/\A(?:tool|result|usage|redo|restart)\z/) {
        $TURN_NOW{$name} = {think => '', text => ''};
    }
    return;
}
sub _turn_events {
    my ($name) = @_;
    my $t = defined $name ? $TURN_NOW{$name} : undef;
    return () unless $t;
    return ([turn => {state => 'start'}], (defined $t->{wait} ? [wait => {text => $t->{wait}}] : ()),
        map {[$_ => {text => $t->{$_}}]} grep {length $t->{$_}} qw(think text));
}

sub publish {
    my ($type, $data, %o) = @_;
    if ($type eq 'tool' or $type eq 'failed') {
        my $first = (split /\n/, ($data->{text} // ''))[0] // '';
        ai::web_note(($type eq 'tool' ? "tool: " : "error: ").$first) if length $first;
    } elsif ($type eq 'turn') {
        ai::web_note("turn ".$data->{state});
    } elsif ($type eq 'heard') {
        ai::web_note("heard: ".$data->{text});
    }
    # a session worker (worker.pm) sends its events to the master instead
    return $RELAY->($type, $data // {}) if $RELAY;
    if (!@clients and time() - $EV_LEFT > $EV_KEEP) {
        # nobody reads, and nobody left a short while ago: nothing is kept (an ID of before is then too old)
        ($EV_BYTES, @EV) = (0);
        $EV_ID++;
        return;
    }
    # what the event is about: a project (broker answers), a session, else the active session.
    # The models of the provider are for all.
    my $rel;
    if (exists $o{project}) { $rel = $o{project} }
    elsif (exists $o{session}) { $rel = defined $o{session} ? ai::session_project($o{session}) : undef }
    elsif ($type ne 'models') { $rel = _active_rel() }
    my $json = $::JSON->encode($data // {});
    if (length($json) > $EVENT_MAX and ref($data) eq 'HASH') {
        # an event this big would close the clients (see _queue): its long texts are cut
        my %cut = %$data;
        for my $key (grep {defined $cut{$_} and !ref $cut{$_} and length($cut{$_}) > $EVENT_TEXT_MAX} keys %cut) {
            $cut{$key} = substr($cut{$key}, 0, $EVENT_TEXT_MAX)."\n(cut: the chat has the rest)";
        }
        $json = $::JSON->encode(\%cut);
    }
    my $body = "event: $type\ndata: ".$json."\n\n";
    my $msg = _ev_keep($type, $rel, $data, $body).$body;
    for my $c (@{[@clients]}) {
        next unless _visible($c->{account}, $rel);
        _queue($c, $msg);
    }
    return;
}

# an event whose data is made for each client (the account's sessions, projects)
sub publish_each {
    my ($type, $make) = @_;
    return unless @clients;
    for my $c (@{[@clients]}) {
        my $d = $make->($c->{account});
        next unless defined $d;
        _queue($c, "event: $type\ndata: ".$::JSON->encode($d)."\n\n");
    }
    return;
}

# the helpers of the page's project (the row above the log): the page's session, the chat its tab leads to, and the list. An account
# whose page shows nothing gets an empty list. Coalesced: one timer at most, 0.2 s.
our $HELPERS_TIMER;
sub publish_helpers {
    return if $HELPERS_TIMER;
    $HELPERS_TIMER = loop::timer(0.2, sub {
        undef $HELPERS_TIMER;
        publish_each(helpers => sub { _helpers_data($_[0]) });
    });
    return;
}

sub _helpers_data {
    my ($acct) = @_;
    my $now = time();
    return {project => '', current => '', chat => '', now => $now, list => [], offline => []}
        unless defined _shown_active($acct);
    my $rel = ai::session_project($active) // '';
    my $chat = defined helpers::place_of($active) ? helpers::chat_of($active) : $active;
    my $seen = _agents_seen_for($acct, $rel);
    return {project => $rel, current => $active, chat => $chat // '', now => $now, list => helpers::overview($rel, $seen),
        offline => helpers::offline_of($rel, $seen)};
}

sub _ping {
    # an event, not a comment: the page sees it, and makes a new connection when none comes
    _queue($_, _frame(ping => {})) for @{[@clients]};
    loop::timer(15, \&_ping);
    return;
}

sub _state {
    return {
        session => $ai::AI_SESSION // '',
        model   => ai::current_label(),
        thinking => ai::thinking_session(),  # the session's thinking ('' for the default): the menu's choice
        busy    => $ai::BUSY ? \1 : \0,
        queued  => scalar(@queue),
        voice   => $voice // 'unknown',
    };
}

# The speech recognizers the mic can use, each endpoint once: the live streams' (AI_ASR_URL) and the whole-recording
# route's (ai::asr_file_url: AI_ASR_FILE_URL, else AI_ASR_URL).
sub _voice_urls {
    my %seen;
    return grep {defined and length and !$seen{$_}++} ($::ORIG_ENV{AI_ASR_URL}, ai::asr_file_url());
}

# Is the speech recognizer there? A GET to each of its endpoints: any HTTP answer means
# it is reachable (the endpoints themselves only take POST). The mic is there when one of
# them is: a recording goes to the whole-recording route when the live streams are not
# there. Asynchronous: the answer goes to the page's state and to stderr. Called at start
# and again after a recognition failed.
sub check_voice {
    my @urls = _voice_urls();
    if(!@urls){
        $voice = 'none';
        @asr_models = ();
        publish(state => _state());
        print STDERR "aicli speech: neither AI_ASR_URL nor AI_ASR_FILE_URL is set, the mic is not available\n";
        return;
    }
    my ($left, $up) = (scalar @urls, 0);
    for my $url (@urls){
        loop::http(
            method => 'get', url => $url, timeout => 5, connect_timeout => 3,
            proxy => '', # the recognizer is local: no proxy
            on_done => sub {
                my ($req) = @_;
                if(($req->{code} // 0) > 0){
                    $up++;
                } else {
                    print STDERR "aicli speech: the recognizer endpoint $url is not reachable: ".($req->{error} // 'no answer')."\n";
                }
                return if --$left;
                if($up){
                    $voice = 'ok';
                    _load_asr_models();
                } else {
                    $voice = 'unreachable';
                    @asr_models = ();
                    _voice_retry();
                }
                publish(state => _state());
            },
        );
    }
    return;
}

# The speech models the file route's recognizer lists (its /v1/models, the models that transcribe): the page's choices for the
# mic. The default (ai::asr_model) is always there; a recognizer that lists none offers no choice.
sub _asr_list_url {
    my $url = ai::asr_file_url() // return undef;
    $url =~ s{/v1/audio/transcriptions\z}{/v1/models} or return undef;
    return $url;
}

# a model of a list that transcribes: its kind is transcription, or it has that capability
sub _transcribes {
    my ($m) = @_;
    return 0 unless ref $m eq 'HASH' and defined $m->{id} and !ref $m->{id} and length $m->{id};
    return 1 if defined $m->{kind} and !ref $m->{kind} and $m->{kind} eq 'transcription';
    return 0 unless ref $m->{capabilities} eq 'ARRAY';
    return scalar(grep {defined and !ref and $_ eq 'transcription'} @{$m->{capabilities}}) ? 1 : 0;
}

sub _load_asr_models {
    my $list = _asr_list_url() or return;
    loop::http(
        method => 'get', url => $list, timeout => 5, connect_timeout => 3,
        proxy => '',
        on_done => sub {
            my ($req) = @_;
            my $d = ($req->{code} // 0) == 200 ? eval {$::JSON->decode($req->{body} // '')} : undef;
            my @models = ref $d eq 'HASH' && ref $d->{data} eq 'ARRAY' ? @{$d->{data}}
                       : ref $d eq 'ARRAY' ? @$d : ();
            @asr_models = map {$_->{id}} grep {_transcribes($_)} @models;
            publish_each(state => sub { _master_state($_[0]) }); # the page's speech model choices
        },
    );
    return;
}

# the speech model of the page: the account's choice (or none: the default), the default's name, and the models the
# recognizer lists to choose from (none: the page offers no choice). The speech language is in the locale settings
sub _speech_data {
    my ($acct) = @_;
    my $owner = _locale_of($acct);
    my $chosen = defined $owner ? ai::speech_of($owner) : undef;
    return {default => ai::asr_model(), chosen => $chosen // '', choices => [@asr_models]};
}

# the recognizer may start after the agent (flm loads its model first): while it is unreachable,
# the check is made again every VOICE_RETRY seconds, once at a time
our $voice_retry_pending = 0;
our $VOICE_RETRY = 30;
sub _voice_retry {
    return if $voice_retry_pending;
    $voice_retry_pending = 1;
    loop::timer($VOICE_RETRY, sub {
        $voice_retry_pending = 0;
        check_voice() unless $_[0] or $voice eq 'ok';
    });
    return;
}

# --- sockets ----------------------------------------------------------------

# TLS, through Net::SSLeay (CPAN, loaded only with --tls-cert). The sockets stay
# non-blocking and on the event loop: the handshake and every read and write
# are retried when the socket is ready, and the handshake has a time limit.
sub _tls_context {
    my ($cert, $key) = @_;
    $key //= $cert;
    require Net::SSLeay;
    Net::SSLeay::load_error_strings();
    Net::SSLeay::SSLeay_add_ssl_algorithms();
    my $ctx = Net::SSLeay::CTX_new() or die "ui: TLS: cannot make a context: "._ssl_error()."\n";
    Net::SSLeay::CTX_set_options($ctx, Net::SSLeay::OP_NO_SSLv2() | Net::SSLeay::OP_NO_SSLv3()
        | Net::SSLeay::OP_NO_TLSv1() | Net::SSLeay::OP_NO_TLSv1_1());
    Net::SSLeay::CTX_use_certificate_chain_file($ctx, $cert) == 1
        or die "ui: TLS: cannot read the certificate $cert: "._ssl_error()."\n";
    Net::SSLeay::CTX_use_PrivateKey_file($ctx, $key, Net::SSLeay::FILETYPE_PEM()) == 1
        or die "ui: TLS: cannot read the key $key: "._ssl_error()."\n";
    Net::SSLeay::CTX_check_private_key($ctx) == 1
        or die "ui: TLS: the key $key does not belong to the certificate $cert\n";
    return $ctx;
}

sub _ssl_error {
    my $e = Net::SSLeay::ERR_get_error();
    return $e ? Net::SSLeay::ERR_error_string($e) : 'no details';
}

sub _accept {
    while(my $fh = $listen->accept){
        $fh->blocking(0);
        my $cn = {fh => $fh, in => '', out => ''};
        $conn{fileno($fh)} = $cn;
        if($tls_ctx){
            $cn->{ssl} = Net::SSLeay::new($tls_ctx) or do { _close($cn); next };
            Net::SSLeay::set_fd($cn->{ssl}, fileno($fh));
            $cn->{hs_timer} = loop::timer(10, sub {
                delete $cn->{hs_timer};
                _close($cn) unless $cn->{hs_done} or $cn->{closed};
            });
            loop::watch($fh, sub { _handshake($cn) });
            next;
        }
        loop::watch($fh, sub { _read($cn) });
    }
    return;
}

# the TLS handshake, one step per time the socket is ready
sub _handshake {
    my ($cn) = @_;
    return if $cn->{closed} or $cn->{hs_done};
    my $r = Net::SSLeay::accept($cn->{ssl});
    if($r == 1){
        $cn->{hs_done} = 1;
        delete $cn->{hs_timer};
        loop::watch($cn->{fh}, sub { _read($cn) });
        return;
    }
    my $e = Net::SSLeay::get_error($cn->{ssl}, $r);
    if($e == Net::SSLeay::ERROR_WANT_READ()){
        return; # the socket is watched: the next data comes back here
    }
    if($e == Net::SSLeay::ERROR_WANT_WRITE()){
        loop::timer(0.05, sub { _handshake($cn) unless $cn->{closed} });
        return;
    }
    log::info("TLS handshake failed: "._ssl_error());
    return _close($cn);
}

# bytes from the socket: plain, or decrypted by TLS
sub _read_socket {
    my ($cn) = @_;
    if(!$cn->{ssl}){
        my $n = sysread($cn->{fh}, my $buf, 65536);
        return ($n, $buf);
    }
    my $buf = Net::SSLeay::read($cn->{ssl}, 65536);
    if(defined $buf and length $buf){
        return (length $buf, $buf);
    }
    my $e = Net::SSLeay::get_error($cn->{ssl}, -1);
    return (undef, undef) if $e == Net::SSLeay::ERROR_WANT_READ() or $e == Net::SSLeay::ERROR_WANT_WRITE();
    return (0, undef); # the peer closed (or the TLS layer failed): the end
}

sub _read {
    my ($cn) = @_;
    while(!$cn->{closed}){
        my ($n, $buf) = _read_socket($cn);
        if(!defined $n){
            return if $cn->{ssl}; # TLS wants more from the socket
            return if $!{EAGAIN} or $!{EWOULDBLOCK} or $!{EINTR};
            return _close($cn);
        }
        return _close($cn) if $n == 0;
        return if $cn->{streaming} or ($cn->{handled} and !$cn->{ws}); # nothing more is read from them (a socket's frames are)
        _feed($cn, $buf);
        # TLS can hold decrypted bytes the socket will not report again
        return unless $cn->{ssl} and Net::SSLeay::pending($cn->{ssl});
    }
    return;
}

sub _queue {
    my ($cn, $bytes) = @_;
    return if $cn->{closed};
    $cn->{out} .= $bytes;
    if(length($cn->{out}) > $MAX_PENDING){
        return _close($cn); # too slow to keep up: drop it, the chat goes on
    }
    _flush($cn);
    return;
}

sub _flush {
    my ($cn) = @_;
    while(length $cn->{out}){
        my $n;
        if($cn->{ssl}){
            $n = Net::SSLeay::write($cn->{ssl}, substr($cn->{out}, 0, 65536));
            if(!defined $n or $n <= 0){
                my $e = Net::SSLeay::get_error($cn->{ssl}, $n // -1);
                $n = undef;
                $! = Errno::EAGAIN() if $e == Net::SSLeay::ERROR_WANT_READ() or $e == Net::SSLeay::ERROR_WANT_WRITE();
            }
        } else {
            $n = syswrite($cn->{fh}, $cn->{out}, 65536);
        }
        if(!defined $n){
            if($!{EAGAIN} or $!{EWOULDBLOCK}){
                # try again in a moment, the loop goes on meanwhile
                $cn->{wait} //= loop::timer(0.05, sub {
                    delete $cn->{wait};
                    _flush($cn) unless $cn->{closed};
                });
                return;
            }
            return _close($cn);
        }
        substr($cn->{out}, 0, $n, '');
    }
    return _close($cn) if $cn->{close_after};
    return;
}

sub _close {
    my ($cn) = @_;
    return if $cn->{closed}++;
    _live_drop($cn);
    if ($cn->{streaming}) {
        ai::web_note("page left the stream");
        $EV_LEFT = time();
    }
    my $fh = $cn->{fh};
    loop::unwatch($fh);
    delete $conn{fileno($fh)};
    @clients = grep {$_ != $cn} @clients;
    delete $cn->{hs_timer};
    if($cn->{ssl}){
        # close_notify: the peer then knows the answer is complete (one try, the socket is not waited for)
        Net::SSLeay::shutdown($cn->{ssl}) if $cn->{hs_done};
        Net::SSLeay::free($cn->{ssl});
    }
    undef $cn->{ssl};
    close($fh);
    return;
}

# --- HTTP -------------------------------------------------------------------

# a recording comes to POST /voice, with a bigger limit than the JSON bodies
my $p_is_voice = sub { my ($m, $path) = @_; return $m eq 'POST' && $path =~ m{^/voice(?:\?|$)} };
# a file for the project's uploads/ comes to POST /upload, with its own limit: any kind of file
our $MAX_UPLOAD = 64_000_000; # bytes of an uploaded file (nginx's client_max_body_size for the agent's location is the same)
my $p_is_upload = sub { my ($m, $path) = @_; return $m eq 'POST' && $path =~ m{^/upload(?:\?|$)} };

sub _feed {
    my ($cn, $bytes) = @_;
    $cn->{in} .= $bytes;
    # a socket: its bytes are frames (see _ws_in); nothing is kept once it is closing
    if($cn->{ws}){
        $cn->{in} = '' if $cn->{ws_closing};
        return _ws_in($cn);
    }
    my $i = index($cn->{in}, "\r\n\r\n");
    if($i < 0){
        return _respond($cn, 431, 'text/plain', "request headers too big\n") if length($cn->{in}) > 16384;
        return;
    }
    my @lines = split /\r\n/, substr($cn->{in}, 0, $i);
    my ($m, $path) = (($lines[0] // '') =~ m{^([A-Z]+) (\S+) HTTP/1\.[01]$});
    return _respond($cn, 400, 'text/plain', "bad request line\n") unless defined $m;
    my %h;
    for my $l (@lines[1 .. $#lines]){
        next unless $l =~ m/^([^:\s]+):\s*(.*?)\s*$/;
        $h{lc $1} = $2;
    }
    return _respond($cn, 501, 'text/plain', "no chunked request bodies\n") if exists $h{'transfer-encoding'};
    my $cl = $h{'content-length'} // 0;
    return _respond($cn, 400, 'text/plain', "bad content-length\n") unless $cl =~ m/^\d+$/;
    my $cap = $p_is_voice->($m, $path) ? $MAX_VOICE : $p_is_upload->($m, $path) ? $MAX_UPLOAD : $MAX_BODY;
    return _respond($cn, 413, 'text/plain', "body too big\n") if $cl > $cap;
    my $start = $i + 4;
    return if length($cn->{in}) < $start + $cl; # the rest of the body is still coming
    my $body = substr($cn->{in}, $start, $cl);
    $cn->{handled} = 1;
    _dispatch($cn, $m, $path, \%h, $body);
    # a WebSocket upgrade: what follows the request is the socket's frames
    if($cn->{ws}){
        substr($cn->{in}, 0, $start + $cl, '');
        return _ws_in($cn);
    }
    return;
}

sub _respond {
    my ($cn, $code, $type, $body, @extra) = @_;
    ai::web_note("$cn->{req} -> $code") if $cn->{req};
    my $head = "HTTP/1.1 $code $STATUS{$code}\r\n"
        ."Content-Type: $type\r\n"
        ."Content-Length: ".length($body)."\r\n"
        ."Cache-Control: no-store\r\n"
        ."X-Content-Type-Options: nosniff\r\n"
        ."Connection: close\r\n";
    $head .= "$_\r\n" for @extra;
    $cn->{handled} = 1;
    $cn->{close_after} = 1;
    $cn->{out} .= "$head\r\n$body";
    _flush($cn);
    return;
}

sub _json {
    my ($cn, $code, $data) = @_;
    return _respond($cn, $code, 'application/json; charset=utf-8', $::JSON->encode($data));
}

# the look-up of a city's place (POST /settings/locate): the geocoder of ai::geo_url, through the web proxy, answers
# on the loop and the connection is answered then (ai::geo_answer makes the answer). The service asks for one
# request at a time and no more than one a second, so a look-up that is running or too soon refuses (429).
our $LOCATE_BUSY = 0;
our $LOCATE_AT   = 0;
sub _locate {
    my ($cn, $city) = @_;
    return _json($cn, 429, {error => 'a look-up is still running: wait for its answer'}) if $LOCATE_BUSY;
    my $now = Time::HiRes::time();
    return _json($cn, 429, {error => 'a look-up was asked a moment ago: wait a second'}) if $now - $LOCATE_AT < 1;
    $LOCATE_BUSY = 1;
    $LOCATE_AT   = $now;
    my $proxy = utils::proxy_for('web'); # a scalar: no proxy returns an empty list, which would shift the arguments below
    loop::http(
        method => 'get', url => ai::geo_url($city), timeout => 15, connect_timeout => 5,
        proxy   => $proxy,
        headers => ['Accept: application/json', 'User-Agent: '.($::ORIG_ENV{AI_GEO_USER_AGENT} // 'aicli/1.0')],
        on_done => sub {
            my ($req) = @_;
            $LOCATE_BUSY = 0;
            return if $cn->{closed};
            my ($code, $data) = ai::geo_answer($req);
            _json($cn, $code, $data);
        },
    );
    return;
}

# The live mic: the page opens a WebSocket for each recording (GET /voice/live, RFC 6455). It sends the recording's audio as binary
# messages (16-bit mono PCM at 16 kHz) and {"type":"end"} as a text message when the mic is off. The server sends
# {"type":"open","live":true} (or false, with "code" 501 for a speech server with no live streams, and the reason), then
# {"type":"words","text":...} as the words are committed, then {"type":"done","text":...,"error":...} and the close. Each
# $LIVE_LAG_EVERY seconds, when it changed, {"type":"lag","seconds":N} says how much of the audio the speech server has not taken
# yet (whole seconds). A socket the page does not use for $LIVE_IDLE seconds is closed, and its stream with it; the page closes it
# to cancel, which drops the stream and its audio.
our $LIVE_IDLE = 120;           # seconds without audio or a message
our $LIVE_MAX_BYTES = 120 * 32000; # 120 seconds of 16-bit mono PCM at 16 kHz
our $LIVE_LAG_EVERY = 1;        # seconds between the lag checks

# --- WebSocket (RFC 6455): the frames of the socket -----------------------------------------------------

our $WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
our $WS_MAX_MESSAGE = 1_000_000; # bytes of one message from the page (a piece is 2.5 KB, 10 s of audio is 320 KB)

# the upgrade: the handshake is answered, and the connection is a socket from then on (its bytes are frames, see _ws_in)
sub _ws_open {
    my ($cn, $acct, $h) = @_;
    my $key = $h->{'sec-websocket-key'} // '';
    return _respond($cn, 400, 'text/plain', "a WebSocket handshake is wanted\n")
        unless ($h->{upgrade} // '') =~ m/\Awebsocket\z/i
            and ($h->{connection} // '') =~ m/\bupgrade\b/i
            and ($h->{'sec-websocket-version'} // '') eq '13'
            and $key =~ m{\A[A-Za-z0-9+/]{22}==\z};
    # a page of another site may not read the socket (no CORS applies to a WebSocket): the host must be the one asked for
    if(defined $h->{origin}){
        my ($origin_host) = $h->{origin} =~ m{\Ahttps?://(.+)\z};
        return _respond($cn, 403, 'text/plain', "wrong origin\n")
            unless defined $origin_host and $origin_host eq ($h->{host} // '');
    }
    $cn->{handled} = 1;
    $cn->{ws} = 1;
    $cn->{live} = {acct => $acct, words => [], bytes => 0, at => Time::HiRes::time(), ended => 0};
    my $accept = MIME::Base64::encode_base64(Digest::SHA::sha1($key.$WS_GUID), '');
    $cn->{out} .= "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        ."Sec-WebSocket-Accept: $accept\r\n\r\n";
    _flush($cn);
    return if $cn->{closed};
    _live_start($cn);
    _ws_idle($cn, $LIVE_IDLE);
    _ws_lag($cn);
    return;
}

# one frame of the server (not masked, as RFC 6455 wants from a server): opcode 1 text, 2 binary, 8 close, 10 pong
sub _ws_frame {
    my ($op, $data) = @_;
    $data //= '';
    my $n = length $data;
    my $head = $n < 126 ? pack('CC', 0x80 | $op, $n)
        : $n < 65536 ? pack('CCn', 0x80 | $op, 126, $n)
        : pack('CCQ>', 0x80 | $op, 127, $n);
    return $head.$data;
}

# a message of the server (JSON, a text frame), unless the socket is closing
sub _ws_json {
    my ($cn, $data) = @_;
    return if $cn->{closed} or $cn->{ws_closing};
    _queue($cn, _ws_frame(1, $::JSON->encode($data)));
    return;
}

# the close frame: the socket is closed once it is out (the stream, if any, is cancelled by _close)
sub _ws_close {
    my ($cn, $code, $reason) = @_;
    return if $cn->{closed} or $cn->{ws_closing};
    $cn->{ws_closing} = 1;
    $cn->{close_after} = 1;
    _queue($cn, _ws_frame(8, pack('n', $code).($reason // '')));
    return;
}

# the last message of a stream, then the close
sub _ws_end {
    my ($cn, $data) = @_;
    _ws_json($cn, $data);
    _ws_close($cn, 1000, '');
    return;
}

# a stream that is over with an error (or none): the page gets the words so far, and the reason
sub _live_fail {
    my ($cn, $why) = @_;
    my $l = $cn->{live} or return;
    _ws_end($cn, {type => 'done', text => live_speech::text_of($l->{words}), error => $why});
    return;
}

# a protocol error of the page: the socket is closed with the reason
sub _ws_fail {
    my ($cn, $code, $why) = @_;
    log::info("live socket: $why");
    _ws_close($cn, $code, $why);
    return;
}

# the socket's stream, opened on the speech server: the open message says whether it is live, the words come as they are
# committed, and the done message ends it
sub _live_start {
    my ($cn) = @_;
    my $l = $cn->{live};
    return _ws_end($cn, {type => 'open', live => \0, code => 503,
        error => 'no live stream: AI_ASR_URL is not set (a recording goes to the whole-recording route)'})
        unless defined live_speech::base_url();
    # the speech language the account chose on the page (its default: en, or AI_ASR_LANGUAGE), as the recognizer takes it
    my $owner = _locale_of($l->{acct});
    my $language = ai::asr_language(defined $owner ? ai::locale_settings($owner)->{speech_language} : undef);
    $l->{job} = live_speech::open_stream(
        language => $language,
        open => sub {
            my ($job, $why, $code) = @_;
            if(defined $why){
                return _ws_end($cn, {type => 'open', live => \0, code => $code == 404 ? 501 : 502,
                    error => $code == 404 ? 'the speech server has no live streams (rocm-inference with --nemotron)' : $why});
            }
            _ws_json($cn, {type => 'open', live => \1});
        },
        update => sub { _ws_json($cn, {type => 'words', text => live_speech::text_of($_[0])}) },
        done   => sub { my ($text, $err) = @_; _ws_end($cn, {type => 'done', text => $text // '', error => $err}) },
    );
    return;
}

# audio from the page: 16-bit mono PCM, a whole number of samples, within the limit, before the end
sub _live_audio {
    my ($cn, $pcm) = @_;
    my $l = $cn->{live};
    return _live_fail($cn, 'the audio is 16-bit mono PCM: a whole number of samples') if length($pcm) % 2;
    return _live_fail($cn, 'the stream is longer than 120 seconds') if $l->{bytes} + length($pcm) > $LIVE_MAX_BYTES;
    return _live_fail($cn, 'the stream is over') if $l->{ended} or !$l->{job} or !live_speech::push_audio($l->{job}, $pcm);
    $l->{bytes} += length $pcm;
    return;
}

# the page's end: the rest of the audio goes out, and the stream ends when the server has the whole of it
sub _live_end_audio {
    my ($cn) = @_;
    my $l = $cn->{live};
    return if $l->{ended};
    $l->{ended} = 1;
    live_speech::end_audio($l->{job}) if $l->{job};
    return;
}

# a whole message from the page: binary is audio, text a JSON object with the type
sub _ws_message {
    my ($cn, $op, $msg) = @_;
    $cn->{live}{at} = Time::HiRes::time() if $cn->{live};
    return _live_audio($cn, $msg) if $op == 2;
    my $d = eval {$::JSON->decode($msg)};
    return _ws_fail($cn, 1003, 'a text message is a JSON object') unless ref $d eq 'HASH';
    return _live_end_audio($cn) if ($d->{type} // '') eq 'end';
    return _ws_fail($cn, 1003, 'a message of an unknown type');
}

# one frame from the page (masked, as RFC 6455 wants from a client); control frames (8, 9, 10) are answered here
sub _ws_frame_in {
    my ($cn, $op, $fin, $data) = @_;
    if($op == 8){ _ws_close($cn, 1000, ''); return }
    if($op == 9){ _queue($cn, _ws_frame(10, $data)) unless $cn->{ws_closing}; return }
    return if $op == 10;
    # a message: its first frame has the opcode, the continuation frames the rest
    my $mop;
    if($op == 0){
        return _ws_fail($cn, 1002, 'a continuation without a message') unless defined $cn->{ws_op};
        $mop = $cn->{ws_op};
        $cn->{ws_buf} .= $data;
    } elsif($op == 1 or $op == 2){
        return _ws_fail($cn, 1002, 'a message before the last one ended') if defined $cn->{ws_op};
        $mop = $op;
        $cn->{ws_buf} = $data;
    } else {
        return _ws_fail($cn, 1002, 'a reserved opcode');
    }
    $cn->{ws_op} = $mop;
    return _ws_fail($cn, 1009, 'the message is too big') if length($cn->{ws_buf}) > $WS_MAX_MESSAGE;
    return unless $fin;
    my $msg = delete $cn->{ws_buf};
    delete $cn->{ws_op};
    _ws_message($cn, $mop, $msg);
    return;
}

# the whole frames the page has sent (in $cn->{in}); a frame that is not whole yet waits for the next read
sub _ws_in {
    my ($cn) = @_;
    while(!$cn->{closed} and !$cn->{ws_closing}){
        return if length($cn->{in}) < 2;
        my ($b0, $b1) = unpack('CC', $cn->{in});
        return _ws_fail($cn, 1002, 'the frames of the page are masked') unless $b1 & 0x80;
        return _ws_fail($cn, 1002, 'reserved bits are set') if $b0 & 0x70;
        my $op = $b0 & 0x0f;
        my $fin = $b0 & 0x80;
        my $len = $b1 & 0x7f;
        my $hl = 2;
        if($len == 126){ return if length($cn->{in}) < 4; $len = unpack('n', substr($cn->{in}, 2, 2)); $hl = 4 }
        elsif($len == 127){ return if length($cn->{in}) < 10; $len = unpack('Q>', substr($cn->{in}, 2, 8)); $hl = 10 }
        if($op >= 8){
            return _ws_fail($cn, 1002, 'a control frame is too big or split') if $len > 125 or !$fin;
        }
        return _ws_fail($cn, 1009, 'the message is too big') if $len > $WS_MAX_MESSAGE;
        return if length($cn->{in}) < $hl + 4 + $len;
        my $mask = substr($cn->{in}, $hl, 4);
        my $data = substr($cn->{in}, $hl + 4, $len);
        substr($cn->{in}, 0, $hl + 4 + $len, '');
        $data ^= substr($mask x (int($len / 4) + 1), 0, $len);
        _ws_frame_in($cn, $op, $fin, $data);
    }
    return;
}

# a socket with no audio and no message for $LIVE_IDLE seconds is closed (the stream with it)
sub _ws_idle {
    my ($cn, $delay) = @_;
    loop::timer($delay, sub {
        return if $cn->{closed} or $cn->{ws_closing} or !$cn->{live};
        my $left = $LIVE_IDLE - (Time::HiRes::time() - $cn->{live}{at});
        return _ws_idle($cn, $left) if $left > 0;
        _live_fail($cn, 'the stream was idle');
    });
    return;
}

# the audio the speech server has not taken yet, in whole seconds: the page shows it ("transcribing, N s behind"). Said when it
# changes, until the socket closes
sub _ws_lag {
    my ($cn) = @_;
    loop::timer($LIVE_LAG_EVERY, sub {
        return if $cn->{closed} or $cn->{ws_closing} or !$cn->{live};
        my $l = $cn->{live};
        my $lag = int(live_speech::backlog($l->{job}) + 0.5);
        if($lag != ($l->{lag} // 0)){
            $l->{lag} = $lag;
            _ws_json($cn, {type => 'lag', seconds => $lag});
        }
        _ws_lag($cn);
    });
    return;
}

# the socket is gone: its stream is cancelled (a stream that is over is not changed by it)
sub _live_drop {
    my ($cn) = @_;
    my $l = delete $cn->{live} or return;
    live_speech::cancel($l->{job}) if $l->{job};
    return;
}

sub _cookie {
    my ($h, $name) = @_;
    return undef unless defined $h;
    return $1 if $h =~ m/(?:^|;\s*)\Q$name\E=([^;\s]*)/;
    return undef;
}

sub _authed {
    my ($h) = @_;
    # behind nginx: nginx has checked the login (auth_request) and sends the secret it shares
    # with the agent (AI_GATE_SECRET); nothing else on the network has it
    return 1 if defined $gate and length($gate) and ($h->{'x-aicli-gate'} // '') eq $gate;
    my $t = _cookie($h->{cookie}, 'aicli_token');
    if(!defined $t and ($h->{authorization} // '') =~ m/^Bearer\s+(\S+)/){
        $t = $1;
    }
    return defined $t && $t eq $token;
}

# A file of a session's project, for the page: a picture or a sound inline (the page shows it), any
# other file as a download. Only what really lies in the project: tools::_resolve gives where a path
# leads, so a link or '..' that leads out of it is refused.
our $MAX_FILE = 100_000_000; # bytes of a file sent to the page
our %FILE_TYPE = (
    png => ['image/png', 1], jpg => ['image/jpeg', 1], jpeg => ['image/jpeg', 1],
    gif => ['image/gif', 1], webp => ['image/webp', 1],
    wav => ['audio/wav', 1], mp3 => ['audio/mpeg', 1], ogg => ['audio/ogg', 1],
    glb => ['model/gltf-binary', 0], stl => ['model/stl', 0],
    txt => ['text/plain; charset=utf-8', 0], md => ['text/plain; charset=utf-8', 0],
    csv => ['text/csv; charset=utf-8', 0], json => ['application/json', 0], pdf => ['application/pdf', 0],
);

# the query of a request as name => value (the values unescaped, as the bytes they are)
sub _query {
    my ($q) = @_;
    my %a;
    foreach my $kv (split /&/, $q // '') {
        my ($k, $v) = split /=/, $kv, 2;
        next unless defined $k and length $k;
        $v //= '';
        $v =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
        $a{$k} = $v;
    }
    return %a;
}

# a tool output the page has not got whole (ai::output_view kept it): the session's outputs/ folder, as text. download=1: a file
sub _output {
    my ($cn, $acct, $q) = @_;
    my %a = _query($q);
    my ($name, $id) = ($a{session} // '', $a{id} // '');
    return _respond($cn, 400, 'text/plain', "a session and the id of an output are wanted\n")
        unless ai::valid_session_name($name) and $id =~ m/\A[A-Za-z0-9_-]{1,120}\z/;
    return _respond($cn, 404, 'text/plain', "no such session of yours\n")
        unless -d "$ai::SESSIONS_DIR/$name" and _owns($acct, ai::session_project($name));
    my $file = "$ai::SESSIONS_DIR/$name/outputs/$id.txt";
    return _respond($cn, 404, 'text/plain', "no such output\n") unless -f $file;
    my $view = $a{download} ? 'attachment' : 'inline';
    return _respond($cn, 200, 'text/plain; charset=utf-8', tools::_read_bytes($file),
        "Content-Disposition: $view; filename=\"output-$id.txt\"",
        "Content-Security-Policy: sandbox");
}

# the page of the history before item N (the page asks for it when the reader goes up): the same checks as the output
sub _history {
    my ($cn, $acct, $q) = @_;
    my %a = _query($q);
    my ($name, $before) = ($a{session} // '', $a{before} // '');
    return _json($cn, 400, {error => 'a session and the item to go back from (before) are wanted'})
        unless ai::valid_session_name($name) and $before =~ m/\A\d{1,9}\z/;
    return _json($cn, 404, {error => 'no such session of yours'})
        unless -d "$ai::SESSIONS_DIR/$name" and _owns($acct, ai::session_project($name));
    return _json($cn, 200, _history_page($name, $before + 0));
}

sub _file {
    my ($cn, $acct, $q) = @_;
    my %a = _query($q);
    my ($name, $rel) = ($a{session} // '', $a{path} // '');
    return _respond($cn, 400, 'text/plain', "a session and the path of a file in its project are wanted\n")
        unless ai::valid_session_name($name) and length($rel) and $rel !~ m{\A/} and $rel !~ m/\x00/;
    return _respond($cn, 404, 'text/plain', "no such session of yours\n")
        unless -d "$ai::SESSIONS_DIR/$name" and _owns($acct, ai::session_project($name));
    my $root = _project_dir($name);
    my $base = eval {tools::_resolve($root)} // '';
    my $real = eval {tools::_resolve("$root/$rel")} // '';
    return _respond($cn, 404, 'text/plain', "no such file in the project\n")
        unless length($base) and length($real) and index($real, "$base/") == 0 and -f $real;
    return _respond($cn, 413, 'text/plain', "the file is bigger than $MAX_FILE bytes\n")
        if -s $real > $MAX_FILE;
    open(my $fh, '<:raw', $real) or return _respond($cn, 404, 'text/plain', "no such file in the project\n");
    local $/;
    my $bytes = <$fh>;
    close($fh);
    my ($leaf) = $real =~ m{([^/]+)\z};
    my ($ext) = $leaf =~ m/\.([A-Za-z0-9]+)\z/;
    my ($type, $inline) = @{$FILE_TYPE{lc($ext // '')} // ['application/octet-stream', 0]};
    (my $file = $leaf) =~ s/[^A-Za-z0-9._-]/_/g;
    my $view = ($inline and !$a{download}) ? 'inline' : 'attachment';
    return _respond($cn, 200, $type, $bytes,
        "Content-Disposition: $view; filename=\"$file\"",
        "Content-Security-Policy: sandbox");
}

# the name of an uploaded file, as it is kept in uploads/: its last part, with the characters of a normal name
# (any extension goes); undef when nothing is left
sub _upload_name {
    return helper_files::upload_name(@_);
}

sub _dispatch {
    my ($cn, $m, $path, $h, $body) = @_;
    my ($p, $q) = split /\?/, $path, 2;
    $q //= '';
    $cn->{req} = "$m $p";

    # the icon (behind nginx it is served there, public; this is the local interface's copy)
    if($m eq 'GET' and ($p eq '/favicon.ico' or $p eq '/favicon.svg')){
        my $file = File::Basename::dirname($html_file)."/$p";
        open(my $ifh, '<:raw', $file) or return _respond($cn, 404, 'text/plain', "no icon\n");
        local $/;
        my $bytes = <$ifh>;
        close($ifh);
        return _respond($cn, 200, $p =~ /\.svg\z/ ? 'image/svg+xml' : 'image/x-icon', $bytes);
    }
    if($p eq '/' and $m eq 'GET'){
        my ($given) = $q =~ m/(?:^|&)token=([0-9a-f]+)/;
        if(defined $given and $given eq $token){
            return _respond($cn, 303, 'text/plain', "see /\n", "Location: /",
                "Set-Cookie: aicli_token=$token; Path=/; HttpOnly; SameSite=Lax".($tls_ctx ? '; Secure' : ''));
        }
        return _respond($cn, 401, 'text/plain', "no valid token: open the address that aicli printed at this start (with ?token=). "
            ."A QR code or address of an earlier start has the token of that start, which is not kept (AI_UI_TOKEN sets one)\n")
            unless _authed($h);
        open(my $fh, '<:raw', $html_file) or return _respond($cn, 500, 'text/plain', "no page\n");
        local $/;
        my $html = <$fh>;
        close($fh);
        # the colours: theme.css, the file the login page links too, inline in the page
        my $theme = '';
        if(open(my $tfh, '<:raw', $theme_file)){
            local $/;
            $theme = <$tfh>;
            close($tfh);
        }
        $html =~ s{/\*theme\.css\*/}{$theme};
        # the highlighter of the code blocks (ai/ui/highlight.js, the rules of highlight.pm), inline too
        my $highlight = '';
        if(open(my $hfh, '<:raw', $highlight_file)){
            local $/;
            $highlight = <$hfh>;
            close($hfh);
        }
        $html =~ s{/\*highlight\.js\*/}{$highlight};
        return _respond($cn, 200, 'text/html; charset=utf-8', $html);
    }

    return _respond($cn, 401, 'text/plain', "not signed in\n") unless _authed($h);
    $cn->{account} = _account($h); # the login's account (undef: the local operator)
    my $acct = $cn->{account};

    # a page of another site may not post here (the cookie would go with it)
    if($m eq 'POST' and defined $h->{origin}){
        # the host must be the one asked for; the scheme may be https (a proxy in front, see nginx)
        my ($origin_host) = $h->{origin} =~ m{\Ahttps?://(.+)\z};
        return _respond($cn, 403, 'text/plain', "wrong origin\n")
            unless defined $origin_host and $origin_host eq ($h->{host} // '');
    }

    # the health panel's figures (health.pm): answered when the server answers, from a cache shared by the pages
    if($m eq 'GET' and $p =~ m{\A/health/(now|history|crashes|live)\z}){
        my $what = $1;
        # the live line under the message box: the page's lease (its samples are pushed as "hw" events) and the last buckets
        return health::live($cn, $acct) if $what eq 'live';
        my %a = _query($q);
        my $range = $a{range} // '10m';
        return _json($cn, 400, {error => 'the range is 10m, day or week'})
            if $what eq 'history' and !health::valid_range($range);
        return health::request($cn, $what, $range, _operator($h, $acct));
    }
    # the inference server's share of the GPU (the health panel's slider): the operator alone reads and sets it
    if($p eq '/health/share' and ($m eq 'GET' or $m eq 'POST')){
        return _json($cn, 403, {error => 'the GPU share is for the operator (the role aicli-operator)'}) unless _operator($h, $acct);
        return health::share($cn) if $m eq 'GET';
        my $d = eval {$::JSON->decode($body // '')};
        my $v = ref $d eq 'HASH' ? $d->{percent} : undef;
        return _json($cn, 400, {error => 'percent: a whole number from 1 to 100'})
            unless defined $v and !ref $v and $v =~ m/\A[0-9]{1,3}\z/ and $v >= 1 and $v <= 100;
        ai::web_note("GPU share set to $v%".(defined $acct ? " by account $acct" : ''));
        return health::share($cn, $v);
    }
    if($p eq '/events' and $m eq 'GET'){
        ai::web_note("page connected to the stream");
        $cn->{streaming} = 1;
        $cn->{handled} = 1;
        $cn->{out} .= "HTTP/1.1 200 OK\r\n"
            ."Content-Type: text/event-stream; charset=utf-8\r\n"
            ."Cache-Control: no-cache\r\n"
            ."X-Accel-Buffering: no\r\n"
            ."Connection: keep-alive\r\n\r\nretry: 1000\n\n";
        # a login's page starts in its own work, before it is sent the state (see _home)
        _home($acct);
        # a page that was here before (the browser sends the ID of the last event it got; the page's own new connection has it
        # in its address): what it missed, and no history
        my %a = _query($q);
        my $missed = _ev_missed($acct, $h->{'last-event-id'} // $a{last});
        push @clients, $cn;
        if (defined $missed) {
            _queue($cn, $missed) if length $missed;
            _queue($cn, _frame(state => _master_state($acct)));
        } else {
            _queue($cn, _frame(state => _master_state($acct)));
            if (_visible($acct, _active_rel())) {
                _queue($cn, _frame(history => _history_data($active)));
                _queue($cn, _frame(@$_)) for _turn_events($active);
            }
        }
        # the ID comes after all of that: a connection cut before here gets it again
        _queue($cn, _ev_id()._frame(ping => {}));
        _queue($cn, _frame(sessions => _sessions_data($acct)));
        _queue($cn, _frame(helpers => _helpers_data($acct)));
        # the models: the list of the last time, asked for again when it is older than AI_MODELS_MAX_AGE (a model copied to
        # the server after the start is then in the page's list at its next load), or asked for now
        _queue($cn, _frame(models => _models_out())) if defined $models;
        _ask_models() if !defined $models or _models_stale();
        return;
    }
    if($p eq '/models' and $m eq 'POST'){
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        my $q = _ask_models();
        return _json($cn, 503, {error => "no session to ask"}) unless defined $q;
        return _json($cn, 202, {queued => $q});
    }
    if($p eq '/model' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body)};
        my $id = ref($d) eq 'HASH' ? $d->{id} : undef;
        return _json($cn, 400, {error => 'a JSON object with the id of the model is wanted'})
            unless defined $id and !ref($id) and $id =~ m/\S/ and length($id) <= 300;
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        # a session on an agent, also one with no worker now: the server keeps the choice for its next open
        if (length(_agent_of_project(_active_rel()) // '')) {
            my $why = _remote_model_set($active, $id);
            return _json($cn, 400, {error => $why}) if defined $why;
            my $q = _to_active({use_model => $id});
            return _json($cn, 503, {error => "no session to switch the model of"}) unless defined $q;
            return _json($cn, 202, {queued => $q});
        }
        my $q = _to_active({model => $id});
        return _json($cn, 503, {error => "no session to switch the model of"}) unless defined $q;
        return _json($cn, 202, {queued => $q});
    }
    # the session's thinking (the menu): its worker sets it at once, also while a turn runs (its next request takes it)
    if($p eq '/thinking' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body)};
        my $level = ref($d) eq 'HASH' ? $d->{level} : undef;
        return _json($cn, 400, {error => 'a JSON object with the level is wanted: default, off, low, medium or high'})
            unless defined $level and !ref($level) and $level =~ m/\A(?:default|on|off|low|medium|high|\d{1,7})\z/;
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        my $q = _to_active({thinking => $level});
        return _json($cn, 503, {error => "no session to set the thinking of"}) unless defined $q;
        # a session on an agent keeps its level here too: the next open of it sends the level (_remote_connect)
        _thinking_kept($active, $level) if $worker{$active} and $worker{$active}{remote};
        return _json($cn, 202, {queued => $q});
    }
    # a file for the active session's project, kept in its uploads/ (a new name when that one is taken): the
    # page names it in the next message, and the model reads it from the project
    if($p eq '/upload' and $m eq 'POST'){
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'})
            unless _owns($acct, _active_rel());
        return _json($cn, 503, {error => 'no session to put the file in'}) unless defined $active;
        my %a = _query($q);
        my $name = _upload_name($a{name});
        return _json($cn, 400, {error => 'a file name is wanted'}) unless defined $name;
        my $root = _project_dir($active);
        my $dir  = "$root/uploads";
        return _json($cn, 403, {error => 'uploads is a link, not a folder'}) if -l $dir;
        mkdir $dir unless -d $dir;
        my $base = eval {tools::_resolve($root)} // '';
        my $real = eval {tools::_resolve($dir)} // '';
        return _json($cn, 500, {error => 'the project has no uploads folder'})
            unless -d $dir and length($base) and length($real) and index($real, "$base/") == 0;
        my $file = tools::free_name("$dir/$name");
        my $part = "$file.part";
        open(my $fh, '>:raw', $part) or return _json($cn, 500, {error => "cannot write $name: $!"});
        print {$fh} $body;
        close($fh) or return _json($cn, 500, {error => "cannot write $name: $!"});
        rename($part, $file) or return _json($cn, 500, {error => "cannot keep $name: $!"});
        (my $leaf = $file) =~ s{\A.*/}{};
        log::audit("session $active: uploaded uploads/$leaf (".length($body)." bytes)");
        return _json($cn, 201, {path => "uploads/$leaf", session => $active, size => length($body)});
    }
    if($p eq '/message' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body)};
        my $text = ref($d) eq 'HASH' ? $d->{text} : undef;
        return _json($cn, 400, {error => "a JSON object with text is wanted"})
            unless defined $text and !ref($text) and $text =~ m/\S/;
        return _json($cn, 400, {error => "slash commands come with the next step"})
            if $text =~ m{^\s*/};
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        # a message to a helper is kept for its report (helpers::user_wrote); a chat gets the talk its helpers had meanwhile, once
        # the message is taken (the note is at its end: "Uploaded:" stays the first line)
        my $helper = (defined $active and defined helpers::place_of($active)) ? 1 : 0;
        my ($note, @said_by) = ($helper or !defined $active) ? ('') : helpers::note_for_chat($active);
        my $q = _to_active({text => $text.$note});
        return _json($cn, 503, {error => "no session to talk to"}) unless defined $q;
        return _json($cn, 429, {error => "too many messages waiting"}) if $q < 0;
        if ($helper) { helpers::user_wrote($active, $text) } else { helpers::note_taken(@said_by) }
        return _json($cn, 202, {queued => $q});
    }
    # the page stops a helper: its task (and its waiting ones) end with the error the chat gets, a talk turn is aborted
    if($p eq '/helper/stop' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body // '')};
        my $name = ref($d) eq 'HASH' ? $d->{session} : undef;
        return _json($cn, 400, {error => 'a session name is wanted'})
            unless defined $name and !ref($name) and length($name);
        return _json($cn, 400, {error => 'not a session name'}) unless ai::valid_session_name($name);
        # the same answer for a session of another account, a session that is no helper, and no session
        return _json($cn, 404, {error => 'there is no such helper'})
            unless -d "$ai::SESSIONS_DIR/$name" and _owns($acct, ai::session_project($name))
                and defined helpers::place_of($name);
        return _json($cn, 409, {error => 'nothing runs in this helper'}) unless helpers::stop_from_page($name);
        log::audit("session $name: stopped on the page");
        return _json($cn, 202, {stopped => $name});
    }
    # the page deletes a helper: one by name, or the offline ones of a list (only when their agent is known to be offline now)
    if($p eq '/helper/delete' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body // '')};
        return _json($cn, 400, {error => 'a JSON object with a session name, or sessions and offline, is wanted'})
            unless ref($d) eq 'HASH';
        if (exists $d->{sessions} or exists $d->{offline}) {
            my $list = $d->{sessions};
            return _json($cn, 400, {error => 'sessions (1 to 200 names) and offline: true are wanted'})
                unless ref($list) eq 'ARRAY' and @$list >= 1 and @$list <= 200 and $d->{offline};
            my (%seen, @names);
            for my $name (@$list) {
                return _json($cn, 400, {error => 'a session name is wanted'}) unless defined $name and !ref($name) and length($name);
                return _json($cn, 400, {error => 'not a session name'}) unless ai::valid_session_name($name);
                return _json($cn, 400, {error => "the name $name is given twice"}) if $seen{$name}++;
                return _json($cn, 404, {error => 'there is no such helper'}) unless _helper_of($acct, $name);
                push @names, $name;
            }
            my (@deleted, @kept);
            for my $name (@names) {
                my $why = helpers::running($name) ? 'it has a running task' : _offline_why($acct, $name);
                if (defined $why) { push @kept, {session => $name, why => $why}; next }
                my $err = _delete_helper($name);
                return _json($cn, 500, {error => $err}) if defined $err;
                push @deleted, $name;
            }
            return _json($cn, 202, {deleted => \@deleted, kept => \@kept});
        }
        my $name = $d->{session};
        return _json($cn, 400, {error => 'a session name is wanted'})
            unless defined $name and !ref($name) and length($name);
        return _json($cn, 400, {error => 'not a session name'}) unless ai::valid_session_name($name);
        return _json($cn, 404, {error => 'there is no such helper'}) unless _helper_of($acct, $name);
        my $err = _delete_helper($name);
        return _json($cn, 500, {error => $err}) if defined $err;
        log::audit("session $name: deleted on the page");
        return _json($cn, 202, {deleted => [$name]});
    }
    if($p eq '/session/delete' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body // '')};
        my $name = ref($d) eq 'HASH' ? $d->{name} : undef;
        return _json($cn, 400, {error => 'a session name is wanted'})
            unless defined $name and !ref($name) and length($name);
        return _json($cn, 400, {error => 'not a session name'}) unless ai::valid_session_name($name);
        return _json($cn, 404, {error => 'there is no such session'})
            unless -d "$ai::SESSIONS_DIR/$name" and _owns($acct, ai::session_project($name));
        # a helper is deleted as the page's delete does it (its task ends, no refusal); any other session waits for its answer
        return _json($cn, 404, {error => 'there is no such session'}) if helpers::deleting($name);
        if (defined helpers::place_of($name)) {
            my $err = _delete_helper($name);
            return _json($cn, 500, {error => $err}) if defined $err;
            return _json($cn, 200, {deleted => $name, session => _shown_active($acct) // ''});
        }
        return _json($cn, 409, {error => 'the session is busy: wait for its answer, then delete it'})
            if $worker{$name} and $worker{$name}{busy};
        my $err = _delete_session($name);
        return _json($cn, 500, {error => $err}) if defined $err;
        return _json($cn, 200, {deleted => $name, session => _shown_active($acct) // ''});
    }
    if($p eq '/session/rename' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body // '')};
        my ($old, $new) = ref($d) eq 'HASH' ? ($d->{name}, $d->{to}) : ();
        return _json($cn, 400, {error => 'a session name and a new name are wanted'})
            unless defined $old and !ref($old) and length($old) and defined $new and !ref($new) and length($new);
        return _json($cn, 400, {error => 'not a session name'})
            unless ai::valid_session_name($old) and ai::valid_session_name($new);
        return _json($cn, 404, {error => 'there is no such session'})
            unless -d "$ai::SESSIONS_DIR/$old" and _owns($acct, ai::session_project($old));
        return _json($cn, 409, {error => 'the session is busy: wait for its answer, then rename it'})
            if $worker{$old} and $worker{$old}{busy};
        return _json($cn, 409, {error => 'the helper has a task: wait for it, then rename it'}) if helpers::busy_task($old);
        my $err = _rename_session($old, $new);
        return _json($cn, 409, {error => $err}) if defined $err and $err =~ m/exists/;
        return _json($cn, 500, {error => $err}) if defined $err;
        return _json($cn, 200, {session => _shown_active($acct) // ''});
    }
    if($p eq '/session' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body)};
        return _json($cn, 400, {error => 'a JSON object with the name of a session, or "new": true, is wanted'})
            unless ref($d) eq 'HASH';
        my $new = $d->{new} ? 1 : 0;
        my $name = $d->{name};
        return _json($cn, 400, {error => 'a session name is wanted'})
            unless $new or (defined $name and !ref($name) and length($name));
        return _json($cn, 400, {error => 'not a session name'})
            unless $new or ai::valid_session_name($name);
        # a session of another account, or a new one in a project of another: refused
        my $rel = $new ? (ref($d->{project}) ? undef : $d->{project}) : ai::session_project($name // '');
        $rel = _active_rel() if $new and !defined $rel;
        return _json($cn, 403, {error => "there is no session or project of yours by that name"})
            unless _owns($acct, $rel);
        # a new session may be given a name (as a project is): it is made, then named
        my $want = $new && defined $name && !ref($name) && length($name) ? $name : undef;
        return _json($cn, 400, {error => 'not a session name'})
            if defined $want and !ai::valid_session_name($want);
        return _json($cn, 409, {error => "there is a session '$want' already"})
            if defined $want and -e "$ai::SESSIONS_DIR/$want";
        return _json($cn, 400, {error => ($last_error || 'the session cannot be used')})
            unless _activate($name, new => $new, project => (ref($d->{project}) ? undef : $d->{project}));
        if (defined $want) {
            my $err = _rename_session($active, $want);
            return _json($cn, 500, {error => $err}) if defined $err;
        }
        return _json($cn, 200, {session => _shown_active($acct)});
    }
    # the agents of the user (remote_hub.pm, through the broker): the enrollment token (shown
    # once), the list, a revocation. The user is the login's (nginx sends it as X-Aicli-User).
    if($p =~ m{\A/agent/(token|list|revoke|machine_revoke)\z} and (($p eq '/agent/token' and $m eq 'POST') or ($p eq '/agent/list' and $m eq 'GET') or ($p eq '/agent/revoke' and $m eq 'POST') or ($p eq '/agent/machine_revoke' and $m eq 'POST'))){
        my $user = $acct // '';
        return _json($cn, 403, {ok => \0, error => 'agents need the login (through nginx), and its name is an account name'})
            unless length $user;
        my $req = {user => $user};
        if ($p eq '/agent/token') {
            $req->{op} = 'enroll_token';
        } elsif ($p eq '/agent/list') {
            $req->{op} = 'agents';
        } else {
            my $d = eval {$::JSON->decode($body // '')};
            return _json($cn, 400, {ok => \0, error => 'a JSON object with the name of the agent is wanted'})
                unless ref($d) eq 'HASH' and defined $d->{name} and !ref($d->{name}) and length($d->{name});
            $req->{op} = $p eq '/agent/machine_revoke' ? 'machine_revoke' : 'agent_revoke';
            $req->{name} = $d->{name};
        }
        _broker_ask($req, sub {
            my ($r) = @_;
            _json($cn, $r->{ok} ? 200 : 502, $r);
        });
        return;
    }
    # a job on one of the login's agents: a program (no shell: the words of the command) for the
    # project's tags; the broker sends it to an online agent of the account that has the tags, and
    # the answer (exit code, output) comes back here. Only the login's own projects.
    if($p eq '/agent/job' and $m eq 'POST'){
        my $user = $acct // '';
        return _json($cn, 403, {ok => \0, error => 'jobs need the login (through nginx)'}) unless length $user;
        my $d = eval {$::JSON->decode($body // '')};
        return _json($cn, 400, {ok => \0, error => 'a JSON object with project, tags, argv and timeout is wanted'})
            unless ref($d) eq 'HASH';
        return _json($cn, 403, {ok => \0, error => 'that project is not yours'})
            unless defined $d->{project} and !ref($d->{project}) and _owns($acct, $d->{project});
        my $timeout = $d->{timeout} // 60;
        return _json($cn, 400, {ok => \0, error => 'a timeout of 1 to 100 seconds is wanted'})
            unless "$timeout" =~ m/\A\d+\z/ and $timeout >= 1 and $timeout <= 100;
        _broker_ask({op => 'exec', project => $d->{project}, tags => $d->{tags}, argv => $d->{argv}, timeout => $timeout + 0}, sub {
            my ($r) = @_;
            if ($r->{ok} and defined $r->{output}) {
                $r->{output} = ai::to_text(MIME::Base64::decode_base64($r->{output}));
            }
            _json($cn, $r->{ok} ? 200 : 502, $r);
        });
        return;
    }
    # a new project: a directory of the login's account (the local operator names it
    # account/project), made here and switched to, so its session is the page's
    if($p eq '/project/new' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body // '')};
        my $name = ref($d) eq 'HASH' ? $d->{name} : undef;
        return _json($cn, 400, {error => 'a JSON object with the name of the project is wanted'})
            unless defined $name and !ref($name) and length($name);
        my $rel;
        if (!defined $acct) {
            # the local operator: account/project
            ($rel) = $name =~ m{\A($ACCOUNT_RE/$PROJECT_RE)\z};
            return _json($cn, 400, {error => 'the name is account/project (both letters, digits, "." "_" or "-")'})
                unless defined $rel;
        } else {
            return _json($cn, 403, {error => 'the login has no account name: no projects for it'})
                unless length $acct;
            return _json($cn, 400, {error => 'a project name is letters, digits, "." "_" or "-" (it starts with a letter or digit)'})
                unless $name =~ m/\A$PROJECT_RE\z/;
            $rel = "$acct/$name";
        }
        return _json($cn, 503, {error => 'no root for the projects'}) unless defined $ai::ROOT and -d $ai::ROOT;
        if (-e "$ai::ROOT/$rel") {
            _audit_project($acct, 'create', $rel, 409, 'exists');
            return _json($cn, 409, {error => "there is a project '$rel' already"});
        }
        my ($account) = $rel =~ m{\A([^/]+)/};
        if (!-d "$ai::ROOT/$account" and !mkdir("$ai::ROOT/$account")) {
            return _json($cn, 500, {error => "cannot make the account's directory: $!"});
        }
        if (!mkdir("$ai::ROOT/$rel")) {
            return _json($cn, 500, {error => "cannot make the project: $!"});
        }
        _audit_project($acct, 'create', $rel, 200);
        _project($rel); # the page switches to it: a session of its own (or the newest one)
        return _json($cn, 200, {project => $rel, session => _shown_active($acct) // ''});
    }
    # where a project runs: this server, or one agent of its account (remote_chat.pm). The idle sessions of the
    # project end, so the next message starts them where it runs now; a busy session refuses the change.
    if($p eq '/project/agent' and $m eq 'POST'){
        my $user = $acct // '';
        return _json($cn, 403, {error => 'a project runs on an agent only for a login (its account)'}) unless length $user;
        my $d = eval {$::JSON->decode($body // '')};
        my ($rel, $agent) = ref($d) eq 'HASH' ? ($d->{project}, $d->{agent}) : ();
        return _json($cn, 400, {error => 'a JSON object with the project and the agent (empty: this server) is wanted'})
            unless defined $rel and !ref($rel) and defined $agent and !ref($agent);
        return _json($cn, 404, {error => 'there is no such project of yours'})
            unless _owns($acct, $rel) and _is_project($rel);
        my $change = sub {
            my ($code, $err) = _set_project_agent($rel, $agent);
            _audit_project($acct, (length($agent) ? "runs on $agent" : 'runs on this server'), $rel, $code // 200, $err);
            return _json($cn, $code, {error => $err}) if defined $err;
            publish(state => _master_state());
            return _json($cn, 200, {project => $rel, agent => $agent});
        };
        return $change->() unless length $agent;
        _agents_of($user, sub {
            my ($agents, $why) = @_;
            return _json($cn, 502, {error => $why}) unless defined $agents;
            return _json($cn, 400, {error => "there is no agent named $agent of yours"})
                unless grep {$_->{name} eq $agent} @$agents;
            $change->();
        });
        return;
    }
    if($p eq '/project/delete' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body // '')};
        my $rel = ref($d) eq 'HASH' ? $d->{name} : undef;
        return _json($cn, 400, {error => 'a project name is wanted'}) unless defined $rel and !ref($rel) and length $rel;
        unless (_owns($acct, $rel) and _is_project($rel)) {
            _audit_project($acct, 'delete', $rel, 404, 'no such project of this login');
            return _json($cn, 404, {error => 'there is no such project of yours'});
        }
        my $force = ref($d) eq 'HASH' && $d->{force} ? 1 : 0;
        my ($code, $err) = _delete_project($rel, $force, $acct);
        _audit_project($acct, $force ? 'delete (forced)' : 'delete', $rel, $code, $err);
        return _json($cn, $code, $code == 200 ? {deleted => $rel} : {error => $err});
    }
    if($p eq '/project/rename' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body // '')};
        my ($old, $to) = ref($d) eq 'HASH' ? ($d->{name}, $d->{to}) : ();
        return _json($cn, 400, {error => 'a project name and the new name are wanted'})
            unless defined $old and !ref($old) and length $old and defined $to and !ref($to) and length $to;
        unless (_owns($acct, $old) and _is_project($old)) {
            _audit_project($acct, 'rename', $old, 404, 'no such project of this login');
            return _json($cn, 404, {error => 'there is no such project of yours'});
        }
        my ($account) = $old =~ m{\A([^/]+)/};
        my $new;
        if (!defined $acct) {
            # the local operator: account/project, or a bare name kept in the project's account
            ($new) = $to =~ m{\A($ACCOUNT_RE/$PROJECT_RE)\z};
            ($new) = "$account/$to" =~ m{\A($ACCOUNT_RE/$PROJECT_RE)\z} unless defined $new;
            return _json($cn, 400, {error => 'the new name is a project name (or account/project)'}) unless defined $new;
        } else {
            return _json($cn, 400, {error => 'a project name is letters, digits, "." "_" or "-"'})
                unless $to =~ m/\A$PROJECT_RE\z/;
            $new = "$account/$to";
        }
        return _json($cn, 400, {error => 'a project keeps its account'})
            unless $new =~ m{\A\Q$account\E/};
        my ($code, $err) = _rename_project($old, $new);
        _audit_project($acct, "rename to $new", $old, $code, $err);
        return _json($cn, $code, $code == 200 ? {project => $new} : {error => $err});
    }
    if($p eq '/project' and $m eq 'POST'){
        my $d = eval {$::JSON->decode($body)};
        my $rel = ref($d) eq 'HASH' ? $d->{name} : undef;
        return _json($cn, 400, {error => 'a JSON object with the name of a project is wanted (empty for the root)'})
            unless defined $rel and !ref($rel);
        return _json($cn, 403, {error => "there is no project '$rel' of yours"}) unless _owns($acct, $rel);
        return _json($cn, 400, {error => ($last_error || 'the project cannot be used')}) unless _project($rel);
        return _json($cn, 200, {session => _shown_active($acct)});
    }
    # the live mic: a WebSocket (see _ws_open)
    if($p eq '/voice/live' and $m eq 'GET'){ return _ws_open($cn, $acct, $h) }
    if($p eq '/voice' and $m eq 'POST'){
        my $type = $h->{'content-type'} // '';
        return _json($cn, 415, {error => "a recording (audio/wav) is wanted"})
            unless $type =~ m{^audio/(?:wav|x-wav|wave)\b}i;
        return _json($cn, 400, {error => "an empty recording"}) unless length $body;
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        # the speech model and language the account chose (none: the defaults), with the recording
        my $owner = _locale_of($acct);
        my $q = _to_active({audio => MIME::Base64::encode_base64($body, ''), asr => (defined $owner ? ai::speech_of($owner) : undef),
            lang => (defined $owner ? ai::locale_settings($owner)->{speech_language} : undef)});
        return _json($cn, 503, {error => "no session to talk to"}) unless defined $q;
        return _json($cn, 429, {error => "too many messages waiting"}) if $q < 0;
        return _json($cn, 202, {queued => $q});
    }
    if($p eq '/abort' and $m eq 'POST'){
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        _send_to($active, {abort => 1}) if defined $active;
        return _json($cn, 200, {ok => \1});
    }
    # take the last n exchanges out of the chat of the active session (a revert in the page)
    if($p eq '/rewind' and $m eq 'POST'){
        my $d = eval { $::JSON->decode($body // '') };
        my $n = ref $d eq 'HASH' ? $d->{n} : undef;
        return _json($cn, 400, {error => "n: the number of exchanges, 1 to 999"})
            unless defined $n and "$n" =~ m/\A[1-9]\d{0,2}\z/;
        return _json($cn, 503, {error => "no session"}) unless defined $active;
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        _send_to($active, {rewind => 0 + $n});
        return _json($cn, 202, {ok => \1});
    }
    # stop a job of the active session (the page's status of the jobs): at once, also during a turn
    if($p eq '/job/cancel' and $m eq 'POST'){
        my $d = eval { $::JSON->decode($body // '') };
        my $id = ref $d eq 'HASH' ? $d->{id} : undef;
        return _json($cn, 400, {error => "id: the job's id, as the status shows it (J1, J2, ...)"})
            unless defined $id and !ref $id and $id =~ m/\AJ\d+\z/;
        return _json($cn, 503, {error => "no session"}) unless defined $active;
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        _send_to($active, {job_cancel => $id});
        return _json($cn, 202, {ok => \1});
    }
    # the whole of a job of the active session (the page's detail of a job; the answer comes as the event jobdetail)
    if($p eq '/job/detail' and $m eq 'POST'){
        my $d = eval { $::JSON->decode($body // '') };
        my $id = ref $d eq 'HASH' ? $d->{id} : undef;
        return _json($cn, 400, {error => "id: the job's id, as the list shows it (J1, J2, ...)"})
            unless defined $id and !ref $id and $id =~ m/\AJ\d+\z/;
        return _json($cn, 503, {error => "no session"}) unless defined $active;
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        _send_to($active, {job_detail => $id});
        return _json($cn, 202, {ok => \1});
    }
    # make the request that failed of the active session's turn again (a restart in the page)
    # make the last request of the active session's chat again, its answer taken out (a redo in the page)
    if($p eq '/redo' and $m eq 'POST'){
        return _json($cn, 503, {error => "no session"}) unless defined $active;
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        _send_to($active, {redo => 1});
        return _json($cn, 202, {ok => \1});
    }
    if($p eq '/restart' and $m eq 'POST'){
        return _json($cn, 503, {error => "no session"}) unless defined $active;
        return _json($cn, 403, {error => 'the session of the page belongs to another account, or there is none'}) unless _owns($acct, _active_rel());
        _send_to($active, {restart => 1});
        return _json($cn, 202, {ok => \1});
    }
    if($p eq '/state' and $m eq 'GET'){
        return _json($cn, 200, _master_state($acct));
    }
    # the locale settings of the active session's account (the page's settings; see ai::locale_line)
    if($p eq '/settings' and $m eq 'GET'){
        return _json($cn, 200, {locale => _locale_data($acct)});
    }
    if($p eq '/settings' and $m eq 'POST'){
        my $d = eval { $::JSON->decode($body // '') };
        return _json($cn, 400, {error => 'settings: a JSON object with any of temperature, measures, timezone, city, lat, lon, speech_language and thinking'})
            unless ref $d eq 'HASH';
        my $owner = _locale_of($acct);
        return _json($cn, 409, {error => 'the page has no session of an account: nothing to keep the settings for'})
            unless defined $owner;
        # what changed: the page saves a field when it changes, and the rest stay as they are kept
        my ($s, $err) = ai::locale_set($owner, {%{ai::locale_settings($owner)}, %$d});
        return _json($cn, 400, {error => $err}) unless $s;
        _send_account($owner);
        publish_each(state => sub { _master_state($_[0]) }); # the other pages of the account see them too
        return _json($cn, 200, {locale => _locale_data($acct)});
    }
    # the speech model of the mic (the page's speech model): one the recognizer lists, or '' for the default. Kept for
    # the account; the recordings of the account's sessions go to it
    if($p eq '/settings/speech' and $m eq 'POST'){
        my $d = eval { $::JSON->decode($body // '') };
        return _json($cn, 400, {error => 'speech: a JSON object with model (one of the recognizer\'s models, or empty for the default)'})
            unless ref $d eq 'HASH';
        return _json($cn, 400, {error => 'speech: model is a name'}) if ref $d->{model};
        my $model = $d->{model} // '';
        $model =~ s/\A\s+|\s+\z//g;
        return _json($cn, 400, {error => "no speech model '$model' in the recognizer's list"})
            if length $model and !grep {$_ eq $model} @asr_models;
        my $owner = _locale_of($acct);
        return _json($cn, 409, {error => 'the page has no session of an account: nothing to keep the speech model for'})
            unless defined $owner;
        my ($kept, $err) = ai::speech_set($owner, $model);
        return _json($cn, 400, {error => $err}) unless defined $kept;
        publish_each(state => sub { _master_state($_[0]) }); # the other pages of the account see it too
        return _json($cn, 200, {speech => _speech_data($acct)});
    }
    # the device's position (the page's "use my position"): the browser's fix, kept for the account while it is fresh;
    # the location tool reports it, the prompt and the chat do not have it
    if($p eq '/settings/position' and $m eq 'POST'){
        my $d = eval { $::JSON->decode($body // '') };
        return _json($cn, 400, {error => 'position: a JSON object with lat, lon and accuracy'}) unless ref $d eq 'HASH';
        my $owner = _locale_of($acct);
        return _json($cn, 409, {error => 'the page has no session of an account: nothing to keep the position for'})
            unless defined $owner;
        my ($fix, $err) = ai::position_set($owner, $d);
        return _json($cn, 400, {error => $err}) unless $fix;
        _send_account($owner);
        publish_each(state => sub { _master_state($_[0]) }); # the other pages of the account see it too
        return _json($cn, 200, {position => _position_data($acct)});
    }
    # the place of a city, looked up on the web (the page's "look up"): the page fills the position in, and the
    # user saves it with the settings. The city goes to the geocoder then, and to no one else.
    if($p eq '/settings/locate' and $m eq 'POST'){
        my $d = eval { $::JSON->decode($body // '') };
        return _json($cn, 400, {error => 'locate: a JSON object with the city'}) unless ref $d eq 'HASH';
        return _json($cn, 409, {error => 'the page has no session of an account: nothing to look up for'})
            unless defined _locale_of($acct);
        my ($city, $err) = ai::city_clean($d->{city});
        return _json($cn, 400, {error => $err}) unless defined $city;
        return _json($cn, 400, {error => 'look up: give a city first'}) unless length $city;
        return _locate($cn, $city);
    }
    if($p eq '/file' and $m eq 'GET'){
        return _file($cn, $acct, $q);
    }
    if($p eq '/output' and $m eq 'GET'){
        return _output($cn, $acct, $q);
    }
    if($p eq '/history' and $m eq 'GET'){
        return _history($cn, $acct, $q);
    }
    # the 3D view of a model (ai/ui/viewer.js) and the three.js files it loads (ai/ui/vendor/three): .js files only
    if($m eq 'GET' and $p =~ m{\A/(?:viewer\.js|vendor/three/[A-Za-z0-9_./-]+\.js)\z} and index($p, '..') < 0){
        my $js_file = File::Basename::dirname($html_file).$p;
        open(my $vfh, '<:raw', $js_file) and -f $js_file
            or return _respond($cn, 404, 'text/plain', "no such file\n");
        local $/;
        my $js = <$vfh>;
        close($vfh);
        return _respond($cn, 200, 'text/javascript; charset=utf-8', $js);
    }
    # the pixel font of the page's font choice (ai/ui/vendor/fonts: the file and its NOTICE and licence)
    if($m eq 'GET' and $p =~ m{\A/vendor/fonts/([A-Za-z0-9_-]+\.woff2)\z}){
        my $font_file = File::Basename::dirname($html_file)."/vendor/fonts/$1";
        open(my $ffh, '<:raw', $font_file) and -f $font_file
            or return _respond($cn, 404, 'text/plain', "no such file\n");
        local $/;
        my $font = <$ffh>;
        close($ffh);
        return _respond($cn, 200, 'font/woff2', $font);
    }
    return _respond($cn, 405, 'text/plain', "method not allowed\n") if $p =~ m{^/(events|message|session|session/delete|session/rename|project|voice|abort|state|settings|settings/locate|settings/position|settings/speech|rewind|restart|redo|file)$};
    return _respond($cn, 404, 'text/plain', "not found\n");
}

1;
