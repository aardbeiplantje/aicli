#!/usr/bin/perl
# The restart of an agent (the restart_agent tool; PLAN.md, "remote agents"), with stand-ins and no processes except the
# loop's own timers. The hub keeps the agent's restart level and auto_update (remote_hub.pm). The agent asks for nothing
# and does what the control mailbox says (remote_agent.pm restart_request, remote_chat.pm _control): the request is refused
# unless it is new, young and kept in restart.last; a running job finishes first (60 s at most); the exit code is 75, or
# 76 for an update. The master (helpers.pm _restart) checks the machine, its restart level, the busy sessions and helper
# tasks there, asks the agent through its control mailbox, and answers when the agent is back. The version words of the
# helpers list. The UI's worker table, its sends and its agents are stand-ins: the module code is the code that runs.
use strict; use warnings; no warnings "once";

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..";
use File::Temp ();
use File::Path ();
use Digest::SHA ();
use JSON::XS ();

my $J = JSON::XS->new->canonical(1)->utf8;
my $TMP = File::Temp::tempdir('restart_XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
my $TOKEN = 'agent-token-0123456789abcdef';
my $ID1 = 'aa11bb22cc33dd44ee55ff66';
my $ID2 = '0123456789abcdef01234567';
my $NOW = time;

require remote_hub;
require remote_agent;
require remote_chat;
require remote_tunnel;
require ai;
require ui;
require helpers;
require utils;

# ---------------------------------------------------------------------------------------------------------------------
# the hub: the announce keeps restart (0, 1 or 2) and auto_update; a value outside them is refused
# ---------------------------------------------------------------------------------------------------------------------
{
    my $state = "$TMP/hub-state.json";
    my $hub = remote_hub->new(state_file => $state, agents => {
        strix => {tags => ['regular'], token_sha256 => Digest::SHA::sha256_hex($TOKEN), user => 'acct1'},
    });
    my $announce = sub {
        my ($body) = @_;
        my ($st, $out);
        $hub->http({method => 'POST', path => '/agents/tools', headers => {authorization => "Bearer $TOKEN"},
            body => $J->encode($body)}, sub { ($st, $out) = @_ }, $NOW);
        return $st;
    };
    is($announce->({tools => [], restart => 2, auto_update => JSON::XS::false()}), 200, "an announce with restart 2 and auto_update false is taken");
    my ($a) = grep {$_->{name} eq 'strix'} @{$hub->agents_of('acct1')};
    is($a->{restart}, 2, "agents_of gives the restart level");
    is($a->{auto_update}, 0, "and auto_update 0 (false)");
    is($announce->({tools => [], restart => 1}), 200, "restart 1 is taken");
    ($a) = grep {$_->{name} eq 'strix'} @{$hub->agents_of('acct1')};
    is($a->{restart}, 1, "the level of the last start");
    is($a->{auto_update}, 1, "a start without auto_update clears it: true");
    is($announce->({tools => []}), 200, "an old agent's start (no restart key) is taken");
    ($a) = grep {$_->{name} eq 'strix'} @{$hub->agents_of('acct1')};
    is($a->{restart}, 0, "no restart key: restart 0");
    is($announce->({tools => [], restart => 3}), 400, "restart 3 is refused");
    is($announce->({tools => [], restart => 'yes'}), 400, "restart as a word is refused");
    is($announce->({tools => [], restart => 2, auto_update => 'maybe'}), 400, "auto_update as a word is refused");
    is($announce->({tools => [], restart => 2}), 200, "restart 2 again");
    my $again = remote_hub->new(state_file => $state);
    ($a) = grep {$_->{name} eq 'strix'} @{$again->agents_of('acct1')};
    is($a->{restart}, 2, "the restart level is kept in the state file (a broker's restart)");
}

# ---------------------------------------------------------------------------------------------------------------------
# the agent: restart_request
# ---------------------------------------------------------------------------------------------------------------------
my $STATE = "$TMP/agent-state";
File::Path::make_path($STATE);
sub reset_agent {
    $remote_agent::RESTARTING = 0;
    $remote_agent::EXIT = 0;
    %remote_agent::OPEN = ();
    $remote_agent::RESTART_WAIT = 60;
    $remote_agent::RESTART_LEVEL = 2;
    $remote_agent::STATE_DIR = $STATE;
    $::LOOP = 0;
    unlink "$STATE/restart.last";
    chmod 0700, $STATE;
}
sub last_id { my $f = "$STATE/restart.last"; return -e $f ? do { open(my $fh, '<', $f) or die; my $l = <$fh>; chomp $l; $l } : undef }

reset_agent();
{
    is(remote_agent::restart_request('zz', $NOW, 0), undef, "a request with no valid ID is refused");
    is(remote_agent::restart_request($ID1, $NOW - 120, 0), undef, "an old request is refused");
    is(remote_agent::restart_request($ID1, 'soon', 0), undef, "a request with a bad time is refused");
    ok(!$remote_agent::RESTARTING && !defined last_id(), "and nothing is kept or stopped");

    $remote_agent::RESTART_LEVEL = 0;
    is(remote_agent::restart_request($ID1, $NOW, 0), undef, "an agent without AI_AGENT_RESTART refuses a restart");
    ok(!defined last_id(), "and keeps no ID");
    $remote_agent::RESTART_LEVEL = 1;
    is(remote_agent::restart_request($ID1, $NOW, 1), undef, "a detached agent (level 1) refuses an update");
    ok(!$remote_agent::RESTARTING, "and is not restarting");
    $remote_agent::RESTART_LEVEL = 2;
}

reset_agent();
{
    my $ok = remote_agent::restart_request($ID1, $NOW, 0);
    is($ok, 1, "a new, young restart request is accepted");
    ok($remote_agent::RESTARTING, "the agent is restarting: no job is polled, no session opened");
    is($remote_agent::EXIT, 75, "its exit code is 75");
    is(last_id(), $ID1, "the ID is kept in restart.last before the exit");
    ok(!$::LOOP, "no job is open: the loop ends at once");
    is(remote_agent::restart_request($ID2, $NOW, 0), undef, "a second request while it restarts is refused");
}

# the same ID again (the mailbox keeps the request and the agent reads it after its start): ignored
reset_agent();
{
    open(my $fh, '>', "$STATE/restart.last") or die; print {$fh} "$ID1\n"; close($fh);
    is(remote_agent::restart_request($ID1, $NOW, 0), undef, "the ID kept in restart.last is ignored");
    ok(!$remote_agent::RESTARTING, "and it does not restart again");
    is(remote_agent::restart_request($ID2, $NOW, 0), 1, "a new ID is accepted after it");
    is(last_id(), $ID2, "and kept instead");
}

# an update: exit 76, with level 2 only
reset_agent();
{
    is(remote_agent::restart_request($ID1, $NOW, 1), 1, "an update request is accepted with level 2");
    is($remote_agent::EXIT, 76, "its exit code is 76");
}

# a file that cannot be written: no restart, and the reason is logged
SKIP: {
    skip "the unwritable state directory needs a user who is not root", 3 if $< == 0;
    reset_agent();
    chmod 0500, $STATE or die "chmod: $!";
    is(remote_agent::restart_request($ID1, $NOW, 0), undef, "restart.last cannot be written: no restart");
    ok(!$remote_agent::RESTARTING && $remote_agent::EXIT == 0, "the agent goes on as it was");
    ok(!defined last_id(), "and keeps no ID");
    chmod 0700, $STATE or die "chmod: $!";
}

# a running job finishes and posts its result first; the loop ends after it
reset_agent();
{
    $remote_agent::OPEN{'j1'} = 1;
    $::LOOP = 1;
    my $t0 = time;
    is(remote_agent::restart_request($ID1, $NOW, 0), 1, "a restart with a job running is accepted");
    ok($::LOOP, "the loop goes on while the job runs");
    loop::timer(1, sub { delete $remote_agent::OPEN{'j1'} });
    loop::timer(15, sub { $::LOOP = 0 });   # a guard: the test must not hang
    loop::run(sub { !$::LOOP });
    ok(time() - $t0 < 15, "the job's end ends the loop (not the guard)");
    is($remote_agent::EXIT, 75, "and the exit is 75");
}

# a job that does not finish: the loop ends after the wait anyway
reset_agent();
{
    $remote_agent::OPEN{'j2'} = 1;
    $remote_agent::RESTART_WAIT = 1;
    $::LOOP = 1;
    is(remote_agent::restart_request($ID1, $NOW, 1), 1, "an update with a job that does not finish is accepted");
    loop::timer(15, sub { $::LOOP = 0 });
    loop::run(sub { !$::LOOP });
    is($remote_agent::EXIT, 76, "after the wait the loop ends, exit 76");
    delete $remote_agent::OPEN{'j2'};
}

# the agent's start announces restart and auto_update; no poll while it restarts
{
    my @posted;
    no warnings 'redefine';
    local *loop::http = sub { my %a = @_; push @posted, \%a; return {} };
    my $agent = remote_agent->new(url => 'https://broker.example', name => 'strix', work => "$TMP/work",
        token => $TOKEN, restart => 2, auto_update => 0);
    $agent->_announce();
    my $body = $J->decode($posted[-1]{data});
    is($body->{restart}, 2, "the announce carries restart 2");
    is($body->{auto_update}, JSON::XS::false(), "and auto_update false");
    my $quiet = remote_agent->new(url => 'https://broker.example', name => 'strix', work => "$TMP/work", token => $TOKEN);
    @posted = ();
    $quiet->_announce();
    my $b2 = $J->decode($posted[-1]{data});
    is($b2->{restart}, 0, "an agent without a restart level announces 0");
    ok(!exists $b2->{auto_update}, "and no auto_update key when it is on");
    @posted = ();
    $remote_agent::RESTARTING = 1;
    $quiet->_poll();
    is(scalar(@posted), 0, "while it restarts it polls for no job");
    $remote_agent::RESTARTING = 0;
}

# the control mailbox: a request is read by the chat's reader (remote_chat.pm _control)
reset_agent();
{
    my $chat = remote_chat->new(url => 'https://broker.example', name => 'strix', token => $TOKEN, work => "$TMP/work");
    $chat->_control(qq({"restart":"$ID1","at":$NOW,"update":true}\n));
    is($remote_agent::EXIT, 76, "the control request {update: true} is an update: exit 76");
    reset_agent();
    $chat->_control(qq({"restart":"$ID2","at":$NOW,"update":false}\n));
    is($remote_agent::EXIT, 75, "and {update: false} is a restart: exit 75");
}

# the master's request into the control mailbox: an ID and the update flag
{
    my @written;
    no warnings 'redefine';
    local *remote_tunnel::mail::new = sub { my ($c, %a) = @_; return bless {%a}, 'remote_tunnel::mail' };
    local *remote_tunnel::mail::write = sub { my ($self, $bytes) = @_; push @written, [$self->{key}, $bytes]; return 1 };
    my $id = remote_chat::request_restart(url => 'https://broker.example', token => $TOKEN, agent => 'strix', update => 1);
    like($id, qr/\A[0-9a-f]{16,64}\z/, "the request has an ID of 16 to 64 hex digits");
    is($written[-1][0], 'strix/_ctl', "it goes to the agent's control mailbox");
    my $m = $J->decode($written[-1][1]);
    is($m->{restart}, $id, "and says the same ID");
    is($m->{update}, JSON::XS::true(), "and update true");
    remote_chat::request_restart(url => 'https://broker.example', token => $TOKEN, agent => 'strix', update => 0);
    is($J->decode($written[-1][1])->{update}, JSON::XS::false(), "a restart says update false");
}

# ---------------------------------------------------------------------------------------------------------------------
# the master: helpers.pm _restart, with stand-ins for the page, the broker and the agents
# ---------------------------------------------------------------------------------------------------------------------
our @SENT;
our %AGENTS;            # account => the agents the broker gives
our %PLACE;             # project rel => the agent it is bound to
our %PROJ;              # session => project rel
our @REQ;               # the restart requests written to a control mailbox
our @TIMERS;            # the loop timers the code asked for (not run here)
{
    no warnings 'redefine';
    *ui::_send_to = sub { push @SENT, [@_] };
    *ui::publish = sub { return };
    *ui::publish_each = sub { return };
    *ui::publish_helpers = sub { return };
    *ui::broker_configured = sub { 1 };
    *ui::_agents_of = sub { my ($acct, $cb) = @_; $cb->([@{$AGENTS{$acct} // []}]) };
    *ui::_agent_of_project = sub { $PLACE{$_[0]} };
    *ui::_project_account = sub { (split m{/}, $_[0] // '', 2)[0] };
    *ui::_host_for = sub { my ($acct, $cb) = @_; $cb->() };
    *ai::session_project = sub { $PROJ{$_[0]} };
    *remote_chat::request_restart = sub {
        my %a = @_;
        my $f = "$ai::BASE_DIR/auto-update.json";
        $a{file_at_request} = -e $f ? do { local $/; open(my $fh, '<', $f) or die; <$fh> } : undef;
        push @REQ, \%a;
        return $ID1;
    };
    *loop::timer = sub { push @TIMERS, $_[1]; return };
}
$ai::SESSIONS_DIR = "$TMP/sessions";
$ai::ROOT = "$TMP/root";
$ai::BASE_DIR = "$TMP/state";
File::Path::make_path("$TMP/state");
File::Path::make_path($ai::SESSIONS_DIR, "$TMP/root/acct1/proj");
%ui::HOST = (acct1 => {token => 'host-token'});
$ui::AGENT_URL = 'https://broker.example';

sub sent_to { my ($s) = @_; return [map {$_->[1]} grep {$_->[0] eq $s} @SENT] }
sub answers { my ($s) = @_; return [grep {exists $_->{helper_result}} @{sent_to($s)}] }
sub restart_req {
    my ($asker, $id, %req) = @_;
    helpers::from_worker($asker, {op => 'restart', id => $id, %req});
    return;
}
sub agent {
    my (%a) = @_;
    return {name => 'strix', online => 1, restart => 2, started => 100, tags => ['regular'],
        about => {version => 'abc1234 2026-12-30'}, %a};
}
sub reset_master {
    @SENT = (); @REQ = (); @TIMERS = ();
    %helpers::RESTARTING = (); %helpers::RESTART_WAIT = (); %helpers::RESTART_LATER = ();
    %ui::worker = (
        'chat-a' => {busy => 0},
    );
    %PLACE = ('acct1/proj' => '');
    %PROJ = ('chat-a' => 'acct1/proj');
    %AGENTS = (acct1 => [agent()]);
}

# the ask from a chat on this server, to an agent that is connected and restartable
reset_master();
{
    restart_req('chat-a', $ID1, machine => 'strix');
    my ($progress) = grep {exists $_->{helper_progress}} map {$_->[1]} @SENT;
    is(scalar(@REQ), 1, "the request goes to the agent's control mailbox");
    is($REQ[0]{agent}, 'strix', "for the named agent");
    is($REQ[0]{update}, 0, "as a restart");
    ok($helpers::RESTARTING{strix}, "the agent is marked as restarting");
    like($progress->{helper_progress}{text} // '', qr/restarting strix/, "the progress line says restarting");
    restart_req('chat-a', $ID2, machine => 'strix');
    like(answers('chat-a')->[-1]{helper_result}{error} // '', qr/restart of strix is under way/, "a second one at once is refused");
}

# the agent is back (started later, online): the answer is its version, the lock is released
{
    my $rec = (values %helpers::RESTART_WAIT)[0];
    $AGENTS{acct1} = [agent(started => 200, about => {version => 'def5678 2026-12-30'})];
    helpers::_check_back($rec);
    my ($r) = grep {defined $_->{helper_result}{text}} @{answers('chat-a')};
    like($r->{helper_result}{text} // '', qr/^strix restarted in \d+ s, version def5678 2026-12-30$/, "back: the answer is the restart and its version");
    ok(!$helpers::RESTARTING{strix}, "the lock is released");
}

# a machine that is busy: refused with the names, unless force
reset_master();
{
    $ui::worker{'chat-b'} = {busy => 1, remote => 'strix'};
    $PROJ{'chat-b'} = 'acct1/proj';
    restart_req('chat-a', $ID1, machine => 'strix');
    like(answers('chat-a')->[-1]{helper_result}{error} // '', qr/strix is busy \(chat-b\)/, "a busy session there is named");
    is(scalar(@REQ), 0, "and nothing is sent");
    restart_req('chat-a', $ID2, machine => 'strix', force => 1);
    is(scalar(@REQ), 1, "with force the restart goes on");
    delete $ui::worker{'chat-b'};
}

# a helper task waiting or running there is busy too
reset_master();
{
    %helpers::RUN = ('helper-x-1' => {});
    %helpers::QUEUE = ();
    no warnings 'redefine';
    local *helpers::place_of = sub { 'strix' };
    local *ai::session_project = sub { $PROJ{$_[0]} // 'acct1/proj' };
    restart_req('chat-a', $ID1, machine => 'strix');
    like(answers('chat-a')->[-1]{helper_result}{error} // '', qr/busy \(helper /, "a helper task there is busy");
    %helpers::RUN = ();
}

# its own chat: answered at once, and the restart comes when the turn is over
reset_master();
{
    $PLACE{'acct1/proj'} = 'strix';
    restart_req('chat-a', $ID1, machine => 'strix');
    like(answers('chat-a')->[-1]{helper_result}{text} // '', qr/strix restarts when this answer is over/, "on its own agent: answered at once");
    is(scalar(@REQ), 0, "nothing is sent before the turn is over");
    helpers::restart_after_turn('chat-a');
    is(scalar(@REQ), 1, "the turn over: the restart is sent");
    ok(!%helpers::RESTART_LATER, "and nothing is left to do");
}

# the update of a detached agent is refused with the way out; a restart of it is fine
reset_master();
{
    $AGENTS{acct1} = [agent(name => 'det', restart => 1, about => {version => 'abc1234 x'})];
    restart_req('chat-a', $ID1, machine => 'det', update => 1);
    like(answers('chat-a')->[-1]{helper_result}{error} // '', qr/runs detached.*agent.sh --stop/, "an update of a detached agent: the way out");
    restart_req('chat-a', $ID2, machine => 'det');
    is(scalar(@REQ), 1, "a restart of a detached agent is sent");
}

# an agent with no restart level (started without the new agent.sh), not connected, this server
reset_master();
{
    $AGENTS{acct1} = [agent(restart => 0)];
    restart_req('chat-a', $ID1, machine => 'strix');
    like(answers('chat-a')->[-1]{helper_result}{error} // '', qr/started without agent\.sh of this version/, "an old agent: stop it and start it once");
    $AGENTS{acct1} = [agent(online => 0)];
    restart_req('chat-a', $ID2, machine => 'strix');
    like(answers('chat-a')->[-1]{helper_result}{error} // '', qr/not connected now/, "an agent not connected");
    restart_req('chat-a', $ID2, machine => 'this server');
    like(answers('chat-a')->[-1]{helper_result}{error} // '', qr/this server is deployed, not restarted from here/, "this server is never restarted from here");
    is(scalar(@REQ), 0, "none of them sent anything");
}

# no machine word: the chat's own agent, else the one connected agent, else a question
reset_master();
{
    $AGENTS{acct1} = [agent(name => 'a1'), agent(name => 'a2')];
    restart_req('chat-a', $ID1);
    like(answers('chat-a')->[-1]{helper_result}{error} // '', qr/several machines are connected: name one/, "two connected agents: a question");
    $AGENTS{acct1} = [agent(name => 'a1')];
    restart_req('chat-a', $ID2);
    is($REQ[-1]{agent}, 'a1', "one connected agent: that one");
}

# the cancel of the job stops the waiting: no answer afterwards
reset_master();
{
    restart_req('chat-a', $ID1, machine => 'strix');
    my $rec = (values %helpers::RESTART_WAIT)[0];
    helpers::from_worker('chat-a', {op => 'cancel', id => $ID1});
    ok(!%helpers::RESTART_WAIT, "the cancel removes the wait");
    $AGENTS{acct1} = [agent(started => 300)];
    helpers::_check_back($rec);
    is(scalar(grep {defined $_->{helper_result}{text}} @{answers('chat-a')}), 0, "a cancelled restart gives no answer");
}

# the version words of the helpers list: another version than the server's is said, and a detached agent says so too
{
    my $server = utils::version() // '';
    my @w = helpers::_version_words({restart => 1}, {version => 'zzz9999 old'});
    ok((grep {/\Aanother version than the server/} @w), "a different commit than the server's is said");
    ok((grep {/does not update itself: it runs detached/} @w), "a detached agent says it does not update itself");
    my @same = helpers::_version_words({restart => 2}, {version => (split ' ', $server)[0] . ' extra'});
    ok(!(grep {/another version/} @same), "the same commit: nothing to say");
}

# ---------------------------------------------------------------------------------------------------------------------
# the automatic updates (helpers.pm auto_update_tick): every condition alone, one at a time, once per server version
# ---------------------------------------------------------------------------------------------------------------------
my $SERVER = 'bee2222 2026-12-30';
my $OLD = 'add1111 2026-12-01';
sub auto_reset {
    @REQ = (); @SENT = (); @TIMERS = ();
    %helpers::RESTARTING = (); %helpers::RESTART_WAIT = (); %helpers::RESTART_LATER = ();
    %helpers::AUTO_FLIGHT = (); %helpers::AUTO_SEEN = (); %helpers::AUTO_FAILED = (); %helpers::AUTO_STOP = ();
    %ui::worker = ('chat-a' => {busy => 0});
    %PROJ = ('chat-a' => 'acct1/proj');
    %PLACE = ('acct1/proj' => '');
    unlink "$ai::BASE_DIR/auto-update.json";
}
sub ticks { my ($n) = @_; helpers::auto_update_tick() for 1 .. $n; return }
sub asked_names { return [map {$_->{agent}} @REQ] }
sub wanted { my (%o) = @_; return agent(name => 'ag1', started => 100, about => {version => $OLD}, %o) }
{
    no warnings 'redefine';
    local *utils::version = sub { $SERVER };

    # the conditions, each on its own: the request needs all of them, and the check twice (wanted at the last check too)
    my @cases = (
        ['all hold, checked twice', {}, 1],
        ['not connected', {online => 0}, 0],
        ['restart 1 (detached)', {restart => 1}, 0],
        ['no restart level', {restart => 0}, 0],
        ['auto_update off', {auto_update => 0}, 0],
        ['no version announced', {about => {}}, 0],
        ['an unknown version', {about => {version => 'unknown'}}, 0],
        ['the same commit', {about => {version => 'bee2222 other'}}, 0],
    );
    for my $c (@cases) {
        my ($what, $over, $want) = @$c;
        auto_reset();
        $AGENTS{acct1} = [wanted(%$over)];
        ticks(2);
        is(scalar(@REQ), $want, "auto update: $what -> ".($want ? 'asked' : 'not asked'));
    }
    # busy sessions, a restart under way: not asked
    auto_reset(); $AGENTS{acct1} = [wanted()];
    $ui::worker{'chat-b'} = {busy => 1, remote => 'ag1'}; $PROJ{'chat-b'} = 'acct1/proj';
    ticks(2); is(scalar(@REQ), 0, "auto update: a busy session there -> not asked");
    delete $ui::worker{'chat-b'};
    auto_reset(); $AGENTS{acct1} = [wanted()]; $helpers::RESTARTING{ag1} = 1;
    ticks(2); is(scalar(@REQ), 0, "auto update: a restart under way -> not asked");
    $helpers::RESTARTING{ag1} = 0;

    # wanted at the last check too: the first check only remembers
    auto_reset(); $AGENTS{acct1} = [wanted()];
    ticks(1); is(scalar(@REQ), 0, "the first check does not ask yet");
    ticks(1); is(scalar(@REQ), 1, "the second check asks");

    # the record is written before the request is sent (the request sees it)
    is_deeply($REQ[0]{file_at_request} ? $J->decode($REQ[0]{file_at_request}) : undef,
        {acct1 => {agents => {ag1 => {server => $SERVER, at => $REQ[0]{file_at_request} ? $J->decode($REQ[0]{file_at_request})->{acct1}{agents}{ag1}{at} : 0}}}},
        "the record of the try is kept before the request");
    is($REQ[0]{update}, 1, "the automatic request is an update");

    # one at a time per account: the second waits for the first; the first finishes (back, a new version), the second is asked
    auto_reset(); $AGENTS{acct1} = [wanted(name => 'ag1'), wanted(name => 'ag2')];
    ticks(2); is_deeply(asked_names(), ['ag1'], "two agents wanted: the first one only");
    ticks(2); is_deeply(asked_names(), ['ag1'], "the second waits while the first updates");
    ok(helpers::auto_updating('ag1') && !helpers::auto_updating('ag2'), "auto_updating names the agent in flight");
    my $rec = $helpers::AUTO_FLIGHT{acct1}{rec};
    $AGENTS{acct1} = [wanted(name => 'ag1', started => 200, about => {version => 'dad3333 x'}), wanted(name => 'ag2')];
    helpers::_check_back($rec);
    ok(!%helpers::AUTO_FLIGHT, "back with a new version: the flight is over");
    ok(!$helpers::AUTO_STOP{acct1}, "and the account goes on");
    ticks(3);
    is_deeply(asked_names(), ['ag1', 'ag2'], "then the second is asked");

    # once per server version: after a back agent that is still different, no second try for this server version
    auto_reset(); $AGENTS{acct1} = [wanted(name => 'ag1')];
    ticks(2);
    my $r1 = $helpers::AUTO_FLIGHT{acct1}{rec};
    $AGENTS{acct1} = [wanted(name => 'ag1', started => 200, about => {version => 'dad3333 x'})];
    helpers::_check_back($r1);
    ticks(4);
    is(scalar(@REQ), 1, "the version that stays different is asked once only");

    # the same restart of the master: its memory is gone, the file is kept: still no second try
    auto_reset(); $AGENTS{acct1} = [wanted(name => 'ag1')];
    ticks(2); is(scalar(@REQ), 1, "asked once");
    %helpers::AUTO_SEEN = (); %helpers::AUTO_FLIGHT = (); %helpers::AUTO_STOP = ();
    @REQ = ();
    ticks(4);
    is(scalar(@REQ), 0, "after a restart of the master (the file kept): not asked again for this server version");

    # a failed first stops the second: not back in time -> the account's automatic updates stop; the list says so
    auto_reset(); $AGENTS{acct1} = [wanted(name => 'ag1'), wanted(name => 'ag2')];
    ticks(2);
    my $bad = $helpers::AUTO_FLIGHT{acct1}{rec};
    helpers::_restart_done($bad, undef);
    is($helpers::AUTO_STOP{acct1}, $SERVER, "a failed first (not back): the account's automatic updates stop for this server version");
    ticks(4);
    is_deeply(asked_names(), ['ag1'], "the second is never asked");
    like(helpers::_short({name => 'ag1', online => 1, restart => 2, about => {version => $OLD}}, undef), qr/automatic update failed/,
        "the helpers list says the automatic update failed");

    # came back with the version it had: a failure too
    auto_reset(); $AGENTS{acct1} = [wanted(name => 'ag1')];
    ticks(2);
    my $same = $helpers::AUTO_FLIGHT{acct1}{rec};
    $AGENTS{acct1} = [wanted(name => 'ag1', started => 200, about => {version => $OLD})];
    helpers::_check_back($same);
    is($helpers::AUTO_STOP{acct1}, $SERVER, "back with the same version: a failure, the account stops");

    # a file that cannot be read: nothing is asked
    auto_reset(); $AGENTS{acct1} = [wanted()];
    open(my $fh, '>', "$ai::BASE_DIR/auto-update.json") or die; print {$fh} "not json"; close($fh);
    ticks(2);
    is(scalar(@REQ), 0, "a record that cannot be read: no request");
    unlink "$ai::BASE_DIR/auto-update.json";

    # a record that cannot be written: no request
  SKIP: {
        skip "the unwritable state directory needs a user who is not root", 1 if $< == 0;
        auto_reset(); $AGENTS{acct1} = [wanted()];
        ticks(1);
        chmod 0500, $ai::BASE_DIR or die "chmod: $!";
        ticks(1);
        chmod 0700, $ai::BASE_DIR or die "chmod: $!";
        is(scalar(@REQ), 0, "a record that cannot be written: no request");
    }
}

done_testing();
