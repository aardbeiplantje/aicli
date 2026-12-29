#!/usr/bin/perl
# A project's chat on an agent, through the web interface, end to end, with separate processes: a broker
# (broker.pl), the web interface (ai.pl --ui: the master, which hosts the account's model requests with the fake
# provider), an agent (ai.pl --agent: chats on by default, no tunnel host anywhere, no provider), and a fake
# provider (t/lib/FakeLLM.pm). The login is the nginx way (AI_GATE_SECRET, X-Aicli-Gate, X-Aicli-Account).
#
# Checked: the enrollment token from /agent/token; the project bound to the agent; a message whose bash call writes
# a file: the file is on the agent and not in the server's project; the answer reaches the page's stream and the
# server's history (the mirror); binding back to "this server" runs there; the same session is used again after its
# worker ended; the agent killed and started again by its PID (the next message works); the agent down (the clear
# failure, nothing runs on the server); another account cannot bind to the agent nor see it.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
use File::Temp ();
use File::Path ();
use Cwd ();
use POSIX ();
use IO::Socket::INET ();
use IO::Select ();
use JSON::XS ();
use FakeLLM ();

plan skip_all => "no perl for the child processes" unless -x $^X;

my $J = JSON::XS->new->canonical(1)->utf8;
my $root_dir = Cwd::abs_path("$FindBin::Bin/..");
my $broker_pl = "$root_dir/broker.pl";
my $ai_pl = "$root_dir/ai.pl";
my $tmp = File::Temp::tempdir(CLEANUP => !$ENV{KEEP_TMP});
my $projects = "$tmp/projects";   # the server's workspace: its projects are the directories under it
my $work = "$tmp/work";           # the agent's work directory: its projects are there
mkdir($projects) or die "projects: $!";
mkdir($work) or die "work: $!";

my $GATE = 'gate-secret-216';
my $ACME = 'a' x 32;              # the account of the chats (an account ID: 32 hex digits)
my $GLOBEX = 'b' x 32;            # another account
my $PID = {};                     # the child processes by name (killed by PID, never by name)
my $LLM = FakeLLM::start();
my @tmp_ports = map {free_port()} 1 .. 2;
my ($bport, $uport) = @tmp_ports;
my $socket = "$tmp/broker.sock";
my $agent_url = "http://127.0.0.1:$bport";
my $aidir_ui = "$tmp/ui-ai";

open(my $cfh, '>', "$tmp/broker.json") or die "broker.json: $!";
print {$cfh} $J->encode({}) or die "broker.json: $!";
close($cfh) or die "broker.json: $!";

# what every child needs: the path of the modules (the test runs with PERL5LIB), the temporary directory
sub base_env {
    return (PATH => $ENV{PATH}, HOME => $tmp, PERL5LIB => ($ENV{PERL5LIB} // ""), TMPDIR => ($ENV{TMPDIR} // "/tmp"));
}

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

# a child process: $env is its whole environment, $args the program's arguments; its output goes to $log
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

# a child ended by its PID (TERM), and reaped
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

# one request to the web interface, as nginx sends it for a login: the reply's status and its JSON (or text)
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

# the page's event stream of an account: read in the background of each step (what came, as text)
my ($ev, $stream) = (undef, '');
sub open_events {
    my ($account) = @_;
    $ev = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $uport, Timeout => 10) or die "events: $!";
    print {$ev} "GET /events HTTP/1.1\r\nHost: x\r\nX-Aicli-Gate: $GATE\r\nX-Aicli-Account: $account\r\n\r\n";
    $ev->blocking(0);
    $stream = '';
    return;
}

# read the stream until $re matches its text (or $secs pass); returns whether it matched
sub pump_until {
    my ($re, $secs) = @_;
    my $t0 = time;
    while (time - $t0 < $secs) {
        return 1 if $stream =~ $re;
        my $sel = IO::Select->new($ev);
        next unless $sel->can_read(0.5);
        my $n = sysread($ev, my $buf, 65536);
        # a non-blocking read with nothing in it is not the end: only a 0 (the end of the stream) is
        if (!defined $n) { next if $! == POSIX::EAGAIN() or $! == POSIX::EWOULDBLOCK(); last }
        last if $n == 0;
        $stream .= $buf;
    }
    return $stream =~ $re ? 1 : 0;
}

my $ANSWER = qr/The tool said: e2e-written-42/;

# one message and its whole turn: sent, answered after its bash call in the server's copy of the chat, and the page
# idle again. The page's stream is only drained here: it shows old answers again (the history), so it cannot be counted
my $chat_file;
sub say_turn {
    my ($text, $secs) = @_;
    my ($s) = http('POST', '/message', $ACME, $J->encode({text => $text}));
    return 0 unless $s == 202;
    return turn_done($text, $secs);
}

sub turn_done {
    my ($text, $secs) = @_;
    my $t0 = time;
    while (time - $t0 < ($secs // 90)) {
        pump_until(qr/\A\z(?!)/, 0.5);
        next unless slurp($chat_file) =~ /\Q$text\E"?.*?The tool said: e2e-written-42/s;
        my ($s, $now) = http('GET', '/state', $ACME);
        return 1 if $s == 200 and !$now->{busy} and !$now->{queued};
    }
    diag("no whole turn for '$text': ".substr($stream, -600));
    return 0;
}

sub bind_to {
    my ($agent) = @_;
    my ($s, $r) = http('POST', '/project/agent', $ACME, $J->encode({project => "$ACME/proj", agent => $agent}));
    diag($J->encode($r)) if $s != 200 and ref $r;
    return $s;
}

sub agent_online {
    my ($s, $list) = http('GET', '/agent/list', $ACME);
    return $s == 200 && grep({$_->{name} eq 'strix' && $_->{online}} @{$list->{agents} // []}) ? 1 : 0;
}

# --- the broker, the web interface and the fake provider ------------------------------------------------------
spawn('broker', +{base_env(), AI_BROKER_CONFIG => "$tmp/broker.json", AI_BROKER_SOCKET => $socket,
    AI_BROKER_AGENT_LISTEN => "127.0.0.1:$bport", AI_BROKER_STATE => "$tmp/broker-state.json"},
    "$tmp/broker.log", $broker_pl, 'serve');
ok(wait_until(sub { up_at($bport) }, 20), "the broker listens");

spawn('ui', +{base_env(), AI_DIR => $aidir_ui, AI_CONFIG => "$tmp/noconfig", AI_LOCAL_SERVER => $LLM,
    AI_MODEL => 'fake-1', AI_WORKSPACE => $projects, AI_GATE_SECRET => $GATE, AI_BROKER_SOCKET => $socket,
    AI_BROKER_AGENT_URL => $agent_url},
    "$tmp/ui.log", "-I$root_dir", $ai_pl, "--ui=$uport", "--ui-bind=127.0.0.1");
ok(wait_until(sub { up_at($uport) }, 30), "ai.pl --ui is up") or BAIL_OUT("no web interface");

# --- the agent: enrolled with the account's token from /agent/token, then run ----------------------------------
my ($st, $tok) = http('POST', '/agent/token', $ACME, '{}');
is($st, 200, "the enrollment token is made for the login") or diag($tok);
my $enroll = $tok->{token} // '';
ok(length($enroll) >= 16, "the enrollment token is there");

my $agent_env = {base_env(), AI_DIR => "$tmp/agent-ai"};
spawn('agent', $agent_env, "$tmp/agent.log", "-I$root_dir", $ai_pl, '--enroll', $enroll, '--broker', $agent_url,
    '--name', 'strix', '--tags', 'chat', '--agent', '--work', $work);
my $online = wait_until(sub {
    my ($s, $list) = http('GET', '/agent/list', $ACME);
    return $s == 200 && grep({$_->{name} eq 'strix' && $_->{online}} @{$list->{agents} // []});
}, 60);
ok($online, "the agent strix enrolled and connected") or diag(slurp("$tmp/agent.log"));
my $log_text = slurp("$tmp/agent.log");
like($log_text, qr/chats on/, "the agent's start line says the chats are on (no flag)");

# --- the project, bound to the agent -------------------------------------------------------------------------
($st, my $made) = http('POST', '/project/new', $ACME, $J->encode({name => 'proj'}));
is($st, 200, "the project is made in the login's account") or diag($made);
my $rel = $made->{project} // "$ACME/proj";
is($rel, "$ACME/proj", "the project is account/proj");

($st, my $bound) = http('POST', '/project/agent', $ACME, $J->encode({project => $rel, agent => 'strix'}));
is($st, 200, "the project is bound to the agent strix") or diag($bound);

my ($sst, $state) = http('GET', '/state', $ACME);
my $session = $state->{session} // '';
ok(length($session), "the page has its session (".($session || 'none').")");
open_events($ACME);
ok(pump_until(qr/event: state/, 20), "the page's stream is up");

# --- a message: the bash call writes a file on the agent, the answer reaches the page -----------------------
($st, my $sent) = http('POST', '/message', $ACME, $J->encode({text => 'write f1.txt'}));
ok($st == 202 || $st == 200, "the message is taken") or diag("status $st");
ok(pump_until($ANSWER, 90), "the answer, after the bash call, reaches the page") or diag(substr($stream, -800));
ok(-f "$work/$rel/f1.txt", "the file is in the agent's work directory (the project's)");
ok(!-e "$projects/$rel/f1.txt", "the file is NOT in the server's project");

# the server keeps the conversation: the mirror of the chat is in its session directory
$chat_file = "$aidir_ui/sessions/$session/chat";
ok(turn_done('write f1.txt', 30), "the answer is in the server's history (the chat file), and the turn has ended");

# --- binding back to this server: the chat runs there -------------------------------------------------------
is(bind_to(''), 200, "the project goes back to this server");
ok(say_turn('write local.txt'), "a message on this server is answered");
ok(-f "$projects/$rel/local.txt", "the file is in the server's project (this server runs it)");
ok(!-e "$work/$rel/local.txt", "and not on the agent");

# --- the same session, again on the agent: its worker was ended by the binding ----------------------------
is(bind_to('strix'), 200, "the project is bound to the agent again");
ok(say_turn('write f2.txt'), "the same session is used again on the agent");
ok(-f "$work/$rel/f2.txt", "the second file is on the agent too");
ok(!-e "$projects/$rel/f2.txt", "and not on the server");
# the chat went agent, server, agent: the newest copy wins each time, so nobody lost a turn
my $server_chat = slurp($chat_file);
ok(all_in($server_chat, qr/write f1\.txt/, qr/write local\.txt/, qr/write f2\.txt/), "the server's chat has all three turns");
is(slurp("$tmp/agent-ai/sessions/$session/chat"), $server_chat, "and the agent's chat is the same");
my @n = $server_chat =~ /messages: (\d+)/g;
is(scalar(@n), 3, "three answers");
ok($n[1] > $n[0] && $n[2] > $n[1], "each request had the turns before it (messages: @n)");
like($server_chat, qr/model: fake-1/, "the agent has no model of its own: it uses the server's");

# --- the agent killed (by its PID) and started again: the next message works -----------------------------------
$stream = '';
ok(stop_child('agent'), "the agent is stopped by its PID");
spawn('agent', $agent_env, "$tmp/agent.log", "-I$root_dir", $ai_pl, '--agent', '--work', $work);
ok(wait_until(\&agent_online, 60), "the agent is connected again");
ok(pump_until(qr/started again|is not connected/, 60), "the page is told the agent's session ended");
ok(say_turn('write f3.txt'), "the next message after the agent's restart is answered");
ok(-f "$work/$rel/f3.txt", "the third file is on the agent");

# --- the agent down: the clear failure, and nothing runs on the server ------------------------------------------
$stream = '';
ok(stop_child('agent'), "the agent is stopped again");
ok(wait_until(sub { !agent_online() }, 100), "the agent is offline in the list");
ok(pump_until(qr/is not connected/, 60), "the page is told the agent is not connected");
$stream = '';
($st, $sent) = http('POST', '/message', $ACME, $J->encode({text => 'write f4.txt'}));
ok(pump_until(qr/is not connected; start it with ai\.pl --agent/, 90), "a message with the agent down gets the clear failure")
    or diag(substr($stream, -600));
ok(!-e "$projects/$rel/f4.txt" && !-e "$work/$rel/f4.txt", "nothing ran: no file in the server's project, none on the agent");

# binding to this server while the agent is down: it runs here
is(bind_to(''), 200, "the project goes back to this server while the agent is down");
ok(say_turn('write local2.txt'), "the message runs on this server");
ok(-f "$projects/$rel/local2.txt", "its file is in the server's project");

# --- a large chat (over 1 MB) on the server: the page's requests still answer, and the agent takes the chat -----
{
    my $big = 'x' x 1_200_000;
    open(my $ch, '>>', $chat_file) or die "chat: $!";
    print {$ch} $J->encode({role => 'user', content => "[BASH_7c48 RESULT_d170\n$big\nRESULT_d170]"})."\n" or die "chat: $!";
    close($ch) or die "chat: $!";
}
spawn('agent', $agent_env, "$tmp/agent.log", "-I$root_dir", $ai_pl, '--agent', '--work', $work);
ok(wait_until(\&agent_online, 60), "the agent is connected for the large chat");
is(bind_to('strix'), 200, "the project is bound to the agent with the large chat");
($st, $sent) = http('POST', '/message', $ACME, $J->encode({text => 'write big1.txt'}));
my $t_state = time;
my ($gs) = http('GET', '/state', $ACME);
is($gs, 200, "the page's state still answers while the copy goes");
ok(time - $t_state < 10, "and at once");
ok(turn_done('write big1.txt', 120), "a turn with a chat over 1 MB is answered on the agent");
ok(-f "$work/$rel/big1.txt", "its file is on the agent");

# --- the agent's own copy deleted: the conversation comes back from the server; a message sent at once after the
# --- agent's start is answered, or fails so that the page shows it: never silence
my ($last_n) = (slurp($chat_file) =~ /messages: (\d+)/g)[-1];
ok(stop_child('agent'), "the agent is stopped for its session to be deleted");
ok(-d "$tmp/agent-ai/sessions/$session", "the agent has its session directory");
File::Path::remove_tree("$tmp/agent-ai/sessions/$session");
ok(!-d "$tmp/agent-ai/sessions/$session", "and it is deleted");
$stream = '';
spawn('agent', $agent_env, "$tmp/agent.log", "-I$root_dir", $ai_pl, '--agent', '--work', $work);
ok(wait_until(\&agent_online, 60), "the agent is connected again, without its session");
($st, $sent) = http('POST', '/message', $ACME, $J->encode({text => 'write g4.txt'}));
my $told = 0;
{
    my $t0 = time;
    while (time - $t0 < 60 and !$told) {
        pump_until(qr/\A\z(?!)/, 0.5);
        $told = $stream =~ /event: failed\ndata: [^\n]*(?:started again|send the message again)/ ? 'failed'
            : slurp($chat_file) =~ /write g4\.txt.*?The tool said: e2e-written-42/s ? 'answered' : 0;
    }
}
ok($told, "a message at once after the agent's start: ".($told || 'silence')) or diag(substr($stream, -600));
ok($told eq 'answered' ? turn_done('write g4.txt', 60) : say_turn('write g4.txt'), "the conversation goes on on the agent");
my ($new_n) = (slurp($chat_file) =~ /messages: (\d+)/g)[-1];
ok($new_n > $last_n, "its request has the server's conversation (messages: $new_n after $last_n)");
ok(-f "$work/$rel/g4.txt", "its file is on the agent");

# --- a model the page chooses for the session: it runs on the agent, and the next open starts with it ----------
($st, $sent) = http('POST', '/model', $ACME, $J->encode({id => 'fake-2'}));
is($st, 202, "the page chooses another model for the session") or diag($sent);
like(slurp("$aidir_ui/sessions/$session/model"), qr/fake-2/, "the server keeps the model of the session");
ok(say_turn('write m1.txt'), "a turn with the new model is answered");
like(slurp($chat_file), qr/write m1\.txt.*model: fake-2/s, "the agent asks the provider for the model that was chosen");
# with no worker of the session (the binding ends it), the choice is kept too
is(bind_to(''), 200, "the project goes to this server");
is(bind_to('strix'), 200, "and back to the agent: the session has no worker now");
($st, $sent) = http('POST', '/model', $ACME, $J->encode({id => 'fake-1'}));
is($st, 202, "a model is chosen with no worker");
like(slurp("$aidir_ui/sessions/$session/model"), qr/fake-1/, "the server keeps that one too");
ok(say_turn('write m2.txt'), "the turn after it is answered");
like(slurp($chat_file), qr/write m2\.txt.*model: fake-1/s, "with that model");

# --- a chat too big to copy: refused with the reason, and the server's chat stays as it is ---------------------
is(bind_to(''), 200, "the project goes to this server for the last time");
is(bind_to('strix'), 200, "and back to the agent");
{
    open(my $ch, '>>', $chat_file) or die "chat: $!";
    print {$ch} $J->encode({role => 'user', content => "[BASH_7c48 RESULT_d170\n".('y' x 4_300_000)."\nRESULT_d170]"})."\n" or die "chat: $!";
    close($ch) or die "chat: $!";
}
my $big_size = -s $chat_file;
$stream = '';
($st, $sent) = http('POST', '/message', $ACME, $J->encode({text => 'write big2.txt'}));
ok(pump_until(qr/too long to run on the agent strix/, 30), "a chat over the copy's limit is refused with the reason");
is(-s $chat_file, $big_size, "the server's chat is untouched");
ok(!-e "$work/$rel/big2.txt", "and nothing ran on the agent");

# --- another account: no project of this one, no agent of this one -----------------------------------------
($st, my $ours) = http('POST', '/project/agent', $GLOBEX, $J->encode({project => $rel, agent => ''}));
is($st, 404, "another account cannot change the project") or diag($ours);
($st, my $gproj) = http('POST', '/project/new', $GLOBEX, $J->encode({name => 'mine'}));
is($st, 200, "another account makes its own project");
($st, my $gbound) = http('POST', '/project/agent', $GLOBEX, $J->encode({project => "$GLOBEX/mine", agent => 'strix'}));
is($st, 400, "another account cannot bind its project to the agent strix") or diag($gbound);
my ($lst, $glist) = http('GET', '/agent/list', $GLOBEX);
is(scalar(@{$glist->{agents} // []}), 0, "another account sees no agent of this one") or diag($J->encode($glist));

FakeLLM::stop();
done_testing();

sub all_in { my ($text, @re) = @_; for my $re (@re) { return 0 unless $text =~ $re } return 1 }

sub slurp { my ($f) = @_; open(my $fh, '<', $f) or return ''; local $/; my $t = <$fh>; close($fh); return $t // '' }
