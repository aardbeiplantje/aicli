#!/usr/bin/perl
# The helpers end to end (PLAN.md "Plan: helpers", stage 1), with separate processes: a broker (broker.pl), the web interface
# (ai.pl --ui, the master), two agents of the account (strix and pi: ai.pl --agent) and the fake provider (t/lib/FakeLLM.pm).
#
# Checked, through the web interface and the chats' files (the page's stream is not counted: it shows the history again):
#   - a non-ASCII text in a task and in the report arrives unchanged in the main chat's file (decoded with a JSON object)
#   - the main chat gives a task to a helper on strix; the chat answers another message while the helper works; the report
#     comes back as the job's result and wakes the idle chat, which quotes it
#   - the same helper again: its history is the same (the messages grow), its checkout keeps the file
#   - two helpers at once, on strix and on pi
#   - no machine named with two agents connected: the error lists the machines
#   - a chat bound to strix uses a helper on this server and one on pi
#   - strix killed during a task: a clear failure in the main chat; strix started again; the helper goes on with its history
#   - a new session of the project finds the helper (helpers)
#   - another account's chat cannot use an agent of this one
#   - the page's active session does not jump to a helper
#   - the account's time zone and the session's thinking level reach the agent; POST /thinking is kept in the server's copy
#   - files (stage 3): a file of this project goes to a helper on strix and on pi (their disks, the same bytes); a file a helper
#     makes comes back into the chat's uploads/; a chat on strix gets the file a helper on this server made
#   - the page's helper (stage 4): the page opens a helper, its events come, words typed to it are its talk, the page goes back, the
#     chat's next message carries the talk once, a stop of a running task (the chat gets it as the job's error), 409 and 400,
#     another account's stop refused
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
use File::Temp ();
use File::Path ();
use Cwd ();
use POSIX ();
use IO::Socket::INET ();
use JSON::XS ();
use FakeLLM ();

plan skip_all => "no perl for the child processes" unless -x $^X;

$| = 1;
my $J = JSON::XS->new->canonical(1)->utf8;
my $CJ = JSON::XS->new->utf8;     # the chat files: one JSON object per line, read as the chat reads them
my $root_dir = Cwd::abs_path("$FindBin::Bin/..");
my $broker_pl = "$root_dir/broker.pl";
my $ai_pl = "$root_dir/ai.pl";
my $tmp = File::Temp::tempdir(CLEANUP => !$ENV{KEEP_TMP});
my $projects = "$tmp/projects";        # this server's workspace
my $work = { strix => "$tmp/work-strix", pi => "$tmp/work-pi" };   # the agents' work directories
my $agent_ai = { strix => "$tmp/agent-strix", pi => "$tmp/agent-pi" };
my $aidir_ui = "$tmp/ui-ai";
mkdir($projects) or die "projects: $!";
mkdir($_) or die "work $_: $!" for values %$work;

my $GATE = 'gate-secret-223';
my $ACME = 'a' x 32;
my $GLOBEX = 'b' x 32;
my $PID = {};
$FakeLLM::N_CTX = 32768;   # the web interface's system prompt (the project's AGENTS.md) is long
my $LLM = FakeLLM::start();
my ($bport, $uport) = map {free_port()} 1 .. 2;
my $socket = "$tmp/broker.sock";
my $agent_url = "http://127.0.0.1:$bport";
my $REL = "$ACME/proj";
my $STRIX_CHAT = "caf\x{e9} \x{d7} \x{221a}";   # the non-ASCII text: in a task, and back in the report

open(my $cfh, '>', "$tmp/broker.json") or die "broker.json: $!";
print {$cfh} $J->encode({}) or die "broker.json: $!";
close($cfh) or die "broker.json: $!";

sub base_env { return (PATH => $ENV{PATH}, HOME => $tmp, PERL5LIB => ($ENV{PERL5LIB} // ""), TMPDIR => ($ENV{TMPDIR} // "/tmp")) }

sub free_port {
    my $s = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1, ReuseAddr => 1) or die "port: $!";
    my $p = $s->sockport;
    close($s);
    return $p;
}

sub up_at {
    my ($port) = @_;
    return IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Timeout => 1) ? 1 : 0;
}

sub wait_until {
    my ($test, $secs) = @_;
    my $t0 = time;
    while (time - $t0 < $secs) {
        return 1 if $test->();
        select(undef, undef, undef, 0.2);
    }
    return $test->() ? 1 : 0;
}

sub spawn {
    my ($name, $env, $log, @args) = @_;
    my $pid = fork();
    die "fork $name: $!\n" unless defined $pid;
    if (!$pid) {
        %ENV = (%$env);
        open(STDOUT, '>>', $log) or POSIX::_exit(126);
        open(STDERR, '>>', $log) or POSIX::_exit(126);
        exec($^X, @args) or POSIX::_exit(127);
    }
    $PID->{$name} = $pid;
    return $pid;
}

# a child ended by its PID (TERM), and reaped: never by name
sub stop_child {
    my ($name) = @_;
    my $pid = delete $PID->{$name} or return 0;
    kill('TERM', $pid);
    my $t0 = time;
    while (time - $t0 < 15) {
        return 1 if waitpid($pid, POSIX::WNOHANG()) == $pid;
        select(undef, undef, undef, 0.1);
    }
    kill('KILL', $pid);
    waitpid($pid, 0);
    return 1;
}

END {
    for my $name (sort keys %$PID) { my $pid = $PID->{$name}; kill('TERM', $pid); waitpid($pid, 0) }
    FakeLLM::stop();
}

sub http {
    my ($method, $path, $account, $body) = @_;
    my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $uport, Timeout => 60)
        or return (0, "connect: $!");
    my $req = "$method $path HTTP/1.1\r\nHost: x\r\nConnection: close\r\nX-Aicli-Gate: $GATE\r\n";
    $req .= "X-Aicli-Account: $account\r\n" if defined $account;
    $req .= "Content-Type: application/json\r\nContent-Length: ".length($body)."\r\n" if defined $body;
    print {$s} "$req\r\n".($body // '');
    my $resp = do { local $/; <$s> } // '';
    close($s);
    my ($status) = $resp =~ m{\AHTTP/1\.[01] (\d{3})};
    my ($content) = $resp =~ m{\r\n\r\n(.*)\z}s;
    my $data = eval {$J->decode($content // '')};
    return ($status // 0, defined $data ? $data : ($content // ''));
}

# the chat files: the messages of a file, decoded (a line that does not decode is a failure of the test)
sub chat_of {
    my ($file) = @_;
    open(my $fh, '<:raw', $file) or return ();
    my @m;
    while (defined(my $line = <$fh>)) {
        next unless $line =~ m/\S/;
        my $r = eval {$CJ->decode($line)};
        push @m, $r if ref $r eq 'HASH';
    }
    close($fh);
    return @m;
}

sub text_of {
    my ($m) = @_;
    my $c = $m->{content};
    return '' unless defined $c;
    return $c unless ref $c;
    return join('', map {ref $_ eq 'HASH' ? ($_->{text} // '') : ''} @$c) if ref $c eq 'ARRAY';
    return '';
}

# the text of a chat file, all its messages joined, and whether a message of it matches
sub chat_text { my ($file) = @_; return join("\n", map {text_of($_)} chat_of($file)) }
sub chat_has { my ($file, $re) = @_; return scalar(grep {text_of($_) =~ $re} chat_of($file)) ? 1 : 0 }
sub wait_chat { my ($file, $re, $secs) = @_; return wait_until(sub { chat_has($file, $re) }, $secs) }
sub nmsgs { my ($file) = @_; return scalar(chat_of($file)) }

sub slurp { my ($f) = @_; open(my $fh, '<', $f) or return ''; local $/; my $t = <$fh>; close($fh); return $t // '' }

sub agent_online {
    my ($name) = @_;
    my ($s, $list) = http('GET', '/agent/list', $ACME);
    return $s == 200 && grep({$_->{name} eq $name && $_->{online}} @{$list->{agents} // []}) ? 1 : 0;
}

sub active_session {
    my ($acct) = @_;
    my ($s, $st) = http('GET', '/state', $acct);
    return $s == 200 ? ($st->{session} // '') : '';
}

sub helper_dir {
    my ($name) = @_;
    my ($d) = glob("$aidir_ui/sessions/helper-$name-*");
    return $d;
}

sub helper_chat { my ($name) = @_; my $d = helper_dir($name); return defined $d ? "$d/chat" : undef }

sub helper_file {
    my ($name) = @_;
    my $d = helper_dir($name) or return undef;
    my $h = eval {$J->decode(slurp("$d/helper"))};
    return ref $h eq 'HASH' ? $h : undef;
}

# --- the broker, the web interface and the fake provider ------------------------------------------------------------
spawn('broker', +{base_env(), AI_BROKER_CONFIG => "$tmp/broker.json", AI_BROKER_SOCKET => $socket,
    AI_BROKER_AGENT_LISTEN => "127.0.0.1:$bport", AI_BROKER_STATE => "$tmp/broker-state.json"},
    "$tmp/broker.log", $broker_pl, 'serve');
ok(wait_until(sub { up_at($bport) }, 20), "the broker listens");

spawn('ui', +{base_env(), AI_DIR => $aidir_ui, AI_CONFIG => "$tmp/noconfig", AI_LOCAL_SERVER => $LLM,
    AI_MODEL => 'fake-1', AI_WORKSPACE => $projects, AI_GATE_SECRET => $GATE, AI_BROKER_SOCKET => $socket,
    AI_BROKER_AGENT_URL => $agent_url},
    "$tmp/ui.log", "-I$root_dir", $ai_pl, "--ui=$uport", "--ui-bind=127.0.0.1");
ok(wait_until(sub { up_at($uport) }, 30), "ai.pl --ui is up") or BAIL_OUT("no web interface");

# --- the two agents, each enrolled with its own token from /agent/token ----------------------------------------------
my %tags = (strix => 'rocm', pi => 'arm');
# one enrollment token at a time: a new one replaces the old, so each agent enrolls before the next token is made
for my $name (qw(strix pi)) {
    my ($st, $tok) = http('POST', '/agent/token', $ACME, '{}');
    is($st, 200, "an enrollment token for $name") or diag($J->encode($tok));
    my $env = +{base_env(), AI_DIR => $agent_ai->{$name}};
    spawn($name, $env, "$tmp/$name.log", "-I$root_dir", $ai_pl, '--enroll', $tok->{token} // '', '--broker', $agent_url,
        '--name', $name, '--tags', $tags{$name}, '--agent', '--work', $work->{$name});
    ok(wait_until(sub { agent_online($name) }, 90), "$name is enrolled and connected")
        or diag(slurp("$tmp/$name.log"));
}

# --- this server's project, and the page's session ---------------------------------------------------------------------
my ($st, $made) = http('POST', '/project/new', $ACME, $J->encode({name => 'proj'}));
is($st, 200, "the project is made") or diag($J->encode($made));
my $session = active_session($ACME);
ok(length $session, "the page has its session ($session)");
my $chat = "$aidir_ui/sessions/$session/chat";

# the account's time zone: the agents' copies of the settings (a helper on strix tells its clock in it)
($st) = http('POST', '/settings', $ACME, $J->encode({timezone => 'Europe/Lisbon'}));
is($st, 200, "the account's time zone is set");

# the main chat's message, its file's text, and the helper's machinery
sub ask {
    my ($text, $acct) = @_;
    my ($st) = http('POST', '/message', $acct // $ACME, $J->encode({text => $text}));
    return $st;
}

# "use helper NAME MACHINE: TEXT" (MACHINE "none": not named), asked of the main chat
sub use_helper { my ($name, $machine, $text) = @_; return ask("use helper $name $machine: $text") }

# "use helper NAME MACHINE files=PATHS: TEXT": the files of this project the helper gets first (MACHINE a single word)
sub use_files { my ($name, $machine, $files, $text) = @_; return ask("use helper $name $machine files=$files: $text") }

# the bytes of a file on a disk, or undef when there is none
sub bytes_at { my ($f) = @_; return undef unless -f $f; return slurp($f) }

# binding of a project to an agent ('' for this server): the page's way (POST /project/agent)
sub ask_bind {
    my ($rel, $agent) = @_;
    # 409: the project's chat is still in a turn (its answer to a helper's report); wait for it to end
    my ($s, $r);
    wait_until(sub { ($s, $r) = http('POST', '/project/agent', $ACME, $J->encode({project => $rel, agent => $agent})); $s != 409 }, 90);
    diag($J->encode($r)) if $s != 200 and ref $r;
    return $s;
}

sub count_text { my ($file, $re) = @_; return scalar(grep {text_of($_) =~ $re} chat_of($file)) }

# the helper's directory name on the agent (the agent keeps the session with the same name)
sub agent_chat {
    my ($agent, $name) = @_;
    my $d = helper_dir($name) or return undef;
    my ($base) = $d =~ m{([^/]+)\z};
    return "$agent_ai->{$agent}/sessions/$base/chat";
}

# the page's event stream: read in the background of a step, what came (the page's history is redrawn in it: a step checks
# the stream for what it made, from the point it opened it)
my ($ev, $stream) = (undef, '');
sub open_events {
    my ($account) = @_;
    $ev = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $uport, Timeout => 10) or die "events: $!";
    print {$ev} "GET /events HTTP/1.1\r\nHost: x\r\nX-Aicli-Gate: $GATE\r\nX-Aicli-Account: $account\r\n\r\n";
    $ev->blocking(0);
    $stream = '';
    return;
}

sub pump_until {
    my ($re, $secs) = @_;
    my $t0 = time;
    while (time - $t0 < $secs) {
        return 1 if $stream =~ $re;
        next unless IO::Select->new($ev)->can_read(0.5);
        my $n = sysread($ev, my $buf, 65536);
        if (!defined $n) { next if $! == POSIX::EAGAIN() or $! == POSIX::EWOULDBLOCK(); last }
        last if $n == 0;
        $stream .= $buf;
    }
    return $stream =~ $re ? 1 : 0;
}

# --- 1. a task with non-ASCII text: a helper on strix sleeps, the chat goes on, the report wakes the idle chat ---------
is(use_helper('builds', 'strix', "sleep 4 $STRIX_CHAT"), 202, "the main chat is asked for a helper on strix");
ok(wait_chat($chat, qr/The helper works on it\./, 60), "the chat starts the helper's job");
is(ask('write main1.txt'), 202, "the chat is asked something else meanwhile");
ok(wait_chat($chat, qr/The tool said: e2e-written-42/, 90), "the chat answers it while the helper works");
ok(!chat_has($chat, qr/\[job J\d+ \(helper\): done\]/), "the helper has not reported yet")
    or diag("the helper was faster than its sleep");
ok(wait_chat($chat, qr/\[job J\d+ \(helper\): done\]/, 120), "the report is the job's result in the chat, and wakes it")
    or diag(slurp($chat) =~ s/\n/ | /gr);
{
    wait_chat($chat, qr/The helper answered \(done\):/, 60);
    my ($ans) = grep {text_of($_) =~ m/The helper answered \(done\):/} chat_of($chat);
    ok($ans, "the idle chat went on and quotes the report");
    ok(text_of($ans // {}) =~ m/REPORT: sleep 4 \Q$STRIX_CHAT\E; output: slept-4; messages: \d+/, "the non-ASCII text comes back unchanged in the report")
        or diag(text_of($ans // {}));
    ok(chat_has($chat, qr/\Q$STRIX_CHAT\E/), "and the task's text is the same characters in the chat");
}
ok(wait_until(sub { chat_has(helper_chat('builds'), qr/\Q$STRIX_CHAT\E/) }, 30), "the helper's own history has the task, decoded the same")
    or diag(join("\n", map {substr(text_of($_), 0, 300)} grep {text_of($_) =~ m/helper task/} chat_of(helper_chat('builds'))));
is(active_session($ACME), $session, "the page's session is still the chat (no jump to the helper)");
ok(helper_file('builds') && helper_file('builds')->{place} eq 'strix', "the helper's file names strix as its place");

# --- 2. the same helper again: its history is the same session, the messages grow, its checkout keeps the file ------
my $n1 = nmsgs(helper_chat('builds'));
my $reports = count_text($chat, qr/\(helper\): done\]\nhelper builds on strix:/);
is(use_helper('builds', 'none', "write out.txt"), 202, "the same helper again, its machine not named");
ok(wait_until(sub { count_text($chat, qr/\(helper\): done\]\nhelper builds on strix:/) > $reports }, 120), "its second report comes back")
    or diag(slurp($chat) =~ s/\n/ | /gr);
ok(-f "$work->{strix}/$REL/out.txt", "the file is in strix's checkout (the helper keeps its place)");
my $n2 = nmsgs(helper_chat('builds'));
ok($n2 > $n1, "its history grew: $n1 messages, then $n2");
ok(chat_has(helper_chat('builds'), qr/sleep 4/), "and the first task is in it");
my ($r2) = map {text_of($_)} grep {text_of($_) =~ m/REPORT: write out\.txt/} chat_of(helper_chat('builds'));
like($r2 // '', qr/messages: \d+/, "its second report says how many messages it had");

# --- 3. two helpers at once, on both agents ---------------------------------------------------------------------------
is(use_helper('pb', 'pi', "sleep 5 on pi"), 202, "a helper on pi");
is(use_helper('sb', 'strix', "sleep 5 on strix"), 202, "and another on strix at the same time");
ok(wait_chat($chat, qr/helper pb on pi:/, 120), "the pi helper reports");
ok(wait_chat($chat, qr/helper sb on strix:/, 120), "the strix helper reports");
ok(helper_file('pb') && helper_file('pb')->{place} eq 'pi', "the pi helper is on pi");
ok(helper_file('sb') && helper_file('sb')->{place} eq 'strix', "the strix helper is on strix");

# --- 4. no machine named, two agents connected: the error lists the machines ------------------------------------------
is(use_helper('newone', 'none', "write x.txt"), 202, "a helper with no machine named");
# the machines with what each has (the agent's about, stage 2): the cores of each agent show in the list
ok(wait_chat($chat, qr/several machines are connected: name one with machine \(machines: this server; pi: connected, [^;)]*cores[^;)]*; strix: connected, [^;)]*cores/, 60),
    "the error lists the machines with their cores") or diag(slurp($chat) =~ s/\n/ | /gr);
ok(!helper_dir('newone'), "and no helper was made for it");

# --- 5. the thinking level and the time zone reach the agent; a chat bound to strix uses helpers here and on pi -----
is(ask_bind($REL, 'strix'), 200, "the chat runs on strix now");
my $level_file = "$agent_ai->{strix}/sessions/$session/thinking";
{
    my ($ts, $tr) = http('POST', '/thinking', $ACME, $J->encode({level => 'high'}));
    is($ts, 202, "the thinking level is set to high") or diag($J->encode($tr));
    ok(wait_until(sub { (slurp($level_file) // '') =~ /high/ }, 30), "the agent's session has it");
    like(slurp("$aidir_ui/sessions/$session/thinking"), qr/high/, "and the server keeps it (POST /thinking)");
    unlink($level_file);
    is(ask_bind($REL, ''), 200, "the chat goes back to this server, then to strix again");
    is(ask_bind($REL, 'strix'), 200, "the chat is bound to strix again");
    # the worker of the session starts with its next message: that open sends the server's level
    is(ask('write rb.txt'), 202, "a message opens the session on strix again");
    ok(wait_until(sub { (slurp($level_file) // '') =~ /high/ }, 90), "the open sends the server's level to the agent");
}
is(use_helper('hs', 'this server', "write here.txt"), 202, "a helper on this server, asked from a chat on strix");
ok(wait_chat($chat, qr/helper hs on this server:/, 120), "its report comes back into the chat on strix")
    or diag(slurp($chat) =~ s/\n/ | /gr);
ok(-f "$projects/$REL/here.txt", "its file is in this server's project");
# a file the helper on this server makes is offered in the chat it works for, on the page's stream, and GET /file finds it there
open_events($ACME);
is(use_helper('hs', 'this server', "file shot.txt"), 202, "the helper makes a picture file");
ok(pump_until(qr/event: file\ndata: [^\n]*shot\.txt[^\n]*"session":"\Q$session\E"/, 120),
    "the page is offered the file in the chat it works for (its session)") or diag(substr($stream, -400));
ok($stream !~ /event: file\ndata: [^\n]*"session":"helper-/, "and not in the helper's own session");
{
    my ($fs, $fc) = http('GET', "/file?session=$session&path=shot.txt", $ACME);
    is($fs, 200, "GET /file finds it with the chat's session") or diag($fc);
    is($fc, "x\n", "and it is the file the helper made");
}
ok(wait_chat($chat, qr/helper hs on this server:/, 120), "the helper's answer is in the chat too");
ok(!-e "$work->{strix}/$REL/here.txt", "and not on strix");
is(use_helper('hp', 'pi', "write from-pi.txt"), 202, "a helper on pi, asked from a chat on strix");
ok(wait_chat($chat, qr/helper hp on pi:/, 120), "the pi helper reports to the chat on strix");
ok(-f "$work->{pi}/$REL/from-pi.txt", "its file is on pi");
is(ask_bind($REL, ''), 200, "the chat goes back to this server");

# --- 6. strix killed during a task: a clear failure; strix started again; the helper goes on with its history -------
my $before = nmsgs(helper_chat('builds'));
is(use_helper('builds', 'strix', "hang"), 202, "a task that runs for 30 seconds on strix");
ok(wait_until(sub { slurp(agent_chat('strix', 'builds')) =~ /sleep 30/ }, 60), "the helper's bash runs on strix");
ok(stop_child('strix'), "strix is killed by its PID during the task");
ok(wait_chat($chat, qr/\[job J\d+ \(helper\): failed\].*(?:not connected|went away|started again)/s, 90),
    "a clear failure reaches the chat") or diag(slurp($chat) =~ s/\n/ | /gr);
spawn('strix', +{base_env(), AI_DIR => $agent_ai->{strix}}, "$tmp/strix.log",
    "-I$root_dir", $ai_pl, '--agent', '--work', $work->{strix});
ok(wait_until(sub { agent_online('strix') }, 90), "strix is connected again");
is(use_helper('builds', 'strix', "write after.txt"), 202, "the same helper goes on after the restart");
ok(wait_chat($chat, qr/REPORT: write after\.txt/, 120), "its report is made") or diag(slurp($chat) =~ s/\n/ | /gr);
ok(-f "$work->{strix}/$REL/after.txt", "the file is on strix");
ok(nmsgs(helper_chat('builds')) > $before, "its history has the earlier tasks: ".nmsgs(helper_chat('builds'))." messages");
ok(chat_has(helper_chat('builds'), qr/hang/), "the task that was killed is still in its history");

# --- 7. a new session of the project finds the helper --------------------------------------------------------------------
my ($nst, $new) = http('POST', '/session', $ACME, $J->encode({new => 1}));
is($nst, 200, "a new session of the project") or diag($J->encode($new));
my $new_name = $new->{name} // $new->{session} // '';
ok(length $new_name, "the new session has a name ($new_name)");
my $new_chat = "$aidir_ui/sessions/$new_name/chat";
is(ask("helpers builds"), 202, "the new session asks for the helper");
ok(wait_chat($new_chat, qr/helper builds on strix/, 60), "the new session finds the helper and its last tasks")
    or diag(slurp($new_chat) =~ s/\n/ | /gr);

# the page goes back to the main chat (the new session of step 7 is the active one now)
my ($bs) = http('POST', '/session', $ACME, $J->encode({name => $session}));
is($bs, 200, "the page is back in the main chat");
# --- 9. the account's time zone reached the agent: a helper on strix tells its clock in it -----------------------------
is(use_helper('clk', 'strix', "clock"), 202, "a helper on strix tells the clock");
ok(wait_chat($chat, qr/helper clk on strix:/, 120), "its report comes back") or diag(slurp($chat) =~ s/\n/ | /gr);
ok(chat_has(helper_chat('clk') // '/nonexistent', qr/now in Europe\/Lisbon/), "its clock is in the account's time zone");

# --- 10. files (stage 3): a file of this server's project goes to a helper on strix, and a file the helper makes comes back
# into the chat's uploads/ (its bytes on this server's disk); the same on pi; a chat bound to strix gets the file that a
# helper on this server made, in its checkout on strix
{
    is(ask_bind($REL, ''), 200, "the chat runs on this server for the files");
    mkdir("$projects/$REL/docs") unless -d "$projects/$REL/docs";
    open(my $ffh, '>', "$projects/$REL/docs/ferry-in.txt") or die "cannot write the input: $!\n";
    print {$ffh} "content-ferry-7\n";
    close($ffh) or die "cannot close the input: $!\n";

    is(use_files('ferry', 'strix', 'docs/ferry-in.txt', "read uploads/ferry-in.txt"), 202, "a task on strix with a file of this project");
    ok(wait_chat($chat, qr/helper ferry on strix:\n.*REPORT: read uploads\/ferry-in\.txt; output: content-ferry-7/s, 150),
        "the helper reads the file on strix, from its uploads/")
        or diag("ferry state: ".(JSON::XS->new->canonical->encode(helper_file('ferry') // {}) =~ s/\\n/ /gr));
    is(bytes_at("$work->{strix}/$REL/uploads/ferry-in.txt"), "content-ferry-7\n", "the file is on strix's disk, the same bytes");

    is(use_helper('ferry', 'none', "make ferry-out.txt"), 202, "the same helper makes a file on strix");
    ok(wait_chat($chat, qr/Files here: uploads\/ferry-out\.txt/, 150), "its report names the file, which comes back to the chat")
        or diag(slurp($chat) =~ s/\n/ | /gr);
    is(bytes_at("$projects/$REL/uploads/ferry-out.txt"), "made\n", "the file is in this server's project, the same bytes");

    is(use_files('ferryp', 'pi', 'docs/ferry-in.txt', "read uploads/ferry-in.txt"), 202, "a task on pi with a file of this project");
    ok(wait_chat($chat, qr/helper ferryp on pi:\n.*output: content-ferry-7/s, 150), "pi reads the file too")
        or diag(slurp($chat) =~ s/\n/ | /gr);
    is(bytes_at("$work->{pi}/$REL/uploads/ferry-in.txt"), "content-ferry-7\n", "the file is on pi's disk, the same bytes");

    is(ask_bind($REL, 'strix'), 200, "the chat runs on strix for the file back");
    is(use_helper('here', 'this server', "make here-out.txt"), 202, "a helper on this server makes a file for a chat on strix");
    ok(wait_chat($chat, qr/Files here: uploads\/here-out\.txt/, 150), "the file comes back to the chat on strix")
        or diag(slurp($chat) =~ s/\n/ | /gr);
    is(bytes_at("$work->{strix}/$REL/uploads/here-out.txt"), "made\n", "the file is in strix's checkout, the same bytes");
}

# --- 8. another account: no agent of this one ----------------------------------------------------------------------------
{
    my ($gst) = http('POST', '/project/new', $GLOBEX, $J->encode({name => 'mine'}));
    is($gst, 200, "another account makes its project");
    my $gchat = "$aidir_ui/sessions/".active_session($GLOBEX)."/chat";
    is(ask("use helper gb strix: write g.txt", $GLOBEX), 202, "another account asks for a helper on strix");
    ok(wait_chat($gchat, qr/there is no machine 'strix'/, 60), "its chat is told there is no such machine")
        or diag(slurp($gchat));
    ok(!helper_dir('gb'), "no helper of that name is made for it");
}

# --- 11. the page's helper (stage 4): the page opens a helper on strix, its events come, the words to it are its talk, the page
# goes back, the chat's next message carries the talk once, and the page stops a task (the chat gets the stop as the job's error)
{
    # section 8 left another account's chat on the page: the page is this account's main chat again
    my ($back) = http('POST', '/session', $ACME, $J->encode({name => $session}));
    is($back, 200, "the page is the account's main chat again");
    is(use_helper('talky', 'strix', "sleep 3 talk"), 202, "a helper on strix for the page's talk");
    ok(wait_chat($chat, qr/helper talky on strix:/, 120), "its first task is reported");
    my ($hdir) = glob("$aidir_ui/sessions/helper-talky-*");
    my $hsess = defined $hdir ? ($hdir =~ s{\A.*/}{}r) : '';
    ok(length $hsess, "the helper has its session ($hsess)");
    open_events($ACME);
    my ($ps) = http('POST', '/session', $ACME, $J->encode({name => $hsess}));
    is($ps, 200, "the page opens the helper");
    is(active_session($ACME), $hsess, "the page is in the helper, live");
    ok(pump_until(qr/event: helpers\ndata: [^\n]*"current":"\Q$hsess\E"/, 60), "the page gets the helpers event with the helper open");
    my ($fs) = http('POST', '/helper/stop', $GLOBEX, $J->encode({session => $hsess}));
    is($fs, 404, "another account's stop of the helper is refused (404)");
    my ($ns) = http('POST', '/helper/stop', $ACME, $J->encode({session => $session}));
    is($ns, 404, "a stop of a chat, which is no helper, is refused (404)");
    my ($ms) = http('POST', '/message', $ACME, $J->encode({text => "talk to you: hello helper"}));
    is($ms, 202, "the words to the helper are taken");
    ok(wait_chat("$aidir_ui/sessions/$hsess/chat", qr/talk to you: hello helper/, 60), "the helper's history has the words");
    ok(wait_until(sub { nmsgs("$aidir_ui/sessions/$hsess/chat") >= 4 }, 90), "the helper answers them");
    my ($bs) = http('POST', '/session', $ACME, $J->encode({name => $session}));
    is($bs, 200, "the page goes back to the chat");
    is(active_session($ACME), $session, "the page is in the chat again");
    ok(pump_until(qr/event: helpers\ndata: [^\n]*"current":"\Q$session\E"/, 60), "the helpers event has the chat open");
    is(ask("say hello to the chat"), 202, "the chat's next message");
    ok(wait_chat($chat, qr/\[talked with helper talky \(strix\) meanwhile\]\nuser: talk to you: hello helper\n/, 60),
        "the message to the chat carries the talk of the helper") or diag(slurp($chat) =~ s/\n/ | /gr);
    is(ask("say one more thing to the chat"), 202, "another message to the chat");
    ok(wait_until(sub { chat_has($chat, qr/one more thing/) }, 60), "the second message is in the chat");
    is(count_text($chat, qr/talked with helper talky/), 1, "the talk is in one message only");

    # the chat runs on strix now: a helper at the chat's own place is named by its machine (stage 2's rule)
    is(use_helper('talky', 'strix', "hang"), 202, "a task that hangs on strix (30 seconds)");
    ok(wait_until(sub { slurp(agent_chat('strix', 'talky')) =~ /sleep 30/ }, 60), "the helper's bash runs on strix");
    my ($st) = http('POST', '/helper/stop', $ACME, $J->encode({session => $hsess}));
    is($st, 202, "the page stops the running task");
    ok(wait_chat($chat, qr/\[job J\d+ \(helper\): failed\].*stopped by the user on the page/s, 90),
        "the chat gets the stop as the job's error") or diag(slurp($chat) =~ s/\n/ | /gr);
    my ($st2) = http('POST', '/helper/stop', $ACME, $J->encode({session => $hsess}));
    is($st2, 409, "nothing runs now: a second stop is 409");
    my ($bad) = http('POST', '/helper/stop', $ACME, $J->encode({session => '../x'}));
    is($bad, 400, "a stop with a name that is not a session is 400");
}

FakeLLM::stop();
done_testing();
