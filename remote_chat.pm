package remote_chat;
# A chat that runs on a device (see remote_tunnel.pm, remote_hub.pm "The mailboxes"; PLAN.md "remote
# agents"): the agent (`ai.pl --agent --chat`) runs each session as a worker (worker.pm), the same
# process the web interface starts for a local session. The page's side of the session is a socket
# pair here: the worker's socket is bridged to the session's mailboxes on the hub, so the master's
# page and the worker talk as if the worker were local.
#
#   the control mailbox  <agent>/_ctl  (up): the master writes {"open": SESSION, "project": "acme/p",
#                                      "mail": ID, "at": EPOCH} lines; the agent starts the session's worker
#                                      in its project dir
#   the session          <agent>/ID: down = the worker's output (the agent writes), up = the page's
#                                      input (the master writes). ID is random for each open, so a session
#                                      that was closed (its mailboxes closed for ever) can be opened again
#
# Opening is only a request: the session's input waits in its mailbox until the worker reads it. An open
# older than $OPEN_MAX seconds is ignored (it is bytes the hub kept from an earlier time).
use strict; use warnings;

use JSON::XS ();
use POSIX ();
use File::Path ();
use Socket ();
use IO::Handle ();
use remote_tunnel ();

my $JSON = JSON::XS->new->canonical(1)->utf8;
our $REAP_EVERY = 1;   # seconds between the checks of an ended worker's exit
our $OPEN_MAX  = 60;   # seconds an open request is good for (older ones are ignored)

# the agent's side: $args: url, name, token, pin, work (the directory of the projects)
sub new {
    my ($class, %a) = @_;
    my $name = $a{name} // die "remote chat: a name is needed\n";
    my $work = $a{work} // die "remote chat: a working directory is needed\n";
    # the bound project (remote_agent.pm, project_dir): its directory is the work directory; the others go under fallback
    return bless {url => $a{url}, name => $name, token => $a{token}, pin => $a{pin}, work => $work,
        bound => $a{bound}, fallback => $a{fallback},
        sessions => {}, cbuf => '', ctl => undef}, $class;
}

sub start {
    my ($self) = @_;
    File::Path::make_path($self->{work});
    # the control reader is kept (keep): it starts at what the hub keeps, and it is never given up
    $self->{ctl} = remote_tunnel::mail->new(url => $self->{url}, token => $self->{token}, pin => $self->{pin},
        key => "$self->{name}/_ctl", read => 'up', keep => 1, on_data => sub { $self->_control($_[0]) })->start;
    return $self;
}

sub _control {
    my ($self, $bytes) = @_;
    $self->{cbuf} .= $bytes;
    while ($self->{cbuf} =~ s/^([^\n]*)\n//) {
        my $m = eval {$JSON->decode($1)};
        next unless ref($m) eq 'HASH';
        # a restart or update request (remote_agent.pm restart_request): {restart, at, update}
        if (defined $m->{restart}) {
            remote_agent::restart_request($m->{restart}, $m->{at}, $m->{update} ? 1 : 0);
            next;
        }
        next unless defined $m->{open};
        $self->_open($m->{open}, $m->{project}, $m->{mail}, $m->{at});
    }
    return;
}

# the worker of a session in its project's directory (the child is the worker, the parent bridges it). An open
# for a session that has a worker already ends that worker first (its mailbox is replaced by the new one).
sub _open {
    my ($self, $session, $project, $mail, $at) = @_;
    return _log("session $session refused: not a session name")
        unless ai::valid_session_name($session) and $session ne '_ctl';
    return _log("session $session refused: the project is account/project, '".($project // '')."'")
        unless defined $project and $project =~ m{\A[A-Za-z0-9][A-Za-z0-9_]{0,95}/[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z};
    return _log("session $session refused: no mailbox id")
        unless defined $mail and !ref($mail) and $mail =~ m/\A[0-9a-f]{16,64}\z/;
    return _log("session $session: an open of $at is old, ignored")
        unless defined $at and !ref($at) and $at =~ m/\A\d{1,12}\z/ and time() - $at <= $OPEN_MAX;
    return _log("session $session: not opened, the agent restarts")
        if $remote_agent::RESTARTING;
    my $have = $self->{sessions}{$session};
    return if $have and $have->{mail} eq $mail;   # the same open again (read twice): nothing to do
    $self->_end_session($session) if $have;
    my $dir = remote_agent::project_dir(project => $project, bound => $self->{bound},
        work => $self->{work}, fallback => $self->{fallback});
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
        my $ok = eval { worker::serve($theirs, session => $session, project => $dir, mirror => 1); 1 };
        print STDERR "session $session: $@" unless $ok;
        POSIX::_exit($ok ? 0 : 1);
    }
    close($theirs);
    my $s = {pid => $pid, fh => $mine, mail => $mail};
    $self->{sessions}{$session} = $s;
    _log("session $session of $project started (worker $pid)");
    $s->{link} = remote_tunnel::attach($mine, url => $self->{url}, token => $self->{token},
        pin => $self->{pin}, key => "$self->{name}/$mail", write => 'down', read => 'up',
        on_close => sub { $self->_closed($session, $s) });
    return;
}

# the page's end of the session is gone: the worker's socket is closed (it ends), and it is reaped. $s is the
# open that ends; a later open of the session has its own entry, and is not touched.
sub _closed {
    my ($self, $session, $s) = @_;
    return unless ($self->{sessions}{$session} // 0) == $s;
    delete $self->{sessions}{$session};
    _log("session $session ended");
    $self->_reap($s->{pid}, 0);
    return;
}

# a session's worker is ended by the agent itself (an open replaces it): its mailboxes stop, its socket is
# closed (the worker reads the end and goes), and it is reaped
sub _end_session {
    my ($self, $session) = @_;
    my $s = delete $self->{sessions}{$session} or return;
    $s->{link}->stop if $s->{link};
    loop::unwatch($s->{fh});
    close($s->{fh}) or _log("session $session: closing its socket failed: $!");
    _log("session $session ended (opened again)");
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

# the session lines are audit lines: they show on the terminal of a plain --agent run too (as remote_agent.pm does)
sub _log { my ($msg) = @_; log::audit("remote chat: $msg"); return }

# a random id of 12 bytes, in hex: the mailboxes of one open (a session's mailboxes are closed for good at its end, so
# each open has new ones); the device checks it (16 to 64 hex digits)
sub new_mailbox_id {
    open(my $r, '<:raw', '/dev/urandom') or die "remote chat: no random source: $!\n";
    my $raw = '';
    read($r, $raw, 12) == 12 or die "remote chat: no random source\n";
    close($r) or die "remote chat: closing the random source failed: $!\n";
    return unpack('H*', $raw);
}

# The master's side of a restart or an update of an agent: a request in the agent's control mailbox. Returns the
# request's ID (16 to 64 hex digits, the agent checks it). %a: url, token, pin, agent, update (1 or 0).
sub request_restart {
    my (%a) = @_;
    my $id = new_mailbox_id();
    my $ctl = remote_tunnel::mail->new(url => $a{url}, token => $a{token}, pin => $a{pin},
        key => "$a{agent}/_ctl", write => 'up');
    $ctl->write($JSON->encode({restart => $id, at => time, update => ($a{update} ? JSON::XS::true() : JSON::XS::false())})."\n");
    return $id;
}

# the master's side: a socket for the page's worker of a session on an agent. Returns the page's end; the
# other end is bridged to the agent's mailboxes. %a: url, token, pin, agent, session, project.
sub open_session {
    my (%a) = @_;
    socketpair(my $page, my $bridge, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or die "remote chat: no socket: $!\n";
    my $mail = new_mailbox_id();
    # the request to open the session first: the control mailbox keeps it until the agent reads it
    my $ctl = remote_tunnel::mail->new(url => $a{url}, token => $a{token}, pin => $a{pin},
        key => "$a{agent}/_ctl", write => 'up');
    $ctl->write($JSON->encode({open => $a{session}, project => $a{project}, mail => $mail, at => time})."\n");
    my $link = remote_tunnel::attach($bridge, url => $a{url}, token => $a{token}, pin => $a{pin},
        key => "$a{agent}/$mail", write => 'up', read => 'down');
    $page->autoflush(1);
    # list context: the link too, so the master writes to the agent through it (no blocking write to the page's
    # end, which only this process reads: a large write would wait for itself)
    return wantarray ? ($page, $link) : $page;
}
1;
