#!/usr/bin/perl
# The helpers (helpers.pm) with stand-ins, no processes: the machine's choice (each rule of the plan), the names and the
# words, the queue (one task at a time, at most 10 waiting), the end of a task (the report is the helper's last answer after
# its task's message; a failure when there is none), a helper's worker that goes away, cancels, the progress lines, the
# time limit, and the events a worker may not send (another account's project, a helper's own chat, huge or badly typed
# requests). The UI's worker table, its sends and its agents are stand-ins: the module is the same code the web interface runs.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..";
use File::Temp ();
use File::Path ();
use JSON::XS ();

my $TMP = File::Temp::tempdir('helpers_XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
my $ROOT = "$TMP/root";
my $J = JSON::XS->new->canonical(1)->utf8;

$ENV{AI_HELPER_TIMEOUT} = 7200;
require ai;
require ui;   # the module under test (helpers.pm) is required by ui.pm

$ai::ROOT = $ROOT;
$ai::SESSIONS_DIR = "$TMP/sessions";
$ai::BASE_DIR = "$TMP/state";
File::Path::make_path($ai::SESSIONS_DIR, "$ai::BASE_DIR", "$ROOT/acct1/proj", "$ROOT/acct2/other");

# --- stand-ins: the page's workers and sends, the broker's agents, the session setup -----------------------------
our @SENT;           # [session, message] as the master sent them
our %AGENTS;         # account => the agents the broker gives it
our $BROKER = 1;
our $BROKER_FAILS = 0; # 1: the broker does not tell the typed tools
our $FEED = 0;     # 1: the master's answers go to the worker side (tools::helper_answer) in this process
{
    no warnings 'redefine';
    *ui::_send_to = sub {
        my ($name, $msg) = @_;
        push @SENT, [$name, $msg];
        # a worker's side: the answers go to its tools (ai.pm), as the worker's socket delivers them
        tools::helper_answer($msg->{helper_result}) if $FEED and exists $msg->{helper_result};
        tools::helper_progress($msg->{helper_progress}) if $FEED and exists $msg->{helper_progress};
        return 1;
    };
    # the page's worker: made once, and its first message is the hello (ui.pm, _worker_hello)
    *ui::_worker_for = sub {
        my ($name) = @_;
        return $ui::worker{$name} if $ui::worker{$name};
        $ui::worker{$name} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
        helpers::hello($name);
        return $ui::worker{$name};
    };
    *ui::broker_configured = sub { $BROKER ? 1 : 0 };
    *ui::_agents_of = sub {
        my ($account, $cb) = @_;
        $cb->([@{$AGENTS{$account} // []}]);
    };
    # the broker's answer about the typed tools (remote_tools): strix has one
    *ui::_broker_ask = sub {
        my ($req, $cb) = @_;
        return $cb->({ok => 0, error => 'no broker'}) if $BROKER_FAILS;
        $cb->({ok => 1, agents => [{name => 'strix', online => 1, tools => [{name => 'flash', description => 'flash the board',
            params => [{name => 'port', type => 'string', required => 1}]}]}, {name => 'bare', online => 1, tools => []}]});
    };
    *ui::publish_each = sub { return };
    *ui::publish = sub { return };
    *ai::init_session = sub {
        my ($s) = @_;
        my $dir = "$ai::SESSIONS_DIR/$s";
        File::Path::make_path($dir);
        open(my $fh, '>', "$dir/chat") or die "chat: $!"; close($fh);
        return;
    };
    *ai::in_project = sub { my ($dir, $code) = @_; return $code->() };
}

sub sent_to { my ($name) = @_; return [map {$_->[1]} grep {$_->[0] eq $name} @SENT] }
sub last_sent { my ($name, $key) = @_; my @m = grep {exists $_->{$key}} @{sent_to($name)}; return $m[-1] }
sub clear_sent { @SENT = () }

sub make_chat {
    my ($s, $rel) = @_;
    my $dir = "$ai::SESSIONS_DIR/$s";
    File::Path::make_path($dir);
    open(my $fh, '>', "$dir/cwd") or die "cwd: $!"; print {$fh} "$ROOT/$rel\n"; close($fh);
    return $s;
}

# a chat's messages, as the helper's worker writes them: the task's message, then the answers
sub write_chat {
    my ($s, @msgs) = @_;
    my $dir = "$ai::SESSIONS_DIR/$s";
    File::Path::make_path($dir);
    open(my $fh, '>', "$dir/chat") or die "chat: $!";
    print {$fh} $J->encode($_)."\n" for @msgs;
    close($fh);
    return;
}

# the task id the master gave the helper: the marker in its task message
sub tid_of {
    my ($s) = @_;
    for my $m (reverse @{sent_to($s)}) {
        next unless defined $m->{text} and $m->{text} =~ m/\[helper task ([0-9a-f]{12})\]/;
        return $1;
    }
    return undef;
}

sub asked {
    my ($asker, $id, %req) = @_;
    helpers::from_worker($asker, {op => 'task', id => $id, %req});
    return;
}

sub answers { my ($asker) = @_; return grep {exists $_->{helper_result}} @{sent_to($asker)} }

# the helper's turn ends (the page's worker: busy and pending are its own counts): the task is over when nothing is left
sub end_turn { my ($s) = @_; $ui::worker{$s}{busy} = 0; $ui::worker{$s}{pending} = 0; helpers::check($s); return }

# the askers: their workers are in the table while their jobs run (a job keeps its worker, ai.pm and ui.pm)
$ui::worker{$_} = {fake => 1, busy => 0, pending => 0, jobs => 1, seen => time(), closing => 0} for qw(chat-a chat-b chat-root);
make_chat('chat-a', 'acct1/proj');
make_chat('chat-b', 'acct2/other');
make_chat('chat-root', 'acct1');       # the account's own directory is no project: its helpers are refused
%AGENTS = (
    acct1 => [
        {name => 'strix', online => 1, started => 1, tags => ['rocm', 'gfx1151']},
        {name => 'pi', online => 1, started => 2, tags => ['arm', 'pi-zero']},
        {name => 'pi-old', online => 0, started => 3, tags => ['pi-zero']},
    ],
    acct2 => [],
);
my $ID = 0;
sub next_id { return sprintf('%016x', ++$ID) }

# --- the machine's choice (pure) ------------------------------------------------------------------------------------
my @agents = @{$AGENTS{acct1}};
my ($p, $e);
($p) = helpers::choose_place('strix', \@agents, '', undef, 'builds');
is($p, 'strix', 'a named agent is used');
($p) = helpers::choose_place('STRI', \@agents, '', undef, 'builds');
is($p, 'strix', 'a unique prefix of at least 4 characters is a name');
($p) = helpers::choose_place('rocm', \@agents, '', undef, 'builds');
is($p, 'strix', 'a unique tag is a machine');
($p) = helpers::choose_place('this server', \@agents, 'strix', undef, 'builds');
is($p, '', '"this server" is the empty place, also from an agent\'s chat');
($p) = helpers::choose_place('here', \@agents, 'strix', undef, 'builds');
is($p, '', 'here is this server');
($p) = helpers::choose_place('none', [{name => 'strix', online => 1, tags => []}], '', undef, 'builds');
is($p, 'strix', 'none is not a machine: the one connected agent is chosen');
(my $np, $e) = helpers::choose_place('nowhere', \@agents, '', undef, 'builds');
ok(!defined $np, 'an unknown machine is refused');
like($e // '', qr/there is no machine 'nowhere'.*machines: this server; pi: connected/, 'the refusal lists the machines');
(undef, $e) = helpers::choose_place('pi-zero', \@agents, '', undef, 'builds');
like($e // '', qr/not unique/, 'an ambiguous tag or prefix is refused, with the names');
(undef, $e) = helpers::choose_place('pi-old', \@agents, '', undef, 'builds');
like($e // '', qr/not connected/, 'a named agent that is not connected is refused');
($p) = helpers::choose_place(undef, [{name => 'strix', online => 1, tags => []}], '', undef, 'builds');
is($p, 'strix', 'with one connected agent and no machine named, that agent');
($p) = helpers::choose_place(undef, [{name => 'strix', online => 1, tags => []}], 'strix', undef, 'builds');
is($p, '', 'a chat on the only agent runs its helper on this server');
($p) = helpers::choose_place(undef, [], '', undef, 'builds');
ok(!defined $p, 'no agent connected, a chat on this server: an error');
like($e // '', qr/ai\.pl --agent/, 'the error says how to start one');
($p) = helpers::choose_place(undef, [], 'strix', undef, 'builds');
is($p, '', 'no agent connected, a chat on an agent: this server');
(undef, $e) = helpers::choose_place(undef, \@agents, '', undef, 'builds');
like($e // '', qr/several machines.*pi.*strix/, 'several connected and none named: the error lists them');
($p) = helpers::choose_place(undef, \@agents, '', 'pi', 'builds');
is($p, 'pi', 'a helper keeps its own place when no machine is named');
(undef, $e) = helpers::choose_place(undef, \@agents, 'pi', 'pi', 'builds');
like($e // '', qr/runs at the place of this chat/, 'a helper at the chat\'s place needs the machine named');
($p) = helpers::choose_place('pi', \@agents, 'strix', 'pi', 'builds');
is($p, 'pi', 'a named machine for a helper at that machine is fine');
(undef, $e) = helpers::choose_place('strix', \@agents, '', 'pi', 'builds');
like($e // '', qr/runs on pi: use another name/, 'a helper on another machine is not moved: another name');

is(helpers::clean_name(' Builds Nightly '), 'builds-nightly', 'a name: lower case, spaces to dashes');
ok(!defined helpers::clean_name('../etc'), 'a name with a slash is refused');
ok(!defined helpers::clean_name('x' x 33), 'a name longer than 32 is refused');
ok(!defined helpers::clean_name(['x']), 'a name that is not a string is refused');
ok(!defined helpers::machine_word('/'), 'a slash is no machine');
ok(!defined helpers::machine_word('AUTO'), 'auto is no machine');

# --- the task: made, queued, started, the report -------------------------------------------------------------------
clear_sent();
asked('chat-a', next_id(), name => 'builds', machine => 'strix', task => 'Build the firmware in the checkout and report the result.');
my @res = answers('chat-a');
is(scalar @res, 0, 'a task answers nothing at once: the report comes as the job\'s result');
my ($hs) = grep {/\Ahelper-builds-[0-9a-f]{8}\z/} do {opendir(my $d, $ai::SESSIONS_DIR); readdir($d)};
ok(defined $hs, 'a helper session of the project is made, named helper-NAME-HEX');
my $rec = helpers::record($hs);
is($rec->{name}, 'builds', 'the helper file has the name');
is($rec->{place}, 'strix', 'the machine named is the helper\'s place');
ok(defined helpers::place_of($hs), 'the helper is found by its file');
is(helpers::place_of('chat-a'), undef, 'a chat is no helper');
my $tid = tid_of($hs);
ok(defined $tid, 'the helper got its task, with its task id');
is(last_sent($hs, 'helpers')->{helpers}, 0, 'the helper is told it is a helper (no helpers of its own) before its task');
is(helpers::running($hs), 1, 'the task runs');

# the helper answers: its last answer after the task is the report
write_chat($hs,
    {role => 'user', content => "[helper task $tid]\nBuild it."},
    {role => 'assistant', content => 'Building.'},
    {role => 'assistant', content => "Built: commit abc123, file out/fw.bin."},
);
end_turn($hs);
my @done = answers('chat-a');
is(scalar @done, 1, 'the report goes to the asking chat as the task\'s result');
like($done[0]{helper_result}{text} // '', qr/\Ahelper builds on strix:\nBuilt: commit abc123/, 'the report starts with the helper and its machine');
is(helpers::running($hs), 0, 'the task is over');
is(helpers::record($hs)->{tasks}[-1]{state}, 'done', 'the helper file keeps the task as done');
like(helpers::record($hs)->{tasks}[-1]{report}, qr/commit abc123/, 'and its report');

# the same helper a second time: its history is the same session, its task goes on
clear_sent();
asked('chat-a', next_id(), name => 'builds', task => 'Build it again.');
my $tid2 = tid_of($hs);
ok(defined $tid2 && $tid2 ne $tid, 'the second task has its own id in the same helper');
is(helpers::record($hs)->{tasks}[-1]{state}, 'running', 'the file has the second task running');

# a failure: the helper gives no answer
write_chat($hs, {role => 'user', content => "[helper task $tid]\nBuild it."}, {role => 'assistant', content => "Built: commit abc123."},
    {role => 'user', content => "[helper task $tid2]\nBuild it again."});
helpers::note_failed($hs, 'the model timed out');
end_turn($hs);
my @errs = grep {defined $_->{helper_result}{error}} @{sent_to('chat-a')};
is(scalar @errs, 1, 'a task with no answer fails: the asking chat gets the error');
like($errs[-1]{helper_result}{error} // '', qr/timed out/, 'the error is the helper\'s last failure');
is(helpers::record($hs)->{tasks}[-1]{state}, 'failed', 'the file says failed');

# --- the queue: one at a time, at most 10 waiting -------------------------------------------------------------------
clear_sent();
$ui::worker{$hs}{busy} = 0;
asked('chat-a', next_id(), name => 'builds', task => 'first');
my $first = tid_of($hs);
asked('chat-a', next_id(), name => 'builds', task => 'second');
is(scalar(grep {defined $_->{text} and $_->{text} =~ /second/} map {$_->[1]} @SENT), 0, 'a second task waits while the first runs');
for my $i (3 .. 12) { asked('chat-a', next_id(), name => 'builds', task => "task $i") }
my @refused = grep {defined $_->{helper_result}{error} and $_->{helper_result}{error} =~ /tasks waiting/} @{sent_to('chat-a')};
is(scalar @refused, 1, 'the eleventh waiting task is refused: ten wait at most');
write_chat($hs, {role => 'user', content => "[helper task $first]\nfirst"}, {role => 'assistant', content => 'first done'});
end_turn($hs);
ok((grep {defined $_->{text} and $_->{text} =~ /second/} map {$_->[1]} @SENT) == 1, 'the next task starts when the first ends');

# the helper's worker goes away: the running and waiting tasks fail with the reason
clear_sent();
helpers::worker_gone($hs, 'the agent strix is not connected');
my @gone = grep {defined $_->{helper_result}{error}} @{sent_to('chat-a')};
ok(scalar(@gone) >= 1, 'a worker that goes away fails its running task');
like($gone[0]{helper_result}{error} // '', qr/give the task again to go on/, 'the reason says the history is kept and what to do');
is(scalar(keys %helpers::QUEUE), 0, 'nothing is left waiting');
is(helpers::running($hs), 0, 'nothing runs');

# --- cancels ---------------------------------------------------------------------------------------------------------
$ui::worker{$hs} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
clear_sent();
my $cid = next_id();
asked('chat-a', $cid, name => 'builds', task => 'a long one');
my $ctid = tid_of($hs);
$ui::worker{$hs}{busy} = 1;
helpers::from_worker('chat-a', {op => 'cancel', id => $cid});
ok((grep {exists $_->{abort}} map {$_->[1]} grep {$_->[0] eq $hs} @SENT) >= 1, 'a running task is stopped: the helper gets abort');
is(helpers::running($hs), 1, 'the running task waits for the turn to end before it is over');
end_turn($hs);
is(helpers::running($hs), 0, 'once the turn has ended the task is cancelled');
is(helpers::record($hs)->{tasks}[-1]{state}, 'cancelled', 'and the file says cancelled');

# --- progress: a line at most every 2 seconds, clipped ---------------------------------------------------------------
clear_sent();
my $pid = next_id();
asked('chat-a', $pid, name => 'builds', task => 'progress');
my $ptid = tid_of($hs);
$ui::worker{$hs}{busy} = 1;
helpers::progress($hs, {text => "bash: make " . ("x" x 200) . "\nmore"});
helpers::progress($hs, {text => 'second line at once'});
my @prog = grep {exists $_->{helper_progress}} @{sent_to('chat-a')};
is(scalar @prog, 1, 'two progress lines at once: one is sent');
ok(length($prog[0]{helper_progress}{text}) <= 120, 'the line is clipped to 120 characters');
write_chat($hs, {role => 'user', content => "[helper task $ptid]\nprogress"}, {role => 'assistant', content => 'ok'});
end_turn($hs);

# --- the events a worker may not send ---------------------------------------------------------------------------------
clear_sent();
helpers::from_worker('chat-b', {op => 'task', id => next_id(), name => 'x', task => 'no agent here'});
my @no = grep {defined $_->{helper_result}{error}} @{sent_to('chat-b')};
is(scalar @no, 1, 'a project of another account gets its own agents only');
like($no[0]{helper_result}{error} // '', qr/no machine|agent|machines/, 'and a machine it does not have is refused');
clear_sent();
helpers::from_worker('chat-a', {op => 'task', id => 'nothex', name => 'x', task => 'bad id'});
is(scalar @{sent_to('chat-a')}, 0, 'an id that is not hex is dropped: it cannot be answered');
clear_sent();
asked('chat-a', next_id(), name => 'x' x 40, task => 'too long a name');
like(sent_to('chat-a')->[0]{helper_result}{error} // '', qr/name is needed/, 'a bad name is refused');
asked('chat-a', next_id(), name => 'builds', task => ' ');
like(sent_to('chat-a')->[-1]{helper_result}{error} // '', qr/task is empty/, 'an empty task is refused');
asked('chat-a', next_id(), name => 'builds', task => 'x' x (64 * 1024 + 1));
like(sent_to('chat-a')->[-1]{helper_result}{error} // '', qr/longer than 64 KB/, 'a task over 64 KB is refused');
asked('chat-a', next_id(), name => ['builds'], task => 'a list is not a name');
like(sent_to('chat-a')->[-1]{helper_result}{error} // '', qr/name is needed/, 'a name that is a list is refused');
clear_sent();
helpers::from_worker('chat-root', {op => 'task', id => next_id(), name => 'x', task => 'no project'});
like(sent_to('chat-root')->[0]{helper_result}{error} // '', qr/projects of an account/, 'a chat that is in no project of an account has no helpers');
clear_sent();
asked($hs, next_id(), name => 'builds', task => 'from a helper');
like(sent_to($hs)->[0]{helper_result}{error} // '', qr/starts no helper/, 'a helper starts no helper');
ok(!grep({exists $_->{helpers} and $_->{helpers}} @{sent_to($hs)}), 'and a helper is never told it may use helpers');
clear_sent();
helpers::from_worker('chat-a', {op => 'nonsense', id => next_id()});
like(sent_to('chat-a')->[0]{helper_result}{error} // '', qr/not known/, 'an unknown op is refused');

# the list: the machines and the project's helpers, with a name the last tasks and a search of the history
clear_sent();
helpers::from_worker('chat-a', {op => 'list', id => next_id()});
my $list = sent_to('chat-a')->[-1]{helper_result}{text} // '';
like($list, qr/strix: connected/, 'the list names the connected agents');
like($list, qr/builds: on strix, idle/, 'and the helpers of the project');
like($list, qr/flash: flash the board \[arguments: port \(string\)\]/, 'and the typed tools of an agent that has some');
unlike($list, qr/agent bare/, 'an agent without typed tools is not in that part');
like($list, qr/call helper now/, 'and says what to do next');
clear_sent();
{
    local $BROKER_FAILS = 1;
    helpers::from_worker('chat-a', {op => 'list', id => next_id()});
    my $l = sent_to('chat-a')->[-1]{helper_result}{text} // '';
    like($l, qr/strix: connected/, 'a broker that does not tell the typed tools: the list still comes');
    unlike($l, qr/remote_call/, 'without that part');
}
clear_sent();
helpers::from_worker('chat-a', {op => 'list', id => next_id(), name => 'builds', search => 'progress'});
like(sent_to('chat-a')->[-1]{helper_result}{text} // '', qr/user: progress/, 'a search finds the lines of the history');
clear_sent();
helpers::from_worker('chat-a', {op => 'list', id => next_id(), name => 'nobody'});
like(sent_to('chat-a')->[-1]{helper_result}{error} // '', qr/no helper 'nobody'/, 'an unknown name is refused');
clear_sent();
helpers::from_worker('chat-b', {op => 'list', id => next_id(), name => 'builds'});
like(sent_to('chat-b')->[-1]{helper_result}{error} // '', qr/no helper 'builds'/, 'another account\'s project does not see the helper');

# --- the hello: what a worker is told first -----------------------------------------------------------------------
clear_sent();
helpers::hello('chat-a');
is(sent_to('chat-a')->[0]{helpers}, 1, 'a project of an account may use helpers');
is(sent_to('chat-a')->[0]{place}, '', 'and is told it runs on this server');
is(ref sent_to('chat-a')->[0]{services}, 'ARRAY', 'and what this server can do');
{
    no warnings 'redefine';
    local *ui::_agent_of_project = sub { 'strix' };
    local *tools::available = sub { $_[0] eq 'generate_image' or $_[0] eq 'search' };
    clear_sent();
    helpers::hello('chat-a');
    my ($m) = grep {exists $_->{helpers}} @{sent_to('chat-a')};
    is($m->{place}, 'strix', 'a chat on an agent is told its place');
    is_deeply($m->{services}, ['pictures', 'web search'], 'the services are the ones whose tools this server has');
}
{
    my $d = sub { $tools::TOOLS->{helper}{description} };
    tools::helper_place('strix', ['pictures', "bad\nline", ['x'], undef]);
    like($d->(), qr/only the machine "this server" has the services for: pictures\./, 'on an agent the helper tool names the services of this server, and only clean words');
    tools::helper_place('', ['pictures']);
    is($d->(), $tools::HELPER_TEXT, 'on this server the text is the plain one');
    tools::helper_place('strix', []);
    is($d->(), $tools::HELPER_TEXT, 'and with no services too');
    tools::helper_place('strix', 'x');
    is($d->(), $tools::HELPER_TEXT, 'a list of the wrong type is no list');
    no warnings 'redefine';
    local *tools::_remote_available = sub { 1 };
    local $ai::HELPERS = 0;
    ok(tools::available('remote_list'), 'remote_list is offered without the helpers');
    $ai::HELPERS = 1;
    ok(!tools::available('remote_list'), 'with the helpers it is not: helpers shows the machines and their tools');
    ok(tools::available('remote_call'), 'and remote_call stays');
}
helpers::hello($hs);
is_deeply(sent_to($hs)->[-1], {helpers => 0, is_helper => 'builds'}, 'a helper\'s worker is told its name, with no helpers');

# --- the time limit ---------------------------------------------------------------------------------------------------
{
    local $ENV{AI_HELPER_TIMEOUT} = 1;
    local $::ORIG_ENV{AI_HELPER_TIMEOUT} = 1;
    clear_sent();
    $ui::worker{$hs}{busy} = 1;
    asked('chat-a', next_id(), name => 'builds', task => 'a task that runs too long');
    my $t0 = time;
    my $over;
    loop::timer(2, sub { $over = 1 });
    loop::run(sub { $over });
    my @late = grep {defined $_->{helper_result}{error} and $_->{helper_result}{error} =~ /longer than 1 seconds/} @{sent_to('chat-a')};
    is(scalar @late, 1, 'a task past AI_HELPER_TIMEOUT is stopped and fails');
    ok(grep({exists $_->{abort}} map {$_->[1]} grep {$_->[0] eq $hs} @SENT), 'the helper is told to stop');
    $ui::worker{$hs}{busy} = 0;
}

# --- the worker's side (ai.pm, package tools) with the master in this process ---------------------------------------
{
    no warnings 'redefine';
    local *ui::publish = sub {
        my ($type, $data) = @_;
        helpers::from_worker('chat-a', $data) if $type eq 'helper';
        return;
    };
    local $FEED = 1;
    {
        local $ai::HELPERS = 1;
        local $ai::IS_HELPER = '';
        ok($tools::TOOLS->{helper} && tools::available('helper'), 'the helper tool is there for a chat of an account');
        ok(tools::available('helpers'), 'and the helpers tool');
    }
    {
        local $ai::HELPERS = 1;
        local $ai::IS_HELPER = 'builds';
        ok(!tools::available('helper'), 'a helper\'s own chat has no helper tool');
    }
    {
        local $ai::HELPERS = 0;
        ok(!tools::available('helper'), 'a chat of no account\'s project has none');
    }
    my $bad = eval {tools::helper_3e8a(['Bad/Name', 'x', ''])};
    like($@, qr/name is needed/, 'the worker checks the name too');
    my $job = tools::helper_3e8a(['builds', 'Build it on strix again.', 'strix']);
    isa_ok($job, 'tools::job', 'the helper tool is a job');
    my $got;
    $job->{start}->(sub { $got = $_[0] }, sub { });
    my $hs2 = helpers::find('acct1/proj', 'builds');
    ok(defined $hs2 && $hs2 eq $hs, 'the same helper is used by name (its history is kept)');
    my $tid2 = tid_of($hs);
    write_chat($hs,
        {role => 'user', content => "[helper task $tid2]\nBuild it on strix again."},
        {role => 'assistant', content => 'Rebuilt: ok, commit def456.'});
    end_turn($hs);
    is(ref $got, 'HASH', 'the report is the job\'s result, through the asking worker');
    my $text = eval {$job->{finish}->($got)};
    like($text // '', qr/Rebuilt: ok, commit def456/, 'the job\'s text is the report');
    my $list = tools::helpers_c41d(['', '']);
    like($list, qr/machines:.*helpers of this project:.*builds:/s, 'the helpers tool answers at once with the list');
    my $one = tools::helpers_c41d(['builds', '']);
    like($one, qr/helper builds on strix, its last tasks/, 'the helpers tool with a name gives its tasks');
    like(eval {tools::helpers_c41d(['Bad Name/', ''])} // $@, qr/name is needed/, 'a bad name is refused by the worker');
}

# the worker's first messages (worker.pm): what its session is
{
    require worker;
    worker::_message({is_helper => 'builds', helpers => 0});
    is($ai::IS_HELPER, 'builds', 'a helper\'s worker knows its name');
    is($ai::HELPERS, 0, 'and has no helpers');
    worker::_message({helpers => 1});
    is($ai::HELPERS, 1, 'a chat of an account\'s project has helpers');
    $ai::IS_HELPER = '';
    worker::_message({helpers => 0});
    is($ai::HELPERS, 0, 'the helpers are off again when the master says so');
}

# --- the fixes after the first build (B1-B5) ---------------------------------------------------------------------------
# B1: a cancelled running task whose worker goes away is over as cancelled (not failed)
$ui::worker{$hs} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
clear_sent();
my $b1 = next_id();
asked('chat-a', $b1, name => 'builds', task => 'cancelled then gone');
$ui::worker{$hs}{busy} = 1;
helpers::from_worker('chat-a', {op => 'cancel', id => $b1});
helpers::worker_gone($hs, 'the agent strix is not connected');
is(helpers::record($hs)->{tasks}[-1]{state}, 'cancelled', 'B1: a cancelled running task whose worker goes away is cancelled');
$ui::worker{$hs}{busy} = 0;

# B2: a task the file says queued or running, with no live entry (a restart), shows as interrupted and is marked at the
# helper's next task
{
    my $file = helpers::record($hs);
    push @{$file->{tasks}}, {tid => 'ghost00000000', id => 'ghost', task => 'from before the restart', at => time(),
        state => 'running', machine => 'strix'};
    helpers::_save($hs, $file);
    my ($listed) = helpers::_list('chat-a', next_id(), {name => 'builds'});
    my $text = join("\n", map {defined $_ ? $_ : ''} ($listed // ''), helpers::_history_of($hs));
    like($text, qr/interrupted/, 'B2: a task cut off by a restart is shown as interrupted');
    is(helpers::_shown_state($hs, {tid => 'ghost00000000', state => 'running'}), 'interrupted', 'B2: _shown_state says so');
    clear_sent();
    asked('chat-a', next_id(), name => 'builds', task => 'after the restart');
    is(helpers::record($hs)->{tasks}[-2]{state}, 'interrupted', 'B2: the file marks it at the next task');
    end_turn($hs);
}

# B3: a cancel before the turn started: the abort is sent again when the turn starts
$ui::worker{$hs}{busy} = 1;
clear_sent();
my $b3 = next_id();
asked('chat-a', $b3, name => 'builds', task => 'cancelled before the turn');
helpers::from_worker('chat-a', {op => 'cancel', id => $b3});
clear_sent();
helpers::turn_started($hs);
ok((grep {exists $_->{abort}} map {$_->[1]} grep {$_->[0] eq $hs} @SENT) >= 1, 'B3: a turn that starts after a cancel is aborted again');
end_turn($hs);
is(helpers::running($hs), 0, 'B3: and the task is over');

# B4: a failure while the helper's worker is started at once keeps its reason
{
    no warnings 'redefine';
    local *ui::_worker_for = sub {
        helpers::worker_gone($_[0], 'the agent early is not connected');
        return undef;
    };
    clear_sent();
    asked('chat-a', next_id(), name => 'early', task => 'never starts', machine => 'strix');
    my ($err) = map {$_->{helper_result}{error}} grep {defined $_->{helper_result}{error}} @{sent_to('chat-a')};
    like($err // '', qr/the agent early is not connected/, 'B4: a failure at once keeps its reason');
    unlike($err // '', qr/cannot be started/, 'B4: and the generic message does not replace it');
}

# B5: a long report: the chat gets at most 24 KB, cut in the middle with a line naming helpers NAME; the file keeps 64 KB
{
    my $cut = helpers::_cut_report('a' x 30000 . 'Z' x 30000, 'builds');
    ok(length($cut) <= 24 * 1024 + 200, 'B5: the chat gets at most 24 KB of a report');
    like($cut, qr/helpers builds/, 'B5: the cut line names helpers NAME');
    like($cut, qr/\A a+ \n\[\.\.\. /x, 'B5: the head of the report is kept');
    like($cut, qr/Z\z/, 'B5: and the tail');
    $ui::worker{$hs} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
    clear_sent();
    asked('chat-a', next_id(), name => 'builds', task => 'a big one');
    my $btid = tid_of($hs);
    write_chat($hs, {role => 'user', content => "[helper task $btid]\na big one"}, {role => 'assistant', content => 'x' x 70000});
    end_turn($hs);
    my ($ans) = map {$_->{helper_result}{text}} grep {defined $_->{helper_result}{text}} @{sent_to('chat-a')};
    ok(defined $ans && length($ans) <= 24 * 1024 + 300, 'B5: the report the chat gets is bounded');
    my $kept = helpers::record($hs)->{tasks}[-1]{report} // '';
    ok(length($kept) <= 64 * 1024, 'B5: the file keeps at most 64 KB of the report');
}


# the bound project (an agent's checkout): with no machine named, the one connected agent whose project
# is this chat's project is chosen before the "several connected" error
{
    my @bound = ({name => 'strix', online => 1, tags => ['arduino'], project => 'alpha'},
                 {name => 'pi', online => 1, tags => ['zigbee'], project => 'beta'});
    my ($p, $e) = helpers::choose_place(undef, \@bound, '', undef, 'builds', 'alpha');
    is($p, 'strix', "two connected, one with this project's checkout: that one");
    ($p, $e) = helpers::choose_place(undef, \@bound, '', undef, 'builds', 'gamma');
    like($e // '', qr/several machines are connected/, "no checkout of this project: the several error");
    my @off = ({name => 'strix', online => 0, tags => [], project => 'alpha'},
               {name => 'pi', online => 1, tags => [], project => 'beta'});
    ($p, $e) = helpers::choose_place(undef, \@off, '', undef, 'builds', 'alpha');
    is($p, 'pi', "an offline agent with the checkout is not chosen (the one connected one is)");
    my @two = ({name => 'a', online => 1, tags => [], project => 'alpha'},
               {name => 'b', online => 1, tags => [], project => 'alpha'},
               {name => 'c', online => 1, tags => [], project => 'beta'});
    ($p, $e) = helpers::choose_place(undef, \@two, '', undef, 'builds', 'alpha');
    like($e // '', qr/several machines are connected/, "two checkouts of the project: still several");
    my $text = helpers::machines_text(\@bound, 'alpha');
    like($text, qr/strix: connected, tags: arduino, has the checkout of alpha/, "the machines text says which has the checkout");
    unlike($text, qr/pi: connected[^\n]*checkout/, "and not the others");
}

# --- the machines' about (stage 2): the short form, a GPU or a program names the machine, the machines text ----------
{
    my $strix = {name => 'strix', online => 1, tags => ['regular'], project => 'alpha', about => {gpu => ['gfx1151'],
        cores => 32, memory_gb => 125, os => 'Debian GNU/Linux 13 (trixie)', programs => ['gcc', 'cmake', 'hipcc', 'python3']}};
    my $pi = {name => 'pi', online => 1, tags => ['arm'], about => {programs => ['gcc', 'nrfutil'], cores => 4}};
    my $off = {name => 'old', online => 0, tags => [], about => {gpu => ['gfx90a']}};
    is(helpers::_short($strix, 'alpha'),
        'connected, gfx1151, 32 cores, 125 GB, Debian 13, has gcc cmake hipcc python3, tags: regular, has the checkout of alpha',
        'the short form of an agent: GPU, cores, memory, OS, programs, tags and the checkout');
    is(helpers::_short($pi, 'alpha'), 'connected, 4 cores, has gcc nrfutil, tags: arm', 'a short form without a GPU or a checkout');
    is(helpers::_short({name => 'bare', online => 0, tags => []}, ''), 'not connected', 'an agent with no about is only its state');
    is(helpers::machine_lines([$strix, $pi, $off], 'alpha')->[1],
        'strix (gfx1151, 32 cores; gcc cmake hipcc python3; has the checkout of this project)',
        'the machine line for the helper tool: connected machines only, the checkout named as this project');
    is_deeply(helpers::machine_lines([$off], 'alpha'), [], 'no machine line for a machine not connected');
    is(helpers::machine_lines([{name => 'bare', online => 1}], '')->[0], 'bare', 'a connected machine with no about is its name');
    like(helpers::machines_hint([$strix, $pi]), qr/\Amachines: this server; pi: connected, 4 cores/, 'the machine list of a refusal has the short form');
    like(helpers::machines_text([$strix], 'alpha'), qr/^strix: connected, gfx1151, 32 cores.*checkout of alpha$/m, 'the machines text of helpers shows the short form');

    my @two = ($strix, $pi);
    my ($p) = helpers::choose_place('gfx1151', \@two, '', undef, 'builds');
    is($p, 'strix', 'a GPU word names the one connected agent that has it');
    ($p) = helpers::choose_place('hipcc', \@two, '', undef, 'builds');
    is($p, 'strix', 'a program name names the one connected agent that has it');
    my (undef, $e) = helpers::choose_place('gfx90a', [$off, $pi], '', undef, 'builds');
    like($e // '', qr/there is no machine 'gfx90a'/, 'a GPU word of a machine not connected does not name it');
    my $pi2 = {name => 'pi2', online => 1, tags => [], about => {programs => ['gcc']}};
    (undef, $e) = helpers::choose_place('gcc', [$pi, $pi2], '', undef, 'builds');
    like($e // '', qr/the machine 'gcc' is not unique \(it has it: pi, pi2\)/, 'a program of two connected agents is refused with both names');
    ($p) = helpers::choose_place('pi', [$pi, $pi2], '', undef, 'builds');
    is($p, 'pi', 'a name still wins over a program word');
}
{
    my $strix = {name => 'strix', online => 1, tags => [], project => 'alpha', about => {gpu => ['gfx1151'], cores => 32}};
    my $pi = {name => 'pi', online => 1, tags => [], about => {programs => ['gcc']}};
    local $AGENTS{acct1} = [$strix, $pi];
    helpers::hello('chat-a');
    my ($ml) = grep {exists $_->{machines}} @{sent_to('chat-a')};
    ok($ml, 'a chat worker is sent the machines once, after its first message');
    is_deeply($ml->{machines}, ['pi (gcc)', 'strix (gfx1151, 32 cores)'], 'its machine lines, by name');
}
{
    my $many = [map {"m$_ (gfx1151, 4 cores)"} 1 .. 8];
    tools::helper_place('strix', ['pictures'], undef);
    tools::helper_machines($many);
    my $d = $tools::TOOLS->{helper}{description};
    my @names = $d =~ m/m(\d) \(gfx1151/g;
    is(scalar @names, 5, 'the helper tool names five machines at most');
    my ($list) = $d =~ m/connected now: (.*?)\. When the user/;
    ok(defined $list && length($list) <= 720, 'and at most 720 characters of them');
    like($d, qr/When the user says "the agent" they mean such a machine, not you/, 'the tool says what "the agent" means');
    tools::helper_machines(['pi (gcc)', "bad\"line", 'x' x 300, 'strix (gfx1151)']);
    $d = $tools::TOOLS->{helper}{description};
    like($d, qr/connected now: pi \(gcc\); strix \(gfx1151\)\./, 'a line with other characters is left out, the others kept');
    unlike($d, qr/bad/, 'the refused line does not reach the tool text');
    tools::helper_machines([]);
    unlike($tools::TOOLS->{helper}{description}, qr/connected now/, 'no machines: no sentence about them');
    tools::helper_machines('x');
    unlike($tools::TOOLS->{helper}{description}, qr/connected now/, 'a machines message that is not a list: no sentence');
    tools::helper_place('', [], undef);
}

# --- the files of a task (stage 3, helper_files.pm): a file the chat names is checked before the helper starts; on the same
# place it is used as it is; the report's Files line brings it back as "Files here"
{
    my $root = "$ROOT/acct1/proj";
    File::Path::make_path("$root/docs");
    open(my $fh, '>', "$root/docs/spec.txt") or die "cannot write the spec: $!\n";
    print {$fh} "the spec\n";
    close($fh) or die "cannot close the spec: $!\n";
    clear_sent();
    my $id = next_id();
    asked('chat-a', $id, name => 'local', task => 'read the spec', machine => 'this server', files => 'docs/missing.pdf');
    my ($e) = map {$_->{helper_result}{error}} grep {exists $_->{helper_result}} @{sent_to('chat-a')};
    like($e // '', qr{file docs/missing\.pdf cannot be sent: }, 'a file the chat does not have fails the call before the helper starts');
    ok(!defined helpers::find('acct1/proj', 'local') || !grep({exists $_->{text}} @{sent_to(helpers::find('acct1/proj', 'local'))}),
        'and no turn was started for it');

    clear_sent();
    $id = next_id();
    asked('chat-a', $id, name => 'local', task => 'read the spec', machine => 'this server', files => 'docs/spec.txt');
    my $hs = helpers::find('acct1/proj', 'local');
    my $tid = tid_of($hs);
    my ($text) = map {$_->{text}} grep {exists $_->{text}} @{sent_to($hs)};
    like($text // '', qr{Files for this task: docs/spec\.txt\.}, 'the task names its files (on the same place: as they are)');
    like($text // '', qr{end the report with a line `Files: path, path`}, 'and says how to give files back');
    write_chat($hs, {role => 'user', content => "[helper task $tid]\nread the spec"},
        {role => 'assistant', content => "The spec says hello.\nFiles: docs/spec.txt"});
    clear_sent();
    end_turn($hs);
    my ($res) = map {$_->{helper_result}{text}} grep {exists $_->{helper_result}} @{sent_to('chat-a')};
    like($res // '', qr{Files here: docs/spec\.txt \(1 KB\)}, 'the report ends with the files it names, here');
    like($res // '', qr/The spec says hello/, 'and it keeps the report');
}

done_testing;
