package worker;
# A session worker: one chat, in a process of its own, served over a socket by
# the master (the web interface, ui.pm). The master forks it and keeps one socket
# per worker. The worker runs the same chat loop as the web interface: its input
# comes from the socket instead of the HTTP routes, its events go back over it.
#
# The socket carries one JSON object per line:
#   master -> worker: {"text": "..."}, {"audio": "base64 WAV", "asr": "model", "lang": "code"}, {"model": "provider/id"},
#                     {"thinking": "level"}, {"account": {"settings": {...}, "position": {...}}}, {"models": 1},
#                     {"state": 1}, {"abort": 1}, {"rewind": N},
#                     {"helpers": 1|0, "place": agent, "services": [...]}, {"is_helper": "name"}, {"helper_result": {id, text|error}},
#                     {"helper_progress": {id, text}}  (helpers.pm: a helper's task and its answers)
#   worker -> master: {"event": "text", "data": {"text": "..."}}, ...
# The events are the ones of the web page (ui::publish). The worker ends when
# the master closes the socket: after its turn, or at once when a turn runs.

use strict; use warnings;

use utils;
use ai;
use ui;
use remote_bind ();
use helper_files ();
use MIME::Base64 ();

our ($sock, $inbuf);
our $MIRROR_ON = 0;   # a worker of a device (remote_chat.pm) mirrors its session; a local one does not

# Serve one session on $fd (a connected socket); returns when the chat ends.
# The kernel confines the worker (landlock, see utils.pm package sandbox): it may
# write in the workspace, the temp directory, the devices of the sandbox policy
# (ai::sandbox_policy) and its own session directory, and nowhere else. Reads are
# not limited. The tools' children inherit the limit: they cannot write elsewhere
# either. Irreversible, so only ever done in the worker. Returns 1 when confined,
# 0 when there is nothing to confine (no workspace, or AI_SANDBOX=off).
sub confine {
    my %p = ai::sandbox_policy() or return 0;
    push @{$p{write}}, $ai::AI_SESSION_DIR if defined $ai::AI_SESSION_DIR;
    return 1 if sandbox::confine(%p);
    # the kernel has no landlock: fine, unless it was asked for
    die "no sandbox: this kernel has no landlock (AI_SANDBOX=".($::ORIG_ENV{AI_SANDBOX} // '').")\n"
        if lc($::ORIG_ENV{AI_SANDBOX} // 'auto') =~ m/^(?:on|yes|1|require)$/;
    return 0;
}

# The account's data (its settings, its device's position), read before confine(): the sandbox may not let the worker
# read the state directory after that (AI_SANDBOX_READ). The thinking of the sessions on default, the time zone of the
# datetime tool, the place of the location tool and of the prompt come from this copy; the master sends each change.
sub read_account {
    $ai::ACCOUNT = undef;
    $ai::ACCOUNT = ai::account_read(ai::locale_account());
    return;
}

# the copy as the master sends it: the settings (the defaults when they are not an object), the position or none
sub _account_copy {
    my ($d) = @_;
    $d = {} unless ref $d eq 'HASH';
    return {settings => (ref $d->{settings} eq 'HASH' ? $d->{settings} : {%ai::LOCALE_DEFAULT}),
        position => (ref $d->{position} eq 'HASH' ? $d->{position} : undef)};
}

sub serve {
    my ($fh, %o) = @_;
    $sock = $fh;
    $MIRROR_ON = $o{mirror} ? 1 : 0;
    $inbuf = '';
    $sock->autoflush(1);
    local $SIG{PIPE} = 'IGNORE'; # a master that went away is an EOF, not a signal
    $::UI = 1; # the web page's chat: the web prompt context, no status line, no terminal
    ai::use_session($o{session}) if defined $o{session};
    # the project of the session: its directory is the process's and its workspace
    if (defined $o{project}) {
        chdir($o{project}) or die "cannot enter the project $o{project}: $!\n";
        ai::set_workspace($o{project});
    }
    read_account();
    confine();
    # ctrl-C stops the turn that runs; the worker goes on (the master ends it)
    $SIG{INT}  = sub { $::ABORT = 1 if $ai::BUSY };
    $SIG{TERM} = sub { $::ABORT = 1 if $ai::BUSY };
    $ui::RELAY = \&_relay;
    $jobs::WAKE = sub { push @ui::queue, {job_turn => 1} }; # a finished job: an idle chat runs its turn
    $ai::EVENT_SINK = \&ui::publish;
    $log::on_error = sub { ui::publish(failed => {text => ai::web_text($_[0])}) };
    loop::watch($sock, \&_readable);
    _relay(state => ui::_state());
    _relay(restart => {on => ai::failed_turn()});
    jobs::announce(); # the session's jobs, with its history, are the page's from the start
    ai::chat_loop();
    ai::cleanup_chat();
    loop::unwatch($sock);
    return 0;
}

# the session's chat and meta files, as the master keeps them (the event "mirror"), when they changed since the last
# copy; a copy that cannot be made is logged, and the chat goes on
our $MIRRORED = '';  # the mirror last sent (its JSON), to send a copy only when it changed
sub _mirror {
    return unless $MIRROR_ON and defined $ai::AI_SESSION_DIR;
    my $copy = eval {remote_bind::files_of($ai::AI_SESSION_DIR)};
    if (!$copy) {
        (my $why = $@ // '') =~ s/\s+\z//;
        log::audit("session mirror not made: $why");
        return;
    }
    my $json = $::JSON->encode($copy);
    return if $json eq $MIRRORED;
    $MIRRORED = $json;
    _relay(mirror => $copy);
    return;
}


sub _relay {
    my ($type, $data) = @_;
    # the session's files go to the master before the turn's end (and after a change of the chat), so the page
    # reads the conversation the chat has: the master keeps a copy of the chat (remote_bind.pm)
    _mirror() if ($type eq 'turn' and ($data->{state} // '') eq 'end') or $type eq 'history';
    print {$sock} $::JSON->encode({event => $type, data => $data})."\n";
    return;
}

sub _readable {
    my $n = sysread($sock, my $buf, 65536);
    if (!$n) {
        # the master closed the socket: no more input, and a running turn stops
        loop::unwatch($sock);
        $::ABORT = 1 if $ai::BUSY;
        $::LOOP = 0;
        return;
    }
    $inbuf .= $buf;
    while ($inbuf =~ s/^([^\n]*)\n//) {
        my $m = eval {$::JSON->decode($1)};
        _message($m) if ref($m) eq 'HASH';
    }
    return;
}

# the master's copy of the chat and meta, written before the session's next turn reads them (a turn reads the chat
# file when it starts). The incoming copy wins, except when the device's chat begins with exactly its bytes: the
# device is ahead (a turn whose mirror was lost), so the device keeps its chat and meta and mirrors them at once.
# An empty incoming chat never overwrites anything.
sub _mirror_in {
    my ($copy) = @_;
    return ui::publish(failed => {text => "the server's copy of the chat is refused: not an object"}) unless ref $copy eq 'HASH';
    my $dir = $ai::AI_SESSION_DIR;
    my $in = defined $copy->{chat} && !ref $copy->{chat} ? MIME::Base64::decode_base64($copy->{chat}) : '';
    return unless length $in;
    my $have = '';
    if (open(my $fh, '<:raw', "$dir/chat")) {
        local $/;
        $have = <$fh> // '';
        close($fh);
    }
    if (length($have) >= length($in) and substr($have, 0, length $in) eq $in) {
        $MIRRORED = '';
        _mirror();
        return;
    }
    my (undef, $err) = remote_bind::store_files($dir, $copy);
    ui::publish(failed => {text => "the server's copy of the chat is refused: $err"}) if defined $err;
    $MIRRORED = '';
    return;
}

# the model the master's session has, with this device's provider (the tunnel): the device needs no list of its own
sub _use_model {
    my ($id) = @_;
    return unless defined $id and !ref $id and $id =~ m{\A[A-Za-z0-9_.:/-]{1,120}\z};
    my $dir = $ai::AI_SESSION_DIR;
    my $ok = eval {
        ai::spew("$dir/model", $id);
        ai::spew("$dir/provider", $ai::MAIN_PROVIDER) if defined $ai::MAIN_PROVIDER;
        $ai::SESSION_MODEL = $id;
        ai::use_provider($ai::MAIN_PROVIDER) if defined $ai::MAIN_PROVIDER;
        1;
    };
    if (!$ok) {
        (my $why = $@ // '') =~ s/\s+\z//;
        ui::publish(failed => {text => "the model of the session cannot be set: $why"});
    }
    return;
}

sub _message {
    my ($m) = @_;
    # the pieces of a file copy (helper_files.pm): a piece asked for, or a piece given; answered in this loop
    if (exists $m->{file_read} or exists $m->{file_write}) {
        helper_files::worker_message($m, sub { ui::publish(@_) });
        return;
    }
    # the helpers (helpers.pm): what this session is, first of all; the answers of its requests to the master
    if (exists $m->{is_helper}) {
        # a helper's own worker: it starts no helper (the tools are off, see ai.pm)
        $ai::IS_HELPER = (defined $m->{is_helper} and !ref $m->{is_helper}) ? $m->{is_helper} : '';
        $ai::HELPERS = 0;
        return;
    }
    if (exists $m->{helpers}) {
        $ai::HELPERS = $m->{helpers} ? 1 : 0;
        tools::helper_place($m->{place}, $m->{services});
        return;
    }
    if (exists $m->{machines}) {
        tools::helper_machines($m->{machines});
        return;
    }
    if (exists $m->{helper_result}) {
        tools::helper_answer($m->{helper_result});
        return;
    }
    if (exists $m->{helper_progress}) {
        tools::helper_progress($m->{helper_progress});
        return;
    }
    if (exists $m->{mirror_in}) {
        # the master's copy of the session (its open's first message), then the model the master's session has
        _mirror_in($m->{mirror_in});
        _use_model($m->{model}) if defined $m->{model};
    } elsif (exists $m->{use_model}) {
        # the page chose a model for this session: the master's files have it too (ui.pm)
        _use_model($m->{use_model});
    } elsif (exists $m->{text}) {
        my $text = $m->{text};
        return unless defined $text and !ref $text and $text =~ m/\S/;
        if ($text =~ m{^\s*/}) {
            ui::publish(failed => {text => "slash commands come with the next step"});
            return;
        }
        push @ui::queue, $text;
    } elsif (exists $m->{model}) {
        push @ui::queue, {model => $m->{model}};
    } elsif (exists $m->{thinking}) {
        # at once, also while a turn runs: the next request takes it (the page hears of it: the thinking event)
        if (!eval {ai::set_thinking($m->{thinking}); 1}) {
            (my $why = $@ // '') =~ s/\s+\z//;
            ui::publish(failed => {text => $why});
        }
    } elsif (exists $m->{account}) {
        # the account's settings or its device's position changed (the master): the worker's copy
        $ai::ACCOUNT = _account_copy($m->{account});
    } elsif ($m->{models}) {
        push @ui::queue, {models => 1};
    } elsif (exists $m->{audio}) {
        require MIME::Base64;
        push @ui::queue, {audio => MIME::Base64::decode_base64($m->{audio}), asr => $m->{asr}, lang => $m->{lang}};
    } elsif ($m->{state}) {
        ui::publish(state => ui::_state());
    } elsif ($m->{abort}) {
        $::ABORT = 1 if $ai::BUSY;
    } elsif (exists $m->{restart}) {
        # the failed request is made again (chat_loop does it, after the turn in progress, if any)
        if ($ai::BUSY) {
            ui::publish(failed => {text => "wait for the answer before a restart"});
            return;
        }
        if (!ai::failed_turn()) {
            ui::publish(failed => {text => "nothing to restart: the last request did not fail"});
            return;
        }
        push @ui::queue, {restart => 1};
    } elsif (exists $m->{redo}) {
        # the last request is made again, its answer taken out (chat_loop does it, after the turn in progress, if any)
        if ($ai::BUSY) {
            ui::publish(failed => {text => "wait for the answer before a redo"});
            return;
        }
        push @ui::queue, {redo => 1};
    } elsif (exists $m->{job_detail}) {
        # a job of the chat, whole, for the page's detail (at once, also while a turn runs)
        my $id = $m->{job_detail} // '';
        if ($id =~ m/\AJ\d+\z/ and $jobs::JOB{$id}) {
            ui::publish(jobdetail => jobs::detail($id));
        } else {
            ui::publish(failed => {text => "no job $id in this chat"});
        }
    } elsif (exists $m->{job_cancel}) {
        # a job of the chat the page's status stops: at once, also while a turn runs (the job's result is then not delivered)
        my $id = $m->{job_cancel} // '';
        return ui::publish(failed => {text => "no job $id in this chat"})
            unless $id =~ m/\AJ\d+\z/ and $jobs::JOB{$id};
        jobs::cancel($id);
    } elsif (exists $m->{rewind}) {
        # the last n exchanges are taken out of the chat (the page shows the history again). A turn that runs is
        # cancelled first, as the stop does, and they come out when it has ended (ui::_apply_rewind)
        my $n = "$m->{rewind}";
        return unless $n =~ m/\A[1-9]\d{0,2}\z/;
        if ($ai::BUSY) {
            $ui::PENDING_REWIND = $n;
            $::ABORT = 1;
            return;
        }
        ui::_rewind($n);
    }
    return;
}

1;
