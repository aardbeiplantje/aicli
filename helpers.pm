package helpers;
# The helpers of a project (PLAN.md, "Plan: helpers", stage 1). A helper is a session of the project with its own history,
# files and checkout; it runs at a place: "" is this server, else an agent of the account (remote_chat.pm). The main chat gives
# it a task through its worker (ai.pm, the tools helper and helpers). The worker's events reach this module (ui.pm,
# _worker_event), which picks the machine, starts the helper's turn, and sends the report back to the asking worker, where
# it is the result of the task's job (package jobs). The worker never talks to the broker.
#
# This module is the master's side only, and it trusts nothing a worker or an agent sends: each event is checked here, and the
# account and the project always come from the master's own data (ai::session_project), never from the message. A helper's
# files are written by the master (its "helper" file, remote_bind::write_atomic); a worker keeps only its own history.
#
# A helper's file "helper" (JSON): {name, place, parent, made, tasks: [{tid, id, task, at, ended, state, report, machine}]},
# with the last $KEEP tasks. The state of a running task lives in %RUN; the file says "running" until it ends.
use strict; use warnings;
use JSON::XS ();
use Time::HiRes ();
use Digest::MD5 ();
use Encode ();
use remote_bind ();
use List::Util ();

our $TASK_MAX = 64 * 1024;     # bytes of a task
our $QUEUE_MAX = 10;           # tasks waiting for one helper
our $KEEP = 20;                # tasks a helper's file keeps
our $REPORT_MAX = 64 * 1024;   # characters the file keeps of a report
our $CHAT_REPORT_MAX = 24 * 1024; # characters of a report the main chat gets as the job's result (the rest: helpers NAME)
our $CHAT_REPORT_HEAD = 12 * 1024; # the part of a long report kept at its start; the end is kept too
our $PROGRESS_GAP = 2;         # seconds between two progress lines to the asker
our $PROGRESS_CHARS = 120;     # characters of one progress line
our $JOBS_WAIT = 15;           # seconds an idle helper waits for undelivered job results with no job running
our $NAME_RX = qr/\A[a-z0-9][a-z0-9_-]{0,31}\z/;
our $ID_RX = qr/\A[0-9a-f]{8,64}\z/;
our $PAGE_STOP = 'stopped by the user on the page'; # the error of a task the page stopped (the chat gets it)
our $SAID_MAX = 5;             # the user's words to a helper kept until its chat or its report gets them (the last ones)
our $SAID_TEXT = 600;          # characters of one word, and of one answer, kept in the file and in a block
our $NOTE_MAX = 4096;          # bytes of the talk the chat gets at its next message (all helpers together)
our $OVERVIEW_MAX = 50;        # helpers the page's row shows
our $TITLE_MAX = 120;          # characters of a task's first line in the list

our %RUN;      # helper session => the task that runs there {tid, id, asker, state, started, progress_at, cancelled}
our %QUEUE;    # helper session => [the tasks waiting, in order]
our %BY;       # "asker\0id" => the task {tid, asker, helper, ...} while it waits or runs (the asking worker's id)
our %FAILED;   # helper session => the text of its last failure in the current task (the report when its turn has none)
our %DOING;    # session => its last progress line (a helper's turn, with or without a task: the page's line under it)
our %PROG_AT;  # session => when its last progress line was taken (the page gets one per $PROGRESS_GAP seconds)
our %TALK_AT;  # helper session => when its turn without a task started
our %DELETING; # helper session => 1 while the page deletes it (ui.pm _delete_helper): not listed, not a task's helper
our %BACK;     # "helper\0tid" => the task whose files are fetched for its chat (their callback is told when it is deleted)

# --- automatic updates (the server updates older agents; see the README, "Restarts and updates") -----------------------
our $COMMIT_RX = qr/\A[0-9a-f]{7,40}(?![0-9a-z])/;   # a version starts with its commit
our $AUTO_TICK = 60;        # seconds between the checks (the first one 60 s after the master's start)
our %AUTO_FLIGHT;           # account => the automatic update in flight (its restart record, see _start_restart)
our %AUTO_SEEN;             # agent => 1 when its update was wanted at the last check too
our %AUTO_FAILED;           # agent => the server version of its failed automatic update (the helpers list says so)
our %AUTO_STOP;             # account => the server version whose automatic updates stopped (after a failure)

sub timeout_limit {
    my $n = $::ORIG_ENV{AI_HELPER_TIMEOUT};
    return defined $n && $n =~ m/\A\d+\z/ && $n > 0 ? 0 + $n : 7200;
}

# --- the names and the machines --------------------------------------------------------------------------------------

# a helper's name as the model gave it: lower case, spaces to dashes; undef when it is not a name
sub clean_name {
    my ($s) = @_;
    return undef unless defined $s and !ref $s;
    (my $n = lc $s) =~ s/^\s+|\s+$//g;
    $n =~ s/\s+/-/g;
    return $n =~ $NAME_RX ? $n : undef;
}

# the machine's word as given: undef for none (empty, none, /, auto), else the trimmed word, lower case
sub machine_word {
    my ($m) = @_;
    return undef unless defined $m and !ref $m;
    (my $w = lc $m) =~ s/^\s+|\s+$//g;
    return undef if $w eq '' or $w =~ m{\A(?:none|/|auto)\z};
    return $w;
}

sub _label { my ($place) = @_; return length($place // '') ? $place : 'this server' }

# an agent's about (remote_hub.pm check_about) in short words: the OS without its codename, the GPUs, the cores, the memory
sub _os_short {
    my ($os) = @_;
    (my $o = $os // '') =~ s/\s*\(.*?\)//g;
    $o =~ s/\s*GNU\/Linux//;
    $o =~ s/^\s+|\s+$//g;
    return $o;
}

# the about of an agent as words: "connected, gfx1151, 32 cores, 125 GB, Debian 13, has gcc cmake hipcc, tags: regular"
sub _short {
    my ($a, $project) = @_;
    my $ab = $a->{about} // {};
    my @tags = @{$a->{tags} // []};
    my @w = ($a->{online} ? 'connected' : 'not connected');
    push @w, @{$ab->{gpu} // []};
    push @w, _version_words($a, $ab);
    push @w, 'automatic update failed' if (($AUTO_FAILED{$a->{name} // ''} // '') eq (utils::version() // ''));
    push @w, "$ab->{cores} cores" if defined $ab->{cores};
    push @w, "$ab->{memory_gb} GB" if defined $ab->{memory_gb};
    my $os = _os_short($ab->{os});
    push @w, $os if length $os;
    push @w, 'has '.join(' ', @{$ab->{programs}}) if @{$ab->{programs} // []};
    push @w, 'tags: '.join(', ', @tags) if @tags;
    push @w, "has the checkout of $a->{project}"
        if defined $a->{project} and defined $project and length $project and $a->{project} eq $project;
    return join(', ', @w);
}

# the agent's version (about.version, its commit first) against the server's: another version is said, and a detached
# agent (restart 1) says that it does not update itself
sub _version_words {
    my ($a, $ab) = @_;
    my $v = $ab->{version} // '';
    return () unless length $v;
    my @w = ("version ".((split ' ', $v)[0]));
    my $server = utils::version() // '';
    if (((split ' ', $v)[0] // '') ne ((split ' ', $server)[0] // '')) {
        push @w, "another version than the server ($server)";
        push @w, "does not update itself: it runs detached" if ($a->{restart} // 0) == 1;
    }
    return @w;
}

# the machines as the page and the model read them: this server, then the agents of the account
sub machines_text {
    my ($agents, $project) = @_;
    my @lines = ("this server: here");
    push @lines, "$_->{name}: "._short($_, $project) for sort {$a->{name} cmp $b->{name}} @{$agents // []};
    return join("\n", @lines);
}

# the connected machines for the helper tool's text (sent once at a worker's start): "strix (gfx1151, 32 cores; gcc
# cmake hipcc; has the checkout of this project)"; the worker keeps at most five and 720 characters of them
sub machine_lines {
    my ($agents, $project) = @_;
    my @out;
    for my $a (sort {$a->{name} cmp $b->{name}} grep {$_->{online}} @{$agents // []}) {
        my $ab = $a->{about} // {};
        my @head = (@{$ab->{gpu} // []});
        push @head, "$ab->{cores} cores" if defined $ab->{cores};
        my @tail;
        push @tail, join(' ', @{$ab->{programs}}) if @{$ab->{programs} // []};
        push @tail, 'has the checkout of this project'
            if defined $a->{project} and defined $project and length $project and $a->{project} eq $project;
        my $in = join('; ', grep {length} (join(', ', @head), @tail));
        push @out, length $in ? "$a->{name} ($in)" : $a->{name};
    }
    return \@out;
}

# the place a machine word names: '' for this server, else an agent's name (exact, then a unique prefix of at least 4
# characters, then a unique tag). Returns (place) or (undef, why). Connection is checked by the caller.
sub named_place {
    my ($word, $agents) = @_;
    return '' if $word =~ m{\A(?:this server|server|here|local)\z};
    my @names = map {$_->{name}} @{$agents // []};
    my ($exact) = grep {lc $_ eq $word} @names;
    return $exact if defined $exact;
    if (length($word) >= 4) {
        my @pre = grep {index(lc $_, $word) == 0} @names;
        return $pre[0] if @pre == 1;
        return (undef, "the machine '$word' is not unique: ".join(', ', @pre)) if @pre > 1;
    }
    my @tag = grep {my $a = $_; grep {lc $_ eq $word} @{$a->{tags} // []}} @$agents;
    return $tag[0]{name} if @tag == 1;
    return (undef, "the machine '$word' is not unique (its tags match ".join(', ', map {$_->{name}} @tag).")") if @tag > 1;
    # a GPU word or a program of exactly one connected agent (what the agent announced about itself)
    my @hw = grep {my $a = $_; $a->{online} and grep {lc $_ eq $word}
        @{($a->{about} // {})->{gpu} // []}, @{($a->{about} // {})->{programs} // []}} @$agents;
    return $hw[0]{name} if @hw == 1;
    return (undef, "the machine '$word' is not unique (it has it: ".join(', ', map {$_->{name}} @hw).")") if @hw > 1;
    return (undef, "there is no machine '$word'");
}

# The place of a task, from the machine given, the helper's place (undef: no helper yet), and the chat's place. Returns
# (place) or (undef, why). Pure: the agents come in. The rules are the plan's: a named machine is used (the helper keeps
# its place); with none, a helper keeps its own place, else the one connected agent other than the chat's place, else this
# server when the chat runs on an agent; several connected agents are a question for the model (the list is the reason).
sub choose_place {
    my ($given, $agents, $asker, $helper, $name, $project) = @_;
    my $word = machine_word($given);
    if (defined $word) {
        my ($place, $why) = named_place($word, $agents);
        return (undef, "$why. ".machines_hint($agents)) unless defined $place;
        if ($place ne '') {
            my ($a) = grep {$_->{name} eq $place} @$agents;
            return (undef, "the agent $place is not connected now: start it with ai.pl --agent. ".machines_hint($agents))
                unless $a and $a->{online};
        }
        return (undef, "the helper '$name' runs on "._label($helper).": use another name for a helper on " . _label($place))
            if defined $helper and $helper ne $place;
        return ($place, undef);
    }
    return ($helper, undef) if defined $helper and $helper ne $asker;
    return (undef, "the helper '$name' runs at the place of this chat: name the machine to use it (".machines_hint($agents).")")
        if defined $helper;
    my @c = grep {$_->{online} and $_->{name} ne $asker} @{$agents // []};
    return ($c[0]{name}, undef) if @c == 1;
    return ('', undef) if !@c and $asker ne '';
    return (undef, "no agent is connected for the task: start one with ai.pl --agent, or name this server (machine: this server)")
        if !@c;
    # the one connected agent whose bound project (its checkout) is this chat's project
    my @bound = grep {$_->{online} and defined $_->{project} and length $project and $_->{project} eq $project} @{$agents // []};
    return ($bound[0]{name}, undef) if @bound == 1;
    return (undef, "several machines are connected: name one with machine (".machines_hint($agents).")");
}

sub machines_hint {
    my ($agents) = @_;
    my @c = map {"$_->{name}: "._short($_)} sort {$a->{name} cmp $b->{name}} @{$agents // []};
    return 'machines: this server'.(@c ? '; '.join('; ', @c) : '');
}

# --- the helper's file and its sessions ------------------------------------------------------------------------------

my $JSON = JSON::XS->new->canonical(1)->utf8;

sub _file { my ($s) = @_; return "$ai::SESSIONS_DIR/$s/helper" }

# a helper's record, or undef when the session is not a helper's
sub record {
    my ($s) = @_;
    return undef unless ai::valid_session_name($s // '');
    my $text = ai::slurp(_file($s)) // return undef;
    my $h = eval {$JSON->decode($text)};
    return ref $h eq 'HASH' ? $h : undef;
}

# the record written, with the error returned (the caller logs it); the file keeps the last $KEEP tasks
sub _save {
    my ($s, $rec) = @_;
    my @t = @{$rec->{tasks} // []};
    splice(@t, 0, @t - $KEEP) if @t > $KEEP;
    $rec->{tasks} = \@t;
    my $ok = eval {remote_bind::write_atomic(_file($s), $JSON->encode($rec)); 1};
    log::audit("helper $s: its file cannot be written: ".(($@ // '') =~ s/\s+\z//r)) unless $ok;
    return $ok ? undef : 'the file cannot be written';
}

# the place of a session that is a helper: its place (possibly ''), or undef for any other session
sub place_of {
    my ($s) = @_;
    my $rec = record($s) or return undef;
    return $rec->{place} // '';
}

# a helper the page is deleting (its directory is not removed yet): not listed, not a task's helper
sub deleting { my ($s) = @_; return $DELETING{$s // ''} ? 1 : 0 }

# the helper of a project by its name: its session, or undef
sub find {
    my ($rel, $name) = @_;
    for my $s (@{ai::get_sessions()}) {
        next unless (ai::session_project($s) // '') eq $rel;
        next if $DELETING{$s};
        my $rec = record($s) or next;
        return $s if ($rec->{name} // '') eq $name;
    }
    return undef;
}

# the session's chat as the master keeps it (the mirror, or the local chat), its messages in order
sub _messages {
    my ($s) = @_;
    my $text = ai::slurp("$ai::SESSIONS_DIR/$s/chat") // return ();
    my @m;
    for my $line (split /\n/, $text) {
        my $r = eval {$JSON->decode($line)};
        push @m, $r if ref $r eq 'HASH';
    }
    return @m;
}

sub _text_of {
    my ($m) = @_;
    my $c = $m->{content};
    return '' unless defined $c;
    return $c unless ref $c;
    return join('', map {ref $_ eq 'HASH' ? ($_->{text} // '') : ''} @$c) if ref $c eq 'ARRAY';
    return '';
}

# the report of a task: the last answer of the helper after the task's own message (found by its marker); undef when none
sub _report {
    my ($s, $tid) = @_;
    my @m = _messages($s);
    my $start;
    for my $i (reverse 0 .. $#m) {
        next unless ($m[$i]{role} // '') eq 'user' and index(_text_of($m[$i]), "[helper task $tid]") >= 0;
        $start = $i;
        last;
    }
    return undef unless defined $start;
    # the words the user typed to the helper while the task ran: the report is the answer before the first of them (the
    # answer to the words is not the task's); with no answer before them, the last answer after the task's message
    my $stop = scalar @m;
    for my $i ($start + 1 .. $#m) {
        next unless _typed($m[$i]);
        $stop = $i;
        last;
    }
    for my $i (reverse $start + 1 .. $stop - 1) {
        next unless ($m[$i]{role} // '') eq 'assistant';
        my $t = _text_of($m[$i]);
        return $t if $t =~ m/\S/;
    }
    return undef unless $stop < @m;
    for my $i (reverse $start + 1 .. $#m) {
        next unless ($m[$i]{role} // '') eq 'assistant';
        my $t = _text_of($m[$i]);
        return $t if $t =~ m/\S/;
    }
    return undef;
}

# a message the user typed (not a tool's result, not a job's, not a task's own message, which starts with its marker)
sub _typed {
    my ($m) = @_;
    return ai::is_user_input($m) && _text_of($m) !~ m/\A\[helper task / ? 1 : 0;
}

# --- restarts of an agent (the restart_agent tool; remote_chat.pm request_restart, remote_agent.pm restart_request) ----------
# The chat asks for a restart (or an update: update yes) of one of its account's agents. The agent is asked through its
# control mailbox, and the answer is the job's result once the agent is back (its start is later than the one before).
# A chat on the agent itself is answered at once, and the restart comes when its turn is over (restart_after_turn).

our $RESTART_BACK = 150;    # seconds an agent may take to come back after a restart
our $UPDATE_BACK  = 2700;   # seconds an agent may take to come back after an update (its running job, at most 10 minutes, and a build)
our $CHECK_EVERY  = 3;      # seconds between the checks of an agent's start
our %RESTARTING;            # agent name => 1 while its restart (or update) is asked and not yet back
our %RESTART_WAIT;          # "asker\0id" => the restart of a chat's job while it waits (cancel stops the waiting)
our %RESTART_LATER;         # asking session => {agent, update, account}: the restart when its turn is over

sub _restart {
    my ($asker, $id, $req) = @_;
    return _fail($asker, $id, "a helper starts no helper and restarts no agent") if defined record($asker);
    my ($rel, $account) = _account_of($asker);
    return _fail($asker, $id, "restarting an agent is for the projects of an account") unless defined $account;
    my $given = $req->{machine};
    return _fail($asker, $id, "the machine is a word") if defined $given and ref $given;
    my $update = $req->{update} ? 1 : 0;
    my $force = $req->{force} ? 1 : 0;
    my $asker_place = ui::_agent_of_project($rel) // '';
    _with_agents($account, sub {
        my ($agents, $why) = @_;
        return _fail($asker, $id, "the agents of the account cannot be asked now: $why") unless defined $agents;
        my ($place, $err) = _restart_place($given, $agents, $asker_place);
        return _fail($asker, $id, $err) unless defined $place;
        my ($a) = grep {$_->{name} eq $place} @$agents;
        my $refused = _restart_check($a, $update);
        return _fail($asker, $id, $refused) if defined $refused;
        return _fail($asker, $id, "a restart of $place is under way: wait for it") if $RESTARTING{$place};
        my $own = $place eq $asker_place ? 1 : 0;   # the chat's own turn is not busy: it ends after the answer
        unless ($force) {
            my @busy = _busy_on($account, $place, $own ? $asker : undef);
            return _fail($asker, $id, "$place is busy (".join(', ', @busy).") and a restart would end them: wait for them, or ask again with force")
                if @busy;
        }
        if ($own) {
            $RESTART_LATER{$asker} = {agent => $place, update => $update, account => $account};
            _reply($asker, {helper_result => {id => $id, text => "$place ".($update ? 'updates itself and ' : '')."restarts when this answer is over"}});
            log::audit("restart of $place asked by $asker: after its turn");
            return;
        }
        _start_restart($asker, $id, $account, $a, $update);
    });
    return;
}

# the agent a restart is asked of: the named one (a word), else the chat's own, else the one connected agent. Returns
# (name) or (undef, why). This server is never restarted from here.
sub _restart_place {
    my ($given, $agents, $asker_place) = @_;
    my $word = machine_word($given);
    if (defined $word) {
        my ($place, $why) = named_place($word, $agents);
        return (undef, $why) unless defined $place;
        return (undef, "this server is deployed, not restarted from here") if $place eq '';
        return ($place);
    }
    return ($asker_place) if length $asker_place;
    my @c = grep {$_->{online}} @$agents;
    return (undef, "no agent is connected: start one with ai.pl --agent") unless @c;
    return (undef, "several machines are connected: name one with machine (".join(', ', map {$_->{name}} @c).")") if @c > 1;
    return ($c[0]{name});
}

# why an agent cannot be restarted (undef when it can)
sub _restart_check {
    my ($a, $update) = @_;
    return "the agent is not known to the broker: start it with ai.pl --agent" unless $a;
    my $name = $a->{name};
    return "the agent $name is not connected now: start it with ai.pl --agent" unless $a->{online};
    return "the agent $name was started without agent.sh of this version (no restart): stop it and start it once with the new agent.sh"
        unless ($a->{restart} // 0) > 0;
    return "the agent $name runs detached, and a detached agent does not update itself: agent.sh --stop, then start it without -d (in tmux or as a service)"
        if $update and $a->{restart} < 2;
    return undef;
}

# the names of what runs on an agent of the account: the chats' sessions with a busy worker there, the helper tasks running
# or waiting there ($except: a session that is not counted)
sub _busy_on {
    my ($account, $place, $except) = @_;
    my @names;
    for my $s (sort keys %ui::worker) {
        next if defined $except and $s eq $except;
        my $w = $ui::worker{$s} or next;
        next unless ($w->{remote} // '') eq $place and $w->{busy};
        my (undef, $acct) = _account_of($s);
        next unless defined $acct and $acct eq $account;
        push @names, _name_of($s);
    }
    my %helpers = map {($_ => 1)} (keys %RUN, keys %QUEUE);
    for my $h (sort keys %helpers) {
        next unless place_of($h) eq $place;
        my (undef, $acct) = _account_of($h);
        next unless defined $acct and $acct eq $account;
        push @names, "helper "._name_of($h);
    }
    return @names;
}

# the restart itself: the host of the account must run (its token makes the control mailbox's writes), the request is
# written to the agent's control mailbox, and the wait for the agent's start begins
sub _start_restart {
    my ($asker, $id, $account, $a, $update, %extra) = @_;
    my $place = $a->{name};
    ui::_host_for($account, sub {
        my ($why) = @_;
        if (defined $why) {
            $extra{on_done}->(undef, $why) if $extra{on_done};   # no request was sent: the caller ends its flight
            return _fail($asker, $id, "the agent $place cannot be asked: $why");
        }
        my $rec = {agent => $place, update => $update, asker => $asker, id => $id, account => $account,
            t0 => Time::HiRes::time(), started => ($a->{started} // 0), version => ($a->{about}{version} // ''),
            deadline => time() + ($update ? $UPDATE_BACK : $RESTART_BACK), on_done => $extra{on_done}};
        $extra{on_rec}->($rec) if $extra{on_rec};
        $RESTARTING{$place} = 1;
        $RESTART_WAIT{"$asker\0$id"} = $rec if defined $asker and defined $id;
        remote_chat::request_restart(url => $ui::AGENT_URL, token => $ui::HOST{$account}{token}, agent => $place, update => $update);
        log::audit(($update ? "update" : "restart")." of $place asked by ".($asker // 'a chat turn'));
        _progress_line($rec, $update ? "updating $place: the newest version is built there, this can take minutes"
            : "restarting $place");
        loop::timer($CHECK_EVERY, sub { _check_back($rec) });
    });
    return;
}

sub _progress_line {
    my ($rec, $text) = @_;
    return unless defined $rec->{asker} and defined $rec->{id};
    _reply($rec->{asker}, {helper_progress => {id => $rec->{id}, text => substr($text, 0, $PROGRESS_CHARS)}});
    return;
}

# the agent's start is later than the one before, and it is online: back. The deadline ends the wait.
sub _check_back {
    my ($rec) = @_;
    ui::_agents_of($rec->{account}, sub {
        my ($agents) = @_;
        my ($a) = $agents ? grep {$_->{name} eq $rec->{agent}} @$agents : ();
        if ($a and $a->{online} and ($a->{started} // 0) > $rec->{started}) {
            return _restart_done($rec, $a);
        }
        return _restart_done($rec, undef) if time() >= $rec->{deadline};
        loop::timer($CHECK_EVERY, sub { _check_back($rec) });
    });
    return;
}

# the end of a restart: the result of the job (unless its wait was cancelled), the agent is free again
sub _restart_done {
    my ($rec, $a) = @_;
    delete $RESTARTING{$rec->{agent}};
    $rec->{on_done}->($rec, $a) if $rec->{on_done};
    delete $RESTART_WAIT{"$rec->{asker}\0$rec->{id}"} if defined $rec->{asker} and defined $rec->{id};
    my $secs = int(Time::HiRes::time() - $rec->{t0} + 0.5);
    my $name = $rec->{agent};
    my $old = $rec->{version};
    my ($msg, $err);
    if (!$a) {
        $err = $rec->{update}
            ? "$name did not come back in ".int($UPDATE_BACK / 60)." minutes after its update: agent.sh's output on the machine shows why"
            : "$name did not come back in $RESTART_BACK s: agent.sh's output on the machine shows why";
    } elsif ($rec->{update}) {
        my $new = $a->{about}{version} // '';
        if (((split ' ', $new)[0] // '') eq ((split ' ', $old)[0] // '')) {
            $msg = "$name is back with the same version $new: nothing newer, or the update failed (agent.sh's output on the machine says which)";
        } else {
            $msg = "$name updated from $old to $new in $secs s";
        }
    } else {
        $msg = "$name restarted in $secs s, version ".($a->{about}{version} // 'unknown');
    }
    log::audit("restart of $name: ".($err // $msg));
    return unless defined $rec->{asker} and defined $rec->{id} and !$rec->{cancelled};
    _reply($rec->{asker}, {helper_result => {id => $rec->{id}, defined $err ? (error => $err) : (text => $msg)}});
    return;
}

# --- the automatic updates: the server asks an older agent to update itself, one try per agent and server version -------

# the account's projects, from the directory of the projects: an account with a project is asked (see auto_update_tick)
sub _accounts {
    my %seen;
    for my $p (glob("$ai::ROOT/*/*")) {
        next unless -d $p;
        my ($acct) = $p =~ m{\A\Q$ai::ROOT\E/([^/]+)/[^/]+\z} or next;
        next unless $acct =~ m/\A[A-Za-z0-9][A-Za-z0-9_]{0,95}\z/;
        $seen{$acct} = 1;
    }
    return sort keys %seen;
}

# is an agent's automatic update in flight (a restart of its account's agent asked by the server)?
sub auto_updating {
    my ($agent) = @_;
    return 0 unless defined $agent and length $agent;
    for my $f (values %AUTO_FLIGHT) { return 1 if $f->{agent} eq $agent }
    return 0;
}

# the file of the automatic updates: {account => {agents => {name => {server, at}}, stopped => server version}}, in BASE_DIR.
# undef when it cannot be read as that (then nothing is asked: the file is kept as it is)
sub _auto_read {
    my $file = "$ai::BASE_DIR/auto-update.json";
    return {} unless -e $file;
    open(my $fh, '<', $file) or return undef;
    my $text = do { local $/; <$fh> };
    close($fh);
    my $d = eval { $JSON->decode($text // '') };
    return ref($d) eq 'HASH' ? $d : undef;
}

# written atomically and checked: 1, or undef (the reason is logged)
sub _auto_write {
    my ($d) = @_;
    my $file = "$ai::BASE_DIR/auto-update.json";
    my $tmp = "$file.tmp$$";
    open(my $fh, '>', $tmp) or return log_fail("cannot write $tmp: $!");
    my $wrote = print {$fh} $JSON->encode($d);
    my $closed = close($fh);
    unless ($wrote and $closed) { unlink($tmp); return log_fail("cannot write $tmp: $!") }
    unless (rename($tmp, $file)) { my $e = $!; unlink($tmp); return log_fail("cannot rename $tmp to $file: $e") }
    return 1;
}

sub log_fail { my ($why) = @_; log::error("automatic update: $why"); return undef }

# an agent whose update is wanted now: connected, restart 2 (it can update), auto_update on, a version it announced whose
# commit (its first word) is not the server's
sub _auto_wanted {
    my ($a, $sc) = @_;
    return 0 unless $a->{online} and ($a->{restart} // 0) == 2 and ($a->{auto_update} // 1);
    my $v = $a->{about}{version} // '';
    return 0 unless $v =~ $COMMIT_RX;   # not known: not older either
    return 0 if ((split ' ', $v)[0] // '') eq $sc;
    return 1;
}

# the timer of the checks (ui.pm): each account with a project, one agent at a time
sub auto_update_tick {
    my $server = utils::version() // '';
    my $sc = (split ' ', $server)[0] // '';
    return unless $sc =~ $COMMIT_RX;
    for my $acct (_accounts()) {
        ui::_agents_of($acct, sub {
            my ($agents) = @_;
            _auto_account($acct, $agents, $server) if defined $agents;
        });
    }
    return;
}

sub _auto_account {
    my ($acct, $agents, $server) = @_;
    return if defined $AUTO_STOP{$acct} and $AUTO_STOP{$acct} eq $server;
    return if $AUTO_FLIGHT{$acct};   # the first one is still updating: the next is asked when it is back or its time is over
    my $sc = (split ' ', $server)[0] // '';
    for my $a (sort {$a->{name} cmp $b->{name}} @$agents) {
        my $name = $a->{name};
        my $ok = _auto_wanted($a, $sc) && !$RESTARTING{$name} && !_busy_on($acct, $name, undef) ? 1 : 0;
        my $seen = $AUTO_SEEN{$name} // 0;   # wanted at the last check too
        $AUTO_SEEN{$name} = $ok;
        next unless $ok and $seen;
        my $file = _auto_read();
        if (!defined $file) {
            log::error("automatic update: $ai::BASE_DIR/auto-update.json cannot be read: no update is asked");
            return;
        }
        my $acct_rec = $file->{$acct} //= {};
        next if (($acct_rec->{agents}{$name}{server} // '') eq $server);   # asked before for this server version: once only
        $acct_rec->{agents}{$name} = {server => $server, at => time()};
        my $written = _auto_write($file);
        return unless $written;   # the request is not sent when its record is not kept
        log::audit("automatic update of $name (account $acct) asked: the server is $server");
        $AUTO_FLIGHT{$acct} = {agent => $name};
        _start_restart(undef, undef, $acct, $a, 1, on_rec => sub { $AUTO_FLIGHT{$acct}{rec} = $_[0] }, on_done => sub {
            my ($rec, $new) = @_;
            delete $AUTO_FLIGHT{$acct};
            return log::audit("automatic update of $name not asked: the host of $acct is not up ($new)") if !$rec;
            my $old_sc = ((split ' ', $rec->{version} // '')[0] // '') if $rec;
            my $back_same = $new && (((split ' ', $new->{about}{version} // '')[0] // '') eq ($old_sc // '\0'));
            if (!$new or $back_same) {
                $AUTO_STOP{$acct} = $server;
                $AUTO_FAILED{$name} = $server;
                log::error("automatic update of $name failed: ".($new ? "it came back with the version it had" : "it did not come back")
                    .": the automatic updates of account $acct stop for server version $server");
            } else {
                delete $AUTO_FAILED{$name};
                log::audit("automatic update of $name done");
            }
        });
        return;   # one per account at a time
    }
    return;
}

# a restart asked of a chat's own agent: when that chat's turn is over (ui.pm, _apply_pending). The job was answered
# already, so nothing is replied; the account's current agent start is looked up for the wait.
sub restart_after_turn {
    my ($asker) = @_;
    my $r = delete $RESTART_LATER{$asker} or return;
    _with_agents($r->{account}, sub {
        my ($agents) = @_;
        my ($a) = $agents ? grep {$_->{name} eq $r->{agent}} @$agents : ();
        my $refused = _restart_check($a, $r->{update});
        return log::audit("restart of $r->{agent} after the turn of $asker: $refused") if defined $refused;
        _start_restart(undef, undef, $r->{account}, $a, $r->{update});
    });
    return;
}

# --- the events of the workers (ui.pm, _worker_event) -----------------------------------------------------------------

sub _reply {
    my ($asker, $msg) = @_;
    return unless $ui::worker{$asker};   # the asker is gone: its report is in the helper's file
    ui::_send_to($asker, $msg);
    return;
}

# a request of a worker: task, list or cancel. $asker is the worker's session, from the master's own table.
sub from_worker {
    my ($asker, $req) = @_;
    return unless ref $req eq 'HASH';
    my $id = $req->{id};
    my $op = $req->{op} // '';
    return log::audit("session $asker: a helper request without a valid id is refused")
        unless defined $id and !ref $id and $id =~ $ID_RX;
    return _reply($asker, {helper_result => {id => $id, error => "the helper request is not known: $op"}})
        unless $op =~ m/\A(?:task|list|cancel|restart)\z/;
    return _cancel($asker, $id) if $op eq 'cancel';
    return _list($asker, $id, $req) if $op eq 'list';
    return _restart($asker, $id, $req) if $op eq 'restart';
    return _task($asker, $id, $req);
}

# the account and the project of a session: the master's own data. undef when it is not an account's project.
sub _account_of {
    my ($s) = @_;
    my $rel = ai::session_project($s) // '';
    my $account = ui::_project_account($rel);
    return ($rel, $account);
}

sub _fail {
    my ($asker, $id, $why) = @_;
    _reply($asker, {helper_result => {id => $id, error => $why}});
    return;
}

sub _task {
    my ($asker, $id, $req) = @_;
    return _fail($asker, $id, "a helper starts no helper: this chat is a helper's") if defined record($asker);
    my ($rel, $account) = _account_of($asker);
    return _fail($asker, $id, "helpers are for the projects of an account") unless defined $account;
    my $name = clean_name($req->{name});
    return _fail($asker, $id, "a helper name is needed: 1 to 32 letters, digits, - or _ (for example builds)")
        unless defined $name;
    my $task = $req->{task};
    return _fail($asker, $id, "the task is empty") unless defined $task and !ref $task and $task =~ m/\S/;
    return _fail($asker, $id, "the task is longer than ".int($TASK_MAX / 1024)." KB: put the detail in a file of the project")
        if length($task) > $TASK_MAX;
    my $given = $req->{machine};
    return _fail($asker, $id, "the machine is a word") if defined $given and ref $given;
    my @files = helper_files::files_arg($req->{files});
    return _fail($asker, $id, "a task takes ".$helper_files::TASK_FILES." files at most")
        if @files > $helper_files::TASK_FILES;
    my $helper = find($rel, $name);
    my $asker_place = ui::_agent_of_project($rel) // '';
    my $hplace = defined $helper ? place_of($helper) : undef;
    _with_agents($account, sub {
        my ($agents, $why) = @_;
        return _fail($asker, $id, "the agents of the account cannot be asked now: $why")
            if !defined $agents and defined machine_word($given) and machine_word($given) !~ m{\A(?:this server|server|here|local)\z};
        my ($place, $err) = choose_place($given, $agents // [], $asker_place, $hplace, $name, (split m{/}, $rel, 2)[1]);
        return _fail($asker, $id, $err) unless defined $place;
        # a file of this chat: checked here when this server has it; on the same place it is used as it is
        if (@files and $asker_place eq '') {
            my $root = ui::_project_dir($asker);
            for my $f (@files) {
                my $size = eval {helper_files::check_local($root, $f)};
                return _fail($asker, $id, "file $f cannot be sent: ".(defined $size ? 'no reason' : _why_err())) unless defined $size;
            }
        }
        if (!defined $helper) {
            $helper = _make($asker, $rel, $name, $place);
            return _fail($asker, $id, "the helper '$name' cannot be made") unless defined $helper;
        }
        my $q = $QUEUE{$helper} //= [];
        return _fail($asker, $id, "the helper '$name' has $QUEUE_MAX tasks waiting: wait for one to end")
            if @$q >= $QUEUE_MAX;
        my $tid = _hex(12);
        my $rec = {tid => $tid, id => $id, asker => $asker, helper => $helper, task => $task, state => 'queued',
            at => time(), place => $place, asker_place => $asker_place, files_in => [@files],
            same => ($place eq $asker_place ? 1 : 0)};
        $BY{"$asker\0$id"} = $rec;
        push @$q, $rec;
        my $file = record($helper) // {name => $name, place => $place, parent => $asker, made => time(), tasks => []};
        push @{$file->{tasks}}, {tid => $tid, task => $task, at => time(), state => 'queued', machine => _label($place),
            asker => $asker};
        _save($helper, $file);
        ui::publish_helpers();
        log::audit("helper $name: task $tid queued at "._label($place)." (asked by $asker)");
        _next($helper);
    });
    return;
}

# the agents of an account, asked when the broker can be asked: $cb->(\@agents) or $cb->(undef, why)
sub _with_agents {
    my ($account, $cb) = @_;
    return $cb->([]) unless ui::broker_configured();
    ui::_agents_of($account, sub {
        my ($agents, $why) = @_;
        return $cb->(undef, $why) unless defined $agents;
        $cb->($agents);
    });
    return;
}

# the agents and the lines of their typed tools (remote_tools.pm), none when the broker does not say: $cb->($agents, \@lines)
sub _with_typed {
    my ($account, $cb) = @_;
    _with_agents($account, sub {
        my ($agents) = @_;
        return $cb->($agents, []) unless ui::broker_configured();
        ui::_broker_ask({op => 'remote_tools', user => $account}, sub {
            my ($r) = @_;
            my @with = grep {@{$_->{tools} // []}} @{ref $r eq 'HASH' && $r->{ok} ? $r->{agents} // [] : []};
            $cb->($agents, @with ? [split /\n/, tools::_remote_list_text(\@with)] : []);
        });
    });
    return;
}

# a new helper: its session in the project, made as a new session is (no page switch), with its place in the file
sub _make {
    my ($asker, $rel, $name, $place) = @_;
    my $dir = ai::project_path($rel);
    my $s;
    for (1 .. 5) {
        my $try = "helper-$name-"._hex(8);
        next if -e "$ai::SESSIONS_DIR/$try";
        $s = $try;
        last;
    }
    return undef unless defined $s;
    my $ok = eval {
        ai::in_project($dir, sub { ai::init_session($s) });
        ai::spew("$ai::SESSIONS_DIR/$s/cwd", "$dir\n");
        1;
    };
    if (!$ok) {
        log::audit("helper $name cannot be made: ".(($@ // '') =~ s/\s+\z//r));
        return undef;
    }
    return undef if _save($s, {name => $name, place => $place, parent => $asker, made => time(), tasks => []});
    log::audit("helper $name made as $s at "._label($place)." (asked by $asker)");
    ui::publish_each(sessions => sub { ui::_sessions_data($_[0]) });
    ui::publish_helpers();
    return $s;
}

sub _hex { my ($n) = @_; return join '', map {sprintf '%x', int rand 16} 1 .. $n }

# the next queued task of a helper starts when none runs: its worker, the model the asking chat has (when the helper has none),
# and the task's message, with the preamble that tells the helper what its answer is
sub _next {
    my ($s) = @_;
    return if $RUN{$s};
    my $q = $QUEUE{$s} or return;
    my $rec = shift @$q or return;
    delete $QUEUE{$s} unless @$q;
    _mark_interrupted($s, $rec->{tid});
    $rec->{state} = 'running';
    $rec->{started} = Time::HiRes::time();
    $rec->{progress_at} = 0;
    $RUN{$s} = $rec;
    # the worker is made now: a worker that fails at once has ended the task already (worker_gone, with its reason)
    my $w = ui::_worker_for($s);
    if (!$w) {
        return _finish($s, $rec, 'failed', "the helper cannot be started at "._label($rec->{place}));
    }
    _set_state($s, $rec->{tid}, 'running');
    # the files the task names go to the helper first (another place: copied; the same place: used as they are)
    return _bring_in($s, $rec) if @{$rec->{files_in}} and !$rec->{same};
    $rec->{task_files} = $rec->{files_in};
    return _start($s, $rec);
}

# the turn of a task starts: the helper's text, its timer; the task's own report is what the chat gets back
sub _start {
    my ($s, $rec) = @_;
    my $w = $ui::worker{$s} or return _finish($s, $rec, 'failed', "the helper cannot be started at "._label($rec->{place}));
    delete $FAILED{$s};
    _prepare($s, $rec->{asker});
    ui::_send_to($s, {text => _text($rec)});
    $w->{pending}++;
    my $limit = timeout_limit();
    loop::timer($limit, sub {
        my $cur = $RUN{$s};
        return unless $cur and $cur->{tid} eq $rec->{tid};
        ui::_send_to($s, {abort => 1});
        _finish($s, $cur, 'failed', "the task ran longer than $limit seconds (AI_HELPER_TIMEOUT) and was stopped");
    });
    log::audit("helper ".(_name_of($s))." starts task $rec->{tid} at "._label($rec->{place})." (asked by $rec->{asker})");
    return;
}

sub _name_of { my ($s) = @_; my $r = record($s); return $r ? $r->{name} : $s }

# the helper has the model and provider of the asking chat when it has its own none yet
sub _prepare {
    my ($s, $asker) = @_;
    my $dir = "$ai::SESSIONS_DIR/$s";
    return if -s "$dir/model";
    for my $f (qw(model provider)) {
        my $v = ai::slurp("$ai::SESSIONS_DIR/$asker/$f") // next;
        next unless length $v;
        ai::spew("$dir/$f", $v);
    }
    return;
}

sub _text {
    my ($rec) = @_;
    return "[helper task $rec->{tid}]\n"
        ."This is a task from the main chat of the project. The user does not see this chat, and the main chat sees your work only "
        ."through your last answer. Work it out without asking back for what you can find out yourself. Do not force-push, and do not "
        ."delete anything outside the project's directory: report such a step instead of doing it. Your last answer is the report: "
        ."what was done, the result, the commit ids, the files made with their paths, and what is still open. To give files "
        ."to the chat, end the report with a line `Files: path, path` (paths of the project).\n"
        .(@{$rec->{task_files} // []} ? "\nFiles for this task: ".join(', ', @{$rec->{task_files}}).".\n" : '')
        ."\nTask:\n".$rec->{task};
}

sub _set_state {
    my ($s, $tid, $state, $extra) = @_;
    my $file = record($s) or return;
    for my $t (@{$file->{tasks} // []}) {
        next unless ($t->{tid} // '') eq $tid;
        $t->{state} = $state;
        $t->{ended} = time() if $state =~ m/\A(?:done|failed|cancelled)\z/;
        %$t = (%$t, %$extra) if $extra;
    }
    _save($s, $file);
    ui::publish_helpers();
    return;
}

# a task is over: its state and report are kept, the asking chat gets the report (or the error) as the task's result, and the
# helper's next task starts
sub _finish {
    my ($s, $rec, $state, $text) = @_;
    return unless $rec and !$rec->{done};
    $rec->{done} = 1;
    $rec->{state} = $state;
    $rec->{ended} = Time::HiRes::time();
    delete $RUN{$s} if $RUN{$s} and $RUN{$s}{tid} eq $rec->{tid};
    delete $BY{"$rec->{asker}\0$rec->{id}"};
    # the files the report names, and the ones its tools made, come to the chat before its report is given
    my @want = $state eq 'done' ? _files_out($rec, $text) : ();
    return _bring_back($s, $rec, $text, \@want) if @want;
    return _end($s, $rec, $state, $text, '');
}

# how a task that was cut short ends: the page's stop is an error for the chat (it asked for nothing); a cancel of the chat is
# not told back (the chat asked for it)
sub _stop_of {
    my ($rec) = @_;
    return $rec->{page_stop} ? ('failed', $PAGE_STOP) : ('cancelled', 'cancelled');
}

# the task is over: the report (or the error) goes to the chat, then the helper's next task starts
sub _end {
    my ($s, $rec, $state, $text, $lines) = @_;
    my $secs = sprintf '%.0f', $rec->{ended} - ($rec->{started} // $rec->{at} // $rec->{ended});
    if ($state eq 'done') {
        my $label = _label($rec->{place});
        my $name = _name_of($s);
        # the words the user wrote to the helper meanwhile go to the chat with the report, and are not kept again
        my $talk = _said_block($s);
        $lines = ($lines // '').$talk if length $talk;
        _set_state($s, $rec->{tid}, 'done', {report => substr($text, 0, $REPORT_MAX)});
        _reply($rec->{asker}, {helper_result => {id => $rec->{id},
            text => "helper $name on $label:\n"._cut_report($text, $name).($lines // '')}});
    } else {
        _set_state($s, $rec->{tid}, $state, {report => $text});
        _reply($rec->{asker}, {helper_result => {id => $rec->{id}, error => $text}}) unless $state eq 'cancelled';
    }
    log::audit("helper "._name_of($s)." task $rec->{tid} $state after $secs s");
    _next($s);
    return;
}

# the error of a check that said no (helper_files.pm dies with the reason)
sub _why_err { my $e = $@ // ''; $e =~ s/\n.*//s; $e =~ s/[\x00-\x1f\x7f]+/ /g; return length($e) ? $e : 'unknown' }

# a progress line of a file copy, shown as the task's progress (at most one per PROGRESS_GAP, see helper_files.pm)
sub _note {
    my ($rec, $line) = @_;
    _reply($rec->{asker}, {helper_progress => {id => $rec->{id}, text => substr("".($line // ''), 0, $PROGRESS_CHARS)}});
    return;
}

# the files of a helper's report: the Files line, then the files its tools made (once each)
sub _files_out {
    my ($rec, $text) = @_;
    my (%seen, @out);
    for my $p (helper_files::parse_files($text), @{$rec->{tool_files} // []}) {
        next if $seen{$p}++;
        push @out, $p;
    }
    return @out;
}

# a human size of a file: KB below a megabyte, else MB with one decimal
sub _human {
    my ($n) = @_;
    return $n < 1024 * 1024 ? sprintf('%d KB', int(($n + 1023) / 1024)) : sprintf('%.1f MB', $n / (1024 * 1024));
}

# the files to the helper: copied from the chat's project into the helper's uploads/ (before its turn). A file that cannot be
# sent fails the task with its path and the reason; the turn does not start.
sub _bring_in {
    my ($s, $rec) = @_;
    $rec->{copying} = 1;   # the helper's idle reports (its jobs, a turn that ends) do not end the task before its turn
    helper_files::copy_files(src => $rec->{asker}, dst => $s, paths => $rec->{files_in}, verb => 'sending',
        progress => sub { _note($rec, $_[0]) },
        done => sub {
            my ($res) = @_;
            return unless $RUN{$s} and $RUN{$s} == $rec;   # the task is over already (or the helper is deleted)
            delete $rec->{copying};
            return _finish($s, $rec, _stop_of($rec)) if $rec->{cancelled};
            if (my ($bad) = grep {defined $_->{error}} @$res) {
                return _finish($s, $rec, 'failed', "file $bad->{path} cannot be sent: $bad->{error}");
            }
            $rec->{task_files} = [map {$_->{dst_path}} @$res];
            return _start($s, $rec);
        });
    return;
}

# the files of a report to the chat: copied from the helper's project into the chat's uploads/ (or used as they are on the
# same place), then the report with a "Files here" line; a file that cannot be fetched is one line of its reason
sub _bring_back {
    my ($s, $rec, $text, $want) = @_;
    my $asker = $rec->{asker};
    my $name = _name_of($s);
    my $local_asker = $rec->{asker_place} eq '' ? 1 : 0;
    if ($rec->{same}) {
        my (@ok, @lines);
        for my $p (@$want) {
            if ($rec->{place} eq '' and $local_asker) {
                my $size = eval {helper_files::check_local(ui::_project_dir($asker), $p)};
                if (defined $size) {
                    push @ok, "$p (" ._human($size).")";
                    ui::publish(file => {path => $p, session => $asker});
                } else {
                    push @lines, "file $p could not be fetched: "._why_err();
                }
            } else {
                push @ok, $p;   # the same agent: its project is the chat's project, the file is there
            }
        }
        my $lines = (@ok ? "\nFiles here: ".join(', ', @ok) : '').join('', map {"\n$_"} @lines);
        return _end($s, $rec, 'done', $text, $lines);
    }
    my $key = "$s\0$rec->{tid}";
    $BACK{$key} = $rec;
    helper_files::copy_files(src => $s, dst => $asker, paths => $want, verb => 'fetching',
        progress => sub { _note($rec, $_[0]) },
        done => sub {
            my ($res) = @_;
            delete $BACK{$key};
            return if $rec->{gone};   # the helper was deleted meanwhile: its chat got the error then
            my (@ok, @lines);
            for my $r (@$res) {
                if (defined $r->{error}) {
                    push @lines, "file $r->{path} could not be fetched: $r->{error}";
                    next;
                }
                push @ok, "$r->{dst_path} ("._human($r->{size}).")";
                ui::publish(file => {path => $r->{dst_path}, session => $asker}) if $local_asker;
            }
            my $lines = (@ok ? "\nFiles here: ".join(', ', @ok) : '').join('', map {"\n$_"} @lines);
            return _end($s, $rec, 'done', $text, $lines);
        });
    return;
}

# a file a tool of a helper made while its task runs: the task's file, for the report (a remote helper's file is refused
# by the page's events; this only notes it)
sub note_file {
    my ($s, $path) = @_;
    my $rec = $RUN{$s} or return;
    return unless defined $path and !ref $path and length $path;
    $rec->{tool_files} //= [];
    push @{$rec->{tool_files}}, $path unless grep {$_ eq $path} @{$rec->{tool_files}};
    return;
}

# a long report, for the main chat: its start and its end, and a line that says what was cut and where to read more
sub _cut_report {
    my ($text, $name) = @_;
    return $text if length($text) <= $CHAT_REPORT_MAX;
    my $tail = $CHAT_REPORT_MAX - $CHAT_REPORT_HEAD;
    my $cut = length($text) - $CHAT_REPORT_HEAD - $tail;
    return substr($text, 0, $CHAT_REPORT_HEAD)
        ."\n[... $cut characters of the report are cut here: helpers $name shows its last tasks, and the history with a search ...]\n"
        .substr($text, -$tail);
}

# the helper's worker's turn ended or its job results came: when nothing of the task is left, the task is over (the report
# is the helper's last answer), a failure when there is none; undefined jobs wait $JOBS_WAIT seconds, then the task ends
sub check {
    my ($s) = @_;
    my $rec = $RUN{$s} or return;
    my $w = $ui::worker{$s} or return;
    return if $w->{busy} or $w->{pending};
    if ($rec->{cancelled}) {
        return _finish($s, $rec, _stop_of($rec));
    }
    return if $rec->{copying};   # the task's files are still going to the helper: its turn has not started
    my $jobs = $w->{jobs} // 0;
    if ($jobs > 0) {
        my $running = grep {($_->{state} // '') eq 'running'} @{$w->{joblist}{list} // []};
        return if $running;   # the job's end comes to the chat, and checks again
        $rec->{jobs_since} //= time();
        if (time() - $rec->{jobs_since} < $JOBS_WAIT) {
            loop::timer($JOBS_WAIT, sub { check($s) });
            return;
        }
    }
    my $report = _report($s, $rec->{tid});
    if (defined $report) {
        return _finish($s, $rec, 'done', $report);
    }
    my $why = $FAILED{$s} // 'the helper gave no answer';
    return _finish($s, $rec, 'failed', $why);
}

sub running { my ($s) = @_; return $RUN{$s} ? 1 : 0 }

# the state a task shows: a task the file says queued or running, with no live entry in this process (the server restarted or
# the process ended), was interrupted
sub _shown_state {
    my ($s, $t) = @_;
    my $state = $t->{state} // '';
    return $state unless $state eq 'queued' or $state eq 'running';
    my %live = map {($_->{tid} => 1)} (($RUN{$s} // ()), @{$QUEUE{$s} // []});
    return $live{$t->{tid} // ''} ? $state : 'interrupted';
}

# the file's tasks that were cut off are marked interrupted (before the helper gets its next task; $keep is that task)
sub _mark_interrupted {
    my ($s, $keep) = @_;
    my $file = record($s) or return;
    my $changed = 0;
    for my $t (@{$file->{tasks} // []}) {
        next unless ($t->{state} // '') =~ m/\A(?:queued|running)\z/;
        next if defined $keep and ($t->{tid} // '') eq $keep;
        next if _shown_state($s, $t) eq ($t->{state} // '');
        $t->{state} = 'interrupted';
        $t->{ended} = time();
        $changed = 1;
    }
    _save($s, $file) if $changed;
    return;
}

# a helper's turn starts: a task cancelled while its text was still on the way is stopped now (an abort is only taken by a
# turn that runs, so the cancel sent before the turn did nothing)
sub turn_started {
    my ($s) = @_;
    my $rec = $RUN{$s} or return;
    ui::_send_to($s, {abort => 1}) if $rec->{cancelled};
    return;
}

# the asking chat's session of a helper's running task, or undef
sub asker_of {
    my ($s) = @_;
    my $rec = $RUN{$s} or return undef;
    return $rec->{asker};
}

# the helper's turn failed: its text is what the task says when the helper gives no answer
sub note_failed {
    my ($s, $text) = @_;
    return unless $RUN{$s} and defined $text and !ref $text;
    $FAILED{$s} = substr($text, 0, 500);
    return;
}

# the helper's progress: the tool it runs, at most one line each $PROGRESS_GAP seconds, clipped. The line is the page's "doing"
# of the helper while its task runs, and of its turn when it has no task (the page talk); the asking chat gets it for a task only
sub progress {
    my ($s, $data) = @_;
    my $rec = $RUN{$s};
    my $now = Time::HiRes::time();
    return if $now - ($PROG_AT{$s} // 0) < $PROGRESS_GAP;
    my $line = (split /\n/, ($data->{text} // ''))[0] // '';
    $line =~ s/[\x00-\x1f\x7f]+/ /g;
    $line =~ s/\A\s+//;
    $line =~ s/\s+\z//;
    return unless length $line;
    return unless $rec or _talking($s);   # a chat's tools are not a helper's line
    $PROG_AT{$s} = $now;
    $DOING{$s} = substr($line, 0, $PROGRESS_CHARS);
    ui::publish_helpers();
    _reply($rec->{asker}, {helper_progress => {id => $rec->{id}, text => substr($line, 0, $PROGRESS_CHARS)}}) if $rec;
    return;
}

# a turn of a session is on: the helper's page state (a turn without a task is its talk); a session that is no helper is not one
sub turn_event {
    my ($s, $start) = @_;
    delete $DOING{$s};
    return unless record($s);
    if ($start) { $TALK_AT{$s} = time() unless $RUN{$s} } else { delete $TALK_AT{$s} }
    ui::publish_helpers();
    return;
}

# a turn runs in the session (its worker is busy) and the session is a helper
sub _talking {
    my ($s) = @_;
    my $w = $ui::worker{$s};
    return ($w and $w->{busy} and record($s)) ? 1 : 0;
}

# the helper has a task that runs or waits: its session cannot be deleted or renamed now
sub busy_task {
    my ($s) = @_;
    return ($RUN{$s} or @{$QUEUE{$s} // []}) ? 1 : 0;
}

# the helper's worker is gone (its agent went away, or it ended): the running task and the waiting ones fail
sub worker_gone {
    my ($s, $why) = @_;
    my $tail = "its history is kept: give the task again to go on";
    my $text = (defined $why && length $why ? $why : "the helper stopped")."; $tail";
    # the queue goes first: a task that ends starts the next one, and there is no worker to start it on
    my $rec = delete $RUN{$s};
    my @waiting = @{delete $QUEUE{$s} // []};
    _finish($s, $rec, $rec->{cancelled} ? _stop_of($rec) : ('failed', $text)) if $rec;
    _finish($s, $_, 'failed', $text) for @waiting;
    return;
}

# the asking chat asked to stop a task: a waiting one goes at once, a running one is stopped (its turn is ended, the next task
# starts when it has ended: see check)
sub _cancel {
    my ($asker, $id) = @_;
    # a restart that waits for its agent: the waiting stops (the restart itself goes on)
    if (my $w = delete $RESTART_WAIT{"$asker\0$id"}) {
        $w->{cancelled} = 1;
        return;
    }
    my $rec = $BY{"$asker\0$id"} or return;
    my $s = $rec->{helper};
    if ($rec->{state} eq 'queued') {
        my $q = $QUEUE{$s} // [];
        @$q = grep {$_ != $rec} @$q;
        delete $QUEUE{$s} unless @$q;
        _set_state($s, $rec->{tid}, 'cancelled');
        $rec->{done} = 1;
        delete $BY{"$asker\0$id"};
        log::audit("helper "._name_of($s)." task $rec->{tid} cancelled while it waited");
        return;
    }
    $rec->{cancelled} = 1;
    ui::_send_to($s, {abort => 1});
    check($s) unless $ui::worker{$s} and ($ui::worker{$s}{busy} or $ui::worker{$s}{pending});
    return;
}

# the helpers tool's list: the machines and the project's helpers; with a name, its last tasks; with a search, the lines of
# its history that contain the text. The helper must be in the asker's project.
sub _list {
    my ($asker, $id, $req) = @_;
    my ($rel, $account) = _account_of($asker);
    return _fail($asker, $id, "helpers are for the projects of an account") unless defined $account;
    my $name = length(($req->{name} // '')) ? clean_name($req->{name}) : undef;
    return _fail($asker, $id, "the helper name is not a name: 1 to 32 letters, digits, - or _")
        if length(($req->{name} // '')) and !defined $name;
    if (defined $name) {
        my $s = find($rel, $name) or return _fail($asker, $id, "there is no helper '$name' in this project");
        my $search = $req->{search};
        return _reply($asker, {helper_result => {id => $id, text => _search($s, $search)}})
            if defined $search and !ref $search and length $search;
        return _reply($asker, {helper_result => {id => $id, text => _history_of($s)}});
    }
    _with_typed($account, sub {
        my ($agents, $typed) = @_;
        my @lines = ("machines:", map {"  $_"} split /\n/, machines_text($agents // [], (split m{/}, $rel, 2)[1]));
        push @lines, "  (the agents could not be asked)" unless defined $agents;
        push @lines, "the fixed tools of the agents (remote_call):", map {"  $_"} @$typed if @{$typed // []};
        push @lines, "helpers of this project:";
        my $any = 0;
        for my $s (sort @{ai::get_sessions()}) {
            next unless (ai::session_project($s) // '') eq $rel;
            next if $DELETING{$s};
            my $rec = record($s) or next;
            $any = 1;
            my $tasks = $rec->{tasks} // [];
            my $last = @$tasks ? $tasks->[-1] : {};
            my $last_state = @$tasks ? _shown_state($s, $last) : '';
            my $state = $RUN{$s} ? 'running' : ($QUEUE{$s} ? 'queued '.scalar(@{$QUEUE{$s}}) : 'idle');
            my $task = _clip($last->{task} // '', 120);
            my $rep = _clip($last->{report} // '', 120);
            push @lines, "  $rec->{name}: on "._label($rec->{place}).", $state".(length $task ? "; last task ($last_state): $task" : '')
                .(length $rep ? "; last report: $rep" : '');
        }
        push @lines, "  (none yet: a task makes one)" unless $any;
        push @lines, "To have work done there, call helper now with a name and the task.";
        _reply($asker, {helper_result => {id => $id, text => join("\n", @lines)."\n"}});
    });
    return;
}

sub _clip { my ($t, $n) = @_; $t =~ s/\s+/ /g; $t =~ s/\s+\z//; return length($t) > $n ? substr($t, 0, $n - 3).'...' : $t }

sub _history_of {
    my ($s) = @_;
    my $rec = record($s) or return '';
    my @t = @{$rec->{tasks} // []};
    @t = @t[-3 .. -1] if @t > 3;
    my @out = ("helper ".($rec->{name} // $s)." on "._label($rec->{place}).", its last tasks:");
    for my $t (reverse @t) {
        push @out, "task $t->{tid} (" ._shown_state($s, $t).", "._label($rec->{place}).")", "  asked: ".($t->{task} // '');
        push @out, "  report: ".($t->{report} // '(none)');
    }
    my $text = join("\n", @out)."\n";
    $text = substr($text, 0, $CHAT_REPORT_MAX)."\n[clipped]\n" if length($text) > $CHAT_REPORT_MAX;
    return $text;
}

sub _search {
    my ($s, $needle) = @_;
    my $lc = lc $needle;
    my @hits;
    for my $m (_messages($s)) {
        my $role = $m->{role} // '';
        next unless $role =~ m/\A(?:user|assistant)\z/;
        for my $line (split /\n/, _text_of($m)) {
            next unless index(lc $line, $lc) >= 0;
            push @hits, "$role: "._clip($line, 300);
            return join("\n", @hits)."\n" if @hits >= 50;
        }
    }
    return @hits ? join("\n", @hits)."\n" : "no line of the history has '$needle'\n";
}

# what this server's tools can do that an agent's cannot (their services are set here): the words for the helper tool's text
sub services {
    my @have = ([pictures => 'generate_image'], [sounds => 'generate_audio'], [speech => 'speech'], ['3D models' => 'generate_3d'],
        ['web search' => 'search']);
    return [map {$_->[0]} grep {tools::available($_->[1])} @have];
}

# the first message to a worker (ui.pm, when it starts one): a helper's own worker is told its name and that it has no
# helpers; a session of an account's project may use them; anything else may not
sub hello {
    my ($s) = @_;
    my $rec = record($s);
    return ui::_send_to($s, {helpers => 0, is_helper => $rec->{name}}) if $rec;
    my ($rel, $account) = _account_of($s);
    return ui::_send_to($s, {helpers => 0}) unless defined $account;
    my $sent = ui::_send_to($s, {helpers => 1, place => ui::_agent_of_project($rel) // '', services => services()});
    # the connected machines, once, for the helper tool's text (a worker that never gets them works without them)
    my $proj = (split m{/}, $rel, 2)[1];
    _with_agents($account, sub {
        my ($agents) = @_;
        return unless $agents;
        ui::_send_to($s, {machines => machine_lines($agents, $proj)});
    });
    return $sent;
}

# --- the page: the helpers' row, the chat of a helper, the words the user wrote to a helper ----------------------------------

# the first line of a text, clean and cut to $n characters (with "..." when cut)
sub _first_line {
    my ($t, $n) = @_;
    (my $l = $t // '') =~ s/\A\s+//;
    $l = (split /\n/, $l, 2)[0] // '';
    $l =~ s/[\x00-\x1f\x7f]+/ /g;
    $l =~ s/\s+\z//;
    return length($l) > $n ? substr($l, 0, $n - 3).'...' : $l;
}

# the helpers of a project, all of them, in the row's order: running, waiting, talking first, then the most recently used. $seen is
# the account's last answer about its agents ({at, on, known}, ui.pm _agents_seen), or undef: a place that the answer does not
# show as online is offline, one it does not show at all is unknown_agent (revoked). No answer, or an old one: no offline key.
sub _rows {
    my ($rel, $seen) = @_;
    my %rank = (running => 0, waiting => 1, talking => 2, idle => 3);
    my $fresh = $seen && (time() - ($seen->{at} // 0)) <= List::Util::max(60, 3 * $ui::AGENT_CHECK) ? 1 : 0;
    my @rows;
    for my $s (@{ai::get_sessions()}) {
        next unless (ai::session_project($s) // '') eq $rel;
        next if $DELETING{$s};
        my $rec = record($s) or next;
        my $tasks = $rec->{tasks} // [];
        my $last = @$tasks ? $tasks->[-1] : undef;
        my $run = $RUN{$s};
        my $queued = $QUEUE{$s} // [];
        my $state = $run ? 'running' : @$queued ? 'waiting' : _talking($s) ? 'talking' : 'idle';
        my $last_at = $last ? ($last->{at} // 0) : 0;
        my $since = $run ? $run->{started} : $state eq 'talking' ? ($TALK_AT{$s} // 0)
            : $last ? ($last->{ended} // $last_at) : 0;
        $since = int($since // 0);
        my $place = $rec->{place} // '';
        my $row = {session => $s, name => $rec->{name} // $s, place => $place, state => $state,
            task => _first_line($run ? $run->{task} : ($last ? $last->{task} : ''), $TITLE_MAX),
            doing => ($state eq 'running' or $state eq 'talking') ? ($DOING{$s} // '') : '',
            since => $since, waiting => scalar @$queued, last => ($last ? _shown_state($s, $last) : ''),
            used => $since > $last_at ? $since : $last_at};
        if (length $place and $fresh) {
            $row->{offline} = 1 unless $seen->{on}{$place};
            $row->{unknown_agent} = 1 unless $seen->{known}{$place};
        }
        push @rows, $row;
    }
    return [sort {$rank{$a->{state}} <=> $rank{$b->{state}} or $b->{used} <=> $a->{used} or $a->{name} cmp $b->{name}} @rows];
}

# the row's helpers: at most $OVERVIEW_MAX (see _rows); since is the start of the running task, of the talk, or the end of the last
# task (epoch seconds)
sub overview {
    my ($rel, $seen) = @_;
    my @rows = @{_rows($rel, $seen)};
    splice(@rows, $OVERVIEW_MAX) if @rows > $OVERVIEW_MAX;
    delete $_->{used} for @rows;
    return \@rows;
}

# the offline helpers of a project without a running task, all of them (also those beyond the row), newest use first: {session,
# name, place, used} with used the epoch seconds of the last use (0 when never)
sub offline_of {
    my ($rel, $seen) = @_;
    my @off = sort {$b->{used} <=> $a->{used} or $a->{name} cmp $b->{name}}
        grep {$_->{offline} and $_->{state} ne 'running'} @{_rows($rel, $seen)};
    return [map {{session => $_->{session}, name => $_->{name}, place => $_->{place}, used => $_->{used}}} @off];
}

# the helper's delete on the page (ui.pm _delete_helper): its running task and its waiting ones end as failed, each with the error
# the chat gets; the queue is emptied first, so no next task starts (as worker_gone does). A task whose files are fetched for its
# chat is over for the chat too (its callback then writes nothing). Its entries go. Returns the number of tasks that ended.
sub deleted {
    my ($s) = @_;
    my $why = 'the helper was deleted by the user on the page';
    $DELETING{$s} = 1;
    my $run = delete $RUN{$s};
    my @waiting = @{delete $QUEUE{$s} // []};
    for my $key (grep {index($_, "$s\0") == 0} keys %BACK) {
        my $rec = delete $BACK{$key};
        $rec->{gone} = 1;
        _reply($rec->{asker}, {helper_result => {id => $rec->{id}, error => $why}});
    }
    if ($run) {
        $run->{gone} = 1;
        _finish($s, $run, 'failed', $why);
    }
    _finish($s, $_, 'failed', $why) for @waiting;
    delete $FAILED{$s};
    delete $DOING{$s};
    delete $PROG_AT{$s};
    delete $TALK_AT{$s};
    ui::publish_helpers();
    return @waiting + ($run ? 1 : 0);   # the tasks that ended
}

# a chat's session name is still one of the project's chats (exists, same project, not a helper)
sub _chat_ok {
    my ($c, $rel) = @_;
    return 0 unless ai::valid_session_name($c) and -d "$ai::SESSIONS_DIR/$c";
    return 0 unless (ai::session_project($c) // '') eq $rel;
    return record($c) ? 0 : 1;
}

# the chat a helper belongs to: the asker of its running task, else of its last task, else its parent; a chat that is gone (or a
# helper) gives the newest chat of the project. undef for a session that is no helper, or with no chat at all.
sub chat_of {
    my ($s) = @_;
    my $rec = record($s) or return undef;
    my $rel = ai::session_project($s) // '';
    my @tasks = @{$rec->{tasks} // []};
    my @cands = ($RUN{$s} ? $RUN{$s}{asker} : (), (@tasks ? ($tasks[-1]{asker}) : ()), $rec->{parent});
    for my $c (grep {defined} @cands) {
        return $c if _chat_ok($c, $rel);
    }
    my ($newest) = grep {$_->{project} eq $rel and !$_->{helper}} @{ai::session_choices()};
    return $newest ? $newest->{name} : undef;
}

# the user's words to a helper (ui.pm POST /message): kept in its file, the text cut to $SAID_TEXT with a flag, and a checksum of
# the whole message, which finds it in the helper's chat; the last $SAID_MAX only
sub user_wrote {
    my ($s, $text) = @_;
    my $rec = record($s) or return;
    return unless defined $text and !ref $text and length $text;
    my $clean = _clean($text);
    push @{$rec->{said} //= []}, {at => time(), text => substr($clean, 0, $SAID_TEXT),
        cut => (length($clean) > $SAID_TEXT ? 1 : 0), sum => _sum($text)};
    splice(@{$rec->{said}}, 0, @{$rec->{said}} - $SAID_MAX) if @{$rec->{said}} > $SAID_MAX;
    _save($s, $rec);
    ui::publish_helpers();
    return;
}

sub _sum { my ($t) = @_; return Digest::MD5::md5_hex(Encode::encode('UTF-8', $t // '')) }

# text from a user or a helper, made safe to show: control characters go, a line break is " / " (one line each)
sub _clean {
    my ($t) = @_;
    $t =~ s/\r\n?/\n/g;
    $t =~ s/\s*\n\s*/ \/ /g;
    $t =~ s/[\x00-\x1f\x7f]+/ /g;
    return $t;
}

# a text inside a talk block that looks like the block's own markers is defused: the bracket goes
sub _defuse {
    my ($t) = @_;
    $t =~ s/\[(?=end of the talk|helper task|talked with)/(/gi;
    return $t;
}

# one talk line: the text cleaned, defused, cut to $limit characters (with "..." when it was cut before too)
sub _talk_one {
    my ($t, $cut, $limit) = @_;
    my $x = _defuse(_clean($t // ''));
    my $more = ($cut || length($x) > $limit) ? 1 : 0;
    $x = substr($x, 0, $limit);
    $x .= '...' if $more;
    return $x;
}

# the user's words of a helper with the helper's answer to each (the last answer before the next words the user typed; undef
# when there is none), in order. A word whose message is not in the chat has no answer. Looked for from the end of the chat: the
# same words ("yes") may stand there from an earlier talk.
sub _exchanges {
    my ($s, $saids) = @_;
    my @m = _messages($s);
    my ($to, @out) = ($#m);
    for my $said (reverse @$saids) {
        my $at;
        for my $i (reverse 0 .. $to) {
            next unless _typed($m[$i]);
            my $c = _text_of($m[$i]);
            if (($said->{sum} // '') eq _sum($c) or (length($said->{text} // '') and index($c, $said->{text}) >= 0)) {
                $at = $i;
                last;
            }
        }
        my $e = {text => $said->{text} // '', cut => $said->{cut} ? 1 : 0, answer => undef};
        if (defined $at) {
            $to = $at - 1;
            $e->{answer} = _answer_after(\@m, $at);
        }
        unshift @out, $e;
    }
    return @out;
}

# the last answer of the helper after message $at, before the next words the user typed
sub _answer_after {
    my ($m, $at) = @_;
    my $end = $#$m;
    for my $i ($at + 1 .. $#$m) {
        next unless _typed($m->[$i]);
        $end = $i - 1;
        last;
    }
    for my $i (reverse $at + 1 .. $end) {
        next unless ($m->[$i]{role} // '') eq 'assistant';
        my $t = _text_of($m->[$i]);
        return $t if $t =~ m/\S/;
    }
    return undef;
}

# the words of a helper's talk as the chat's report gets them: the last three, with their answers; the words are then kept no more
sub _said_block {
    my ($s) = @_;
    my $rec = record($s) or return '';
    my $saids = $rec->{said} // [];
    return '' unless @$saids;
    my @ex = _exchanges($s, $saids);
    splice(@ex, 0, @ex - 3) if @ex > 3;
    _clear_said($s);
    my @lines = ("The user also wrote to this helper:");
    for my $e (@ex) {
        push @lines, "user: "._talk_one($e->{text}, $e->{cut}, 600),
            "helper: ".(defined $e->{answer} ? _talk_one($e->{answer}, 0, 600) : '(no answer)');
    }
    return "\n".join("\n", @lines);
}

sub _clear_said {
    my ($s) = @_;
    my $rec = record($s) or return;
    return unless @{$rec->{said} // []};
    $rec->{said} = [];
    _save($s, $rec);
    return;
}

# the talk a chat gets with its next message: one block per helper of its project whose words wait and whose turn does not run now,
# $NOTE_MAX bytes for all. Returns (the text, the helpers whose words it has): note_taken clears those once the message is taken.
sub note_for_chat {
    my ($chat) = @_;
    return ('') unless defined $chat;
    my $rel = ai::session_project($chat) // '';
    my @parts;
    for my $s (sort @{ai::get_sessions()}) {
        next unless (ai::session_project($s) // '') eq $rel;
        my $rec = record($s) or next;
        next unless @{$rec->{said} // []};
        next unless (chat_of($s) // '') eq $chat;
        next if _talking($s) or ($ui::worker{$s} and $ui::worker{$s}{pending});   # not answered yet: at a later message
        my @ex = _exchanges($s, $rec->{said});
        push @parts, {s => $s, head => "[talked with helper ".($rec->{name} // $s)." (".(_label($rec->{place} // '')).") meanwhile]",
            ex => \@ex} if @ex;
    }
    return ('') unless @parts;
    my $limit = $SAID_TEXT;
    my $text;
    while (1) {
        return ('') unless grep {@{$_->{ex}}} @parts;
        $text = _talk_text(\@parts, $limit);
        last if length(Encode::encode('UTF-8', $text)) <= $NOTE_MAX;
        if ($limit > 60) { $limit = 60; next }
        # still too long at the shortest cut: the oldest words go first
        my ($big) = sort {@{$b->{ex}} <=> @{$a->{ex}}} grep {@{$_->{ex}}} @parts;
        shift @{$big->{ex}};
    }
    return ($text, map {$_->{s}} grep {@{$_->{ex}}} @parts);
}

sub _talk_text {
    my ($parts, $limit) = @_;
    my $out = '';
    for my $p (grep {@{$_->{ex}}} @$parts) {
        $out .= "\n\n$p->{head}";
        for my $e (@{$p->{ex}}) {
            $out .= "\nuser: "._talk_one($e->{text}, $e->{cut}, $limit);
            $out .= "\nhelper: ".(defined $e->{answer} ? _talk_one($e->{answer}, 0, $limit) : '(no answer)');
        }
        $out .= "\n[end of the talk]";
    }
    return $out;
}

# the chat's next message has been taken by its worker: the words that went with it are kept no more
sub note_taken {
    _clear_said($_) for @_;
    return;
}

# the talk blocks of a message of a chat (note_for_chat), taken out of its text: the text, and "helper NAME (PLACE)" for each
sub strip_notes { return ai::strip_talk(@_) }

# the page stops a helper: its running task is stopped and its waiting tasks end, each with the error the chat gets ("stopped by the
# user on the page"); a turn without a task is aborted. Returns 0 when nothing runs.
sub stop_from_page {
    my ($s) = @_;
    my $run = $RUN{$s};
    my $queued = $QUEUE{$s} // [];
    my $talking = _talking($s);
    return 0 unless $run or @$queued or $talking;
    my $w = $ui::worker{$s};
    if (@$queued) {
        my @waiting = @$queued;
        delete $QUEUE{$s};
        for my $r (@waiting) {
            $r->{page_stop} = 1;
            _finish($s, $r, 'failed', $PAGE_STOP);
        }
    }
    if ($run) {
        $run->{cancelled} = 1;
        $run->{page_stop} = 1;
        ui::_send_to($s, {abort => 1});
        check($s) unless $w and ($w->{busy} or $w->{pending});
    } elsif ($talking) {
        ui::_send_to($s, {abort => 1});
    }
    log::audit("helper "._name_of($s)." stopped on the page".($run ? " (task $run->{tid})" : ''));
    ui::publish_helpers();
    return 1;
}

# a session got another name: the helpers' files name their chat by it (a helper's parent, the askers of its tasks), and the live
# tasks that ask it (a helper with a task cannot be renamed: see busy_task)
sub renamed {
    my ($old, $new) = @_;
    for my $s (@{ai::get_sessions()}) {
        my $rec = record($s) or next;
        my $changed = 0;
        if (defined $rec->{parent} and $rec->{parent} eq $old) { $rec->{parent} = $new; $changed = 1 }
        for my $t (@{$rec->{tasks} // []}) {
            next unless ($t->{asker} // '') eq $old;
            $t->{asker} = $new;
            $changed = 1;
        }
        _save($s, $rec) if $changed;
    }
    my @live = ((values %RUN), map {@$_} values %QUEUE);
    $_->{asker} = $new for grep {($_->{asker} // '') eq $old} @live;
    for my $k (grep {index($_, "$old\0") == 0} keys %BY) {
        my $id = substr($k, length($old) + 1);
        $BY{"$new\0$id"} = delete $BY{$k};
    }
    return;
}

1;
