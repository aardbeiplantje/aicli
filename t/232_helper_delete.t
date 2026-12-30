#!/usr/bin/perl
# The delete of a helper (ui.pm _delete_helper, helpers::deleted, POST /helper/delete, /session/delete of a helper) and the offline
# marks of the helpers' row, with stand-ins and no broker: idle, running and waiting helpers, local and remote; an agent that is
# offline; a connection still being made; a broker that does not answer; the asking chat told once; the page on the helper's chat, or
# a new session when there is none; a busy local worker that ignores its abort and is killed after the limit; no write into the
# directory after its removal; the routes; a list with online, running, foreign and unknown names; the offline list beyond the row.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..";
use File::Temp ();
use File::Path ();
use JSON::XS ();
use Time::HiRes ();

my $TMP = File::Temp::tempdir('helper_delete_XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
my $ROOT = "$TMP/root";
my $J = JSON::XS->new->canonical(1)->utf8;

$ENV{AI_HELPER_TIMEOUT} = 7200;
$ai::AI_SESSION = '';
require ai;
require ui;   # loads helpers.pm

$ai::ROOT = $ROOT;
$ai::SESSIONS_DIR = "$TMP/sessions";
$ai::BASE_DIR = "$TMP/state";
File::Path::make_path($ai::SESSIONS_DIR, "$ai::BASE_DIR", "$ROOT/acct1/proj", "$ROOT/acct2/other", "$ROOT/acct3/empty");

# --- stand-ins ---------------------------------------------------------------------------------------------------------
our @SENT;      # [session, message]
our @TIMERS;    # [delay, callback]
our @HOSTCB;    # the callbacks of _host_for (a connection being made)
our @NEW;       # the new sessions _activate made
our $SILENT = 0; # 1: the broker never answers
our $TEST_ACCT;  # the account of the routes' requests
{
    no warnings 'redefine';
    *ui::_send_to = sub { push @SENT, [$_[0], $_[1]]; return 1 };
    *ui::_worker_for = sub {
        my ($name) = @_;
        return $ui::worker{$name} if $ui::worker{$name};
        $ui::worker{$name} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
        helpers::hello($name);
        return $ui::worker{$name};
    };
    *ui::broker_configured = sub { 1 };
    *ui::_broker_ask = sub {
        my ($req, $cb) = @_;
        return if $SILENT;
        return $ui::BROKER_ASK_ANSWER->($req, $cb) if $ui::BROKER_ASK_ANSWER;
        $cb->({ok => 1, agents => []});
    };
    *ui::publish = sub { return };
    *ui::publish_each = sub { return };
    *loop::timer = sub { push @TIMERS, [$_[0], $_[1]]; return [@_] };
    *loop::unwatch = sub { return };
    *ui::_host_for = sub { my ($account, $cb) = @_; push @HOSTCB, $cb; return };
    *ui::_activate = sub {
        my ($name, %o) = @_;
        if ($o{new}) { $name = 'session-new-'.scalar(@NEW); push @NEW, $o{project} // '' }
        $ui::active = $name;
        return 1;
    };
    *ai::init_session = sub {
        my ($s) = @_;
        File::Path::make_path("$ai::SESSIONS_DIR/$s");
        open(my $fh, '>', "$ai::SESSIONS_DIR/$s/chat") or die "chat: $!";
        close($fh);
        return;
    };
    *ai::in_project = sub { my ($dir, $code) = @_; return $code->() };
    *ui::_account = sub { return $TEST_ACCT };   # the login's account of the request (undef: the local operator)
    *ui::_respond = sub { my ($cn, $code, $type, $body) = @_; push @{$cn->{out}}, [$code, $body]; $cn->{handled} = 1; return };
}

sub sent_to { my ($name) = @_; return [map {$_->[1]} grep {$_->[0] eq $name} @SENT] }
sub answers_of { my ($asker, $id) = @_; return [grep {exists $_->{helper_result} and $_->{helper_result}{id} eq $id} @{sent_to($asker)}] }

# runs the 0.2 s timers that are waiting, $n rounds (a timer that is set again runs in the next round)
sub ticks {
    my ($n) = @_;
    for (1 .. $n) {
        my @run = grep {$_->[0] == 0.2} @TIMERS;
        @TIMERS = grep {$_->[0] != 0.2} @TIMERS;
        $_->[1]->() for @run;
    }
    return;
}

sub make_chat {
    my ($s, $rel) = @_;
    File::Path::make_path("$ai::SESSIONS_DIR/$s");
    open(my $fh, '>', "$ai::SESSIONS_DIR/$s/cwd") or die "cwd: $!";
    print {$fh} "$ROOT/$rel\n";
    close($fh);
    write_chat($s, {role => 'user', content => 'hello'}, {role => 'assistant', content => 'hi'});
    return $s;
}

sub write_chat {
    my ($s, @msgs) = @_;
    File::Path::make_path("$ai::SESSIONS_DIR/$s");
    open(my $fh, '>', "$ai::SESSIONS_DIR/$s/chat") or die "chat: $!";
    print {$fh} $J->encode($_)."\n" for @msgs;
    close($fh);
    return;
}

# a helper's session as _make leaves it (its file and its project)
sub make_helper {
    my ($s, $rec, $rel) = @_;
    File::Path::make_path("$ai::SESSIONS_DIR/$s");
    open(my $cf, '>', "$ai::SESSIONS_DIR/$s/cwd") or die "cwd: $!";
    print {$cf} "$ROOT/$rel\n";
    close($cf);
    write_chat($s);
    open(my $hf, '>', "$ai::SESSIONS_DIR/$s/helper") or die "helper: $!";
    print {$hf} $J->encode({made => time(), tasks => [], %$rec});
    close($hf);
    return $s;
}

my $ID = 0;
sub next_id { return sprintf('%016x', ++$ID) }
sub ask { my ($asker, $id, %req) = @_; helpers::from_worker($asker, {op => 'task', id => $id, %req}); return }
sub gone { my ($s) = @_; return !-d "$ai::SESSIONS_DIR/$s" }

make_chat('chat-a', 'acct1/proj');
make_chat('chat-b', 'acct2/other');
$ui::worker{$_} = {fake => 1, busy => 0, pending => 0, jobs => 1, seen => time(), closing => 0} for qw(chat-a chat-b);

# --- 1. an idle local helper: its worker ends, then its directory goes ------------------------------------------------
make_helper('idle-1', {name => 'idle', place => '', parent => 'chat-a'}, 'acct1/proj');
$ui::worker{'idle-1'} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
is(ui::_delete_helper('idle-1'), undef, 'an idle local helper is deleted');
ok(!gone('idle-1'), 'its directory stays while its worker has not ended');
ok($ui::worker{'idle-1'}{closing}, 'its worker is asked to end');
ticks(2);
ok(!gone('idle-1'), 'still there after the timer ran while the worker is alive');
ui::_worker_gone('idle-1', 'the test ends the worker');
ticks(1);
ok(gone('idle-1'), 'the directory goes when the worker is gone');
ok(!exists $helpers::DELETING{'idle-1'}, 'the deleting mark goes with the directory');

# --- 2. a running local helper: the asking chat gets the failure once; the worker is aborted -------------------------
make_helper('run-2', {name => 'running', place => '', parent => 'chat-a'}, 'acct1/proj');
my $id_run = next_id();
ask('chat-a', $id_run, name => 'running', task => 'the long task', machine => 'this server');
my $tid_run = $helpers::RUN{'run-2'}{tid};
ok(defined $tid_run, 'a task runs on the helper');
$ui::worker{'run-2'}{busy} = 1;
is(ui::_delete_helper('run-2'), undef, 'a running helper is deleted');
my $got = answers_of('chat-a', $id_run);
is(scalar(@$got), 1, 'the asking chat gets one answer for the task');
like($got->[0]{helper_result}{error}, qr/deleted by the user on the page/, 'the answer says the helper was deleted');
ok((grep {$_->[1]{abort}} grep {$_->[0] eq 'run-2'} @SENT), 'the running turn is aborted');
ok(!exists $helpers::RUN{'run-2'}, 'the running task is no longer in the master');
ok(!gone('run-2'), 'the directory stays while the busy worker runs');
ui::_worker_gone('run-2', 'ended');
ticks(1);
ok(gone('run-2'), 'then the directory goes');
is(scalar(@{answers_of('chat-a', $id_run)}), 1, 'and the chat still got one answer');

# --- 3. a waiting helper: its running and waiting tasks end, nothing starts -----------------------------------------
make_helper('wait-3', {name => 'waiting', place => '', parent => 'chat-a'}, 'acct1/proj');
$ui::worker{'wait-3'} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
my ($id_w1, $id_w2) = (next_id(), next_id());
ask('chat-a', $id_w1, name => 'waiting', task => 'first', machine => 'this server');
ask('chat-a', $id_w2, name => 'waiting', task => 'second', machine => 'this server');
ok(scalar(@{$helpers::QUEUE{'wait-3'} // []}) == 1 || $helpers::RUN{'wait-3'}, 'a second task waits');
is(ui::_delete_helper('wait-3'), undef, 'the waiting helper is deleted');
is(scalar(@{answers_of('chat-a', $id_w2)}), 1, 'the waiting task gets its failure once');
is(scalar(@{answers_of('chat-a', $id_w1)}), 1, 'the running task gets its failure once');
ok(!$helpers::QUEUE{'wait-3'}, 'the queue is empty: no next task starts');
ui::_worker_gone('wait-3', 'ended'); ticks(1);
ok(!$helpers::DELETING{'wait-3'} && gone('wait-3'), 'the waiting helper is gone');

# --- 4. a remote helper: its worker entry goes at once; nothing asks the agent or the broker -----------------------
make_helper('rem-4', {name => 'remote', place => 'strix', parent => 'chat-a'}, 'acct1/proj');
my $rw = ui::_remote_worker_for('rem-4', 'acct1/proj', 'strix');
ok($rw && $rw->{remote} eq 'strix', 'a remote worker is made');
ok(!$rw->{fh}, 'its connection is still being made (no socket yet)');
is(scalar(@HOSTCB), 1, 'its connection waits for the host');
my $id_r = next_id();
ask('chat-a', $id_r, name => 'remote', task => 'remote work', machine => 'strix');
is(ui::_delete_helper('rem-4'), undef, 'a helper whose connection is being made is deleted');
ok(!exists $ui::worker{'rem-4'}, 'its worker entry goes at once');
ok(gone('rem-4'), 'its directory goes at once (no local process)');
$_->() for @HOSTCB;   # the host answers now: the connection finds no worker and does nothing
ok(!exists $ui::worker{'rem-4'}, 'the connection does not bring the worker back');
is(scalar(@{answers_of('chat-a', $id_r)}), 1, 'the remote task gets its failure once');

# a remote helper with a live socket, its agent offline and the broker silent: the delete still works at once
make_helper('rem-5', {name => 'remote2', place => 'strix', parent => 'chat-a'}, 'acct1/proj');
pipe(my $rd, my $wr) or die "pipe: $!";
$ui::worker{'rem-5'} = {remote => 'strix', fh => $rd, buf => '', busy => 1, pending => 0, closing => 0, early => [], seen => time()};
$ui::AGENTS_SEEN{acct1} = {at => time(), on => {}, known => {}};
local $SILENT = 1;
is(ui::_delete_helper('rem-5'), undef, 'a remote helper of an offline agent is deleted while the broker is silent');
ok(!exists $ui::worker{'rem-5'} && gone('rem-5'), 'its worker and directory are gone at once');
close($wr);
$SILENT = 0;

# --- 5. the page on the helper: its chat; no chat left: a new session -------------------------------------------------
make_helper('page-6', {name => 'paged', place => '', parent => 'chat-a'}, 'acct1/proj');
$ui::worker{'page-6'} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
$ui::active = 'page-6';
ui::_delete_helper('page-6');
is($ui::active, 'chat-a', 'the page moves to the chat the helper belongs to');
ok(!$ui::worker{'page-6'} || $ui::worker{'page-6'}{closing}, 'the helper worker is asked to end');
ui::_worker_gone('page-6', 'ended'); ticks(1);

make_helper('lonely-7', {name => 'lonely', place => '', parent => 'nobody'}, 'acct3/empty');
$ui::worker{'lonely-7'} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
$ui::active = 'lonely-7';
ui::_delete_helper('lonely-7');
is(scalar(@NEW), 1, 'with no chat left a new session is made');
is($NEW[0], 'acct3/empty', 'in the helper\'s project');
ok($ui::active ne 'lonely-7', 'the page is not on the removed session');
ui::_worker_gone('lonely-7', 'ended'); ticks(1);

# --- 6. a busy local worker that ignores its abort is killed after the limit ----------------------------------------
{
    make_helper('stuck-8', {name => 'stuck', place => '', parent => 'chat-a'}, 'acct1/proj');
    local $ui::HELPER_KILL = 0.1;
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if (!$pid) { $SIG{TERM} = 'IGNORE'; sleep 60; POSIX::_exit(0) }
    $ui::worker{'stuck-8'} = {pid => $pid, fh => undef, busy => 1, pending => 0, closing => 0, buf => ''};
    ui::_delete_helper('stuck-8');
    ticks(1);
    ok(kill(0, $pid), 'the worker that ignores its abort is still running at once');
    Time::HiRes::sleep(0.3);
    ticks(1);   # past the limit: the worker is killed
    my $reaped = waitpid($pid, 0);
    is($reaped, $pid, 'the killed worker is reaped');
    is($? & 127, 9, 'it was killed with KILL');
    ok(!gone('stuck-8'), 'its directory stays until the master has seen it end');
    ui::_worker_gone('stuck-8', 'killed');
    ticks(1);
    ok(gone('stuck-8'), 'then the directory goes');
}

# --- 7. nothing writes into the directory after its removal ---------------------------------------------------------
helpers::turn_event('idle-1', 1);
helpers::progress('idle-1', {text => 'late line'});
helpers::note_failed('idle-1', 'late failure');
helpers::user_wrote('idle-1', 'late words') if defined &helpers::user_wrote;
ok(!helpers::record('idle-1'), 'no helper file for the removed helper');
ok(gone('idle-1'), 'the directory is not made again by a late event');
ok(!defined helpers::find('acct1/proj', 'idle'), 'a removed helper is not found by its name');

# --- 8. a delete while a file is fetched for the chat: the callback writes nothing ----------------------------------
{
    make_helper('fetch-9', {name => 'fetch', place => 'strix', parent => 'chat-a', tasks => []}, 'acct1/proj');
    my $rec = {tid => 'f' x 12, id => next_id(), asker => 'chat-a', asker_place => '', helper => 'fetch-9', place => 'strix'};
    $helpers::BACK{"fetch-9\0".$rec->{tid}} = $rec;
    my $n = helpers::deleted('fetch-9');
    ok($rec->{gone}, 'the task whose files are fetched is marked gone');
    is($n, 0, 'no running or waiting task counted for it');
    ui::_worker_gone('fetch-9', 'ended') if $ui::worker{'fetch-9'};
    ticks(1);
}

# --- 9. the agents' answer: the offline marks, the list beyond the row ---------------------------------------------
my $fresh = {at => time(), on => {strix => 1}, known => {strix => 1, old => 1}};
my $rel = 'acct1/proj';
make_helper('o-online', {name => 'onl', place => 'strix', parent => 'chat-a'}, $rel);
make_helper('o-old', {name => 'olds', place => 'old', parent => 'chat-a'}, $rel);
make_helper('o-unknown', {name => 'unk', place => 'gone', parent => 'chat-a'}, $rel);
make_helper('o-here', {name => 'here', place => '', parent => 'chat-a'}, $rel);
my %row = map {($_->{session} => $_)} @{helpers::overview($rel, $fresh)};
ok(!$row{'o-online'}{offline}, 'an agent the answer shows online: no offline mark');
ok($row{'o-old'}{offline} && !$row{'o-old'}{unknown_agent}, 'an agent the answer does not show online: offline');
ok($row{'o-unknown'}{offline} && $row{'o-unknown'}{unknown_agent}, 'an agent the answer does not know: offline and unknown_agent');
ok(!$row{'o-here'}{offline}, 'this server is never offline');
my %none = map {($_->{session} => $_)} @{helpers::overview($rel, undef)};
ok(!grep({exists $_->{offline} or exists $_->{unknown_agent}} values %none), 'no answer: no offline marks at all');
my $old = {at => time() - 600, on => {}, known => {}};
my %stale = map {($_->{session} => $_)} @{helpers::overview($rel, $old)};
ok(!grep({exists $_->{offline}} values %stale), 'an old answer: no offline marks');
ok((grep {$_->{session} eq 'o-old'} @{helpers::offline_of($rel, $fresh)}), 'the offline list has the offline helper');
ok(!grep({$_->{session} eq 'o-online'} @{helpers::offline_of($rel, $fresh)}), 'the offline list has no online helper');

# the 51st offline helper is in the offline list, not in the row
for my $i (1 .. 52) { make_helper("bulk-$i", {name => "bulk$i", place => 'old', parent => 'chat-a'}, $rel) }
my $all = helpers::offline_of($rel, $fresh);
ok(scalar(@$all) >= 52, 'every offline helper is in the offline list');
my @used = map {$_->{used}} @$all;
ok(!grep({$used[$_] < $used[$_ + 1]} 0 .. $#used - 1), 'the offline list is newest use first');
ok(scalar(@{helpers::overview($rel, $fresh)}) <= 50, 'the row shows at most fifty');
ok((grep {$_->{session} =~ /bulk-/} @$all) == 52, 'the 51st and 52nd offline helpers are listed though the row does not show them');

# --- 10. the routes -------------------------------------------------------------------------------------------------
sub call_route {
    my ($acct, $path, $body) = @_;
    my $cn = {out => []};
    local $TEST_ACCT = $acct;
    local $ui::token = 'test-token';   # the route is for a signed-in page
    my $h = {authorization => 'Bearer test-token'};
    ui::_dispatch($cn, 'POST', $path, $h, $J->encode($body));
    my ($code, $text) = @{$cn->{out}[0] // [0, '']};
    my $d = eval {$J->decode($text)};
    return ($code, $d);
}

make_helper('r-del', {name => 'rdel', place => '', parent => 'chat-a'}, $rel);
$ui::worker{'r-del'} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
my ($c1, $d1) = call_route('acct1', '/helper/delete', {session => 'r-del'});
is($c1, 202, 'POST /helper/delete of a helper: 202');
is_deeply($d1->{deleted}, ['r-del'], 'and says which');
ui::_worker_gone('r-del', 'ended'); ticks(1);
ok(gone('r-del'), 'the directory goes');
my ($c2) = call_route(undef, '/helper/delete', {session => 'chat-a'});
is($c2, 404, 'a chat is not a helper: 404');
my ($c3) = call_route(undef, '/helper/delete', {session => '../x'});
is($c3, 400, 'a bad name: 400');
my ($c4) = call_route('acct2', '/helper/delete', {session => 'o-old'});  # o-old is acct1's
is($c4, 404, 'another account\'s helper: 404 (as if it is not there)');
my ($c5) = call_route(undef, '/helper/delete', {});
is($c5, 400, 'no name: 400');

# the offline list: an online, a running, a foreign and an unknown name, and a bad element (nothing is deleted)
make_helper('b-online', {name => 'bonl', place => 'strix', parent => 'chat-a'}, $rel);
make_helper('b-run', {name => 'brun', place => 'gone', parent => 'chat-a'}, $rel);
make_helper('b-unknown', {name => 'bunk', place => 'gone', parent => 'chat-a'}, $rel);
make_helper('b-old', {name => 'bold', place => 'old', parent => 'chat-a'}, $rel);
make_helper('b-foreign', {name => 'bfor', place => 'old', parent => 'chat-b'}, 'acct2/other');
$ui::AGENTS_SEEN{acct1} = $fresh;
$helpers::RUN{'b-run'} = {tid => 'e' x 12, id => next_id(), asker => 'chat-a', state => 'running', started => time()};
my ($c6, $d6) = call_route('acct1', '/helper/delete', {sessions => ['b-online', 'b-run', 'b-unknown', 'b-old', 'b-foreign'], offline => JSON::XS::true()});
is($c6, 404, 'a foreign name in the list: 404, and nothing deleted');
ok(!gone('b-old') && !gone('b-online'), 'nothing of the list is deleted');
my ($c7, $d7) = call_route('acct1', '/helper/delete', {sessions => ['b-online', 'b-run', 'b-unknown', 'b-old'], offline => JSON::XS::true()});
is($c7, 202, 'the list of this account: 202');
is_deeply($d7->{deleted}, ["b-unknown", "b-old"], "the helpers whose agent is offline, or not known to the broker any more, are deleted");
my %why = map {($_->{session} => $_->{why})} @{$d7->{kept}};
like($why{'b-online'}, qr/connected/, 'an online agent is kept');
like($why{'b-run'}, qr/running/, 'a running helper is kept');
is(scalar(keys %why), 2, 'and nothing else');
delete $helpers::RUN{'b-run'};
ui::_worker_gone('b-old', 'x') if $ui::worker{'b-old'};
ticks(1);

my ($c8) = call_route('acct1', '/helper/delete', {sessions => ['b-online'], offline => JSON::XS::false()});
is($c8, 400, 'a list without offline: true is refused');
make_helper("b-unknown2", {name => "bunk2", place => "gone", parent => "chat-a"}, $rel);
$ui::AGENTS_SEEN{acct1} = {at => time() - 600, on => {}, known => {}};
my ($c9, $d9) = call_route('acct1', '/helper/delete', {sessions => ['b-unknown2'], offline => JSON::XS::true()});
is($c9, 202, 'an old answer: 202');
is_deeply($d9->{deleted}, [], 'an old answer deletes nothing');
like($d9->{kept}[0]{why}, qr/old/, 'and says why');

# /session/delete of a helper: no refusal for its task; a chat is refused nothing new
make_helper('sd-10', {name => 'sdel', place => '', parent => 'chat-a'}, $rel);
$ui::worker{'sd-10'} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
my $sd_id = next_id();
ask('chat-a', $sd_id, name => 'sdel', task => 'still going', machine => 'this server');
my ($c10, $d10) = call_route('acct1', '/session/delete', {name => 'sd-10'});
is($c10, 200, '/session/delete of a helper with a task: 200 (no refusal any more)');
is(scalar(@{answers_of('chat-a', $sd_id)}), 1, 'its task got its failure once');
ui::_worker_gone('sd-10', 'ended'); ticks(1);
ok(gone('sd-10'), 'and the directory goes');

# --- 11. the list and the find skip a helper being deleted; the page's session list too ------------------------------
make_helper('dl-11', {name => 'dl', place => '', parent => 'chat-a'}, $rel);
$ui::worker{'dl-11'} = {fake => 1, busy => 0, pending => 0, jobs => 0, seen => time(), closing => 0};
$helpers::DELETING{'dl-11'} = 1;
ok(!defined helpers::find($rel, 'dl'), 'a helper being deleted is not found');
ok(!grep({$_->{session} eq 'dl-11'} @{helpers::overview($rel)}), 'and not in the row');
ok(helpers::deleting('dl-11'), 'deleting says so');
delete $helpers::DELETING{'dl-11'};
ui::_worker_gone('dl-11', 'x'); ticks(1);

done_testing();
