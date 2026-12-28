package remote_chat;
# A chat that runs on a device (see remote_tunnel.pm, remote_hub.pm "The mailboxes"; PLAN.md "remote
# agents"): the agent (`ai.pl --agent --chat`) runs each session as a worker (worker.pm), the same
# process the web interface starts for a local session. The page's side of the session is a socket
# pair here: the worker's socket is bridged to the session's mailboxes on the hub, so the master's
# page and the worker talk as if the worker were local.
#
#   the control mailbox  <agent>/_ctl  (up): the master writes {"open": SESSION, "project": "acme/p"}
#                                      lines; the agent starts the session's worker in its project dir
#   the session          <agent>/SESSION: down = the worker's output (the agent writes), up = the
#                                      page's input (the master writes)
#
# Opening is only a request: the session's input waits in its mailbox until the worker reads it.
use strict; use warnings;

use JSON::XS ();
use POSIX ();
use File::Path ();
use Socket ();
use IO::Handle ();
use remote_tunnel ();

my $JSON = JSON::XS->new->canonical(1)->utf8;
our $REAP_EVERY = 1;   # seconds between the checks of an ended worker's exit

# the agent's side: $args: url, name, token, pin, work (the directory of the projects)
sub new {
    my ($class, %a) = @_;
    my $name = $a{name} // die "remote chat: a name is needed\n";
    my $work = $a{work} // die "remote chat: a working directory is needed\n";
    return bless {url => $a{url}, name => $name, token => $a{token}, pin => $a{pin}, work => $work,
        sessions => {}, cbuf => '', ctl => undef}, $class;
}

sub start {
    my ($self) = @_;
    File::Path::make_path($self->{work});
    $self->{ctl} = remote_tunnel::mail->new(url => $self->{url}, token => $self->{token}, pin => $self->{pin},
        key => "$self->{name}/_ctl", read => 'up', on_data => sub { $self->_control($_[0]) })->start;
    return $self;
}

sub _control {
    my ($self, $bytes) = @_;
    $self->{cbuf} .= $bytes;
    while ($self->{cbuf} =~ s/^([^\n]*)\n//) {
        my $m = eval {$JSON->decode($1)};
        next unless ref($m) eq 'HASH' and defined $m->{open};
        $self->_open($m->{open}, $m->{project});
    }
    return;
}

# the worker of a session in its project's directory (the child is the worker, the parent bridges it)
sub _open {
    my ($self, $session, $project) = @_;
    return if $self->{sessions}{$session};
    return _log("session $session refused: not a session name")
        unless ai::valid_session_name($session) and $session ne '_ctl';
    return _log("session $session refused: the project is account/project, '".($project // '')."'")
        unless defined $project and $project =~ m{\A[A-Za-z0-9][A-Za-z0-9_]{0,95}/[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z};
    my $dir = "$self->{work}/$project";
    File::Path::make_path($dir);
    require worker;
    # the session's directory is made as the web master makes it (the prompt, the chat file)
    eval { ai::in_project($dir, sub { ai::init_session($session) }); 1 }
        or return _log("session $session: cannot start: ".($@ =~ s/\s+\z//r));
    socketpair(my $mine, my $theirs, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or return _log("session $session: no socket: $!");
    my $pid = fork();
    if (!defined $pid) {
        close($mine);
        close($theirs);
        return _log("session $session: cannot fork: $!");
    }
    if (!$pid) {
        # the worker: none of the agent's sockets, timers or transfers
        loop::forget();
        close($mine);
        my $ok = eval { worker::serve($theirs, session => $session, project => $dir); 1 };
        print STDERR "session $session: $@" unless $ok;
        POSIX::_exit($ok ? 0 : 1);
    }
    close($theirs);
    $self->{sessions}{$session} = {pid => $pid};
    _log("session $session of $project started (worker $pid)");
    $self->{sessions}{$session}{mail} = remote_tunnel::attach($mine, url => $self->{url}, token => $self->{token},
        pin => $self->{pin}, key => "$self->{name}/$session", write => 'down', read => 'up',
        on_close => sub { $self->_closed($session) });
    return;
}

# the page's end of the session is gone: the worker's socket is closed (it ends), and it is reaped
sub _closed {
    my ($self, $session) = @_;
    my $s = delete $self->{sessions}{$session} or return;
    _log("session $session ended");
    $self->_reap($s->{pid}, 0);
    return;
}

sub _reap {
    my ($self, $pid, $tries) = @_;
    return if waitpid($pid, POSIX::WNOHANG()) != 0;
    if ($tries >= 5) {
        kill('KILL', $pid);
        waitpid($pid, 0);
        return;
    }
    loop::timer($REAP_EVERY, sub { $self->_reap($pid, $tries + 1) });
    return;
}

sub _log { my ($msg) = @_; log::info("remote chat: $msg"); return }

# the master's side: a socket for the page's worker of a session on an agent. Returns the page's end; the
# other end is bridged to the agent's mailboxes. %a: url, token, pin, agent, session, project.
sub open_session {
    my (%a) = @_;
    socketpair(my $page, my $bridge, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or die "remote chat: no socket: $!\n";
    # the request to open the session first: the control mailbox keeps it until the agent reads it
    my $ctl = remote_tunnel::mail->new(url => $a{url}, token => $a{token}, pin => $a{pin},
        key => "$a{agent}/_ctl", write => 'up');
    $ctl->write($JSON->encode({open => $a{session}, project => $a{project}})."\n");
    remote_tunnel::attach($bridge, url => $a{url}, token => $a{token}, pin => $a{pin},
        key => "$a{agent}/$a{session}", write => 'up', read => 'down');
    $page->autoflush(1);
    return $page;
}

1;
