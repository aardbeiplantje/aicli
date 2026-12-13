#!/usr/bin/perl
# the page's thinking menu, the master's side: the state of the page has the session's own setting
# (its file, '' for the default), and a session's thinking event goes to the page only when the page
# is on that session
use strict; use warnings;

use Test::More;
use File::Temp ();
use Cwd ();
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::UI = 1;

use ai;
use ui;
use TestAI;
use JSON::XS ();

TestAI::setup();
my $base = Cwd::abs_path(File::Temp::tempdir("aicli_thinking_XXXXXX", TMPDIR => 1, CLEANUP => 1));
my $root = "$base/master";
mkdir $root or die "mkdir: $!";
mkdir "$root/acme" or die; mkdir "$root/acme/alpha" or die;
$ai::ROOT = $root;
$ai::SESSIONS_DIR = "$base/sessions";
mkdir $ai::SESSIONS_DIR or die;
# a page: what the master sends to it comes out of a pipe, read back here
pipe(my $page_rd, my $page_wr) or die "pipe: $!";
$ui::OUTBOX = [];  # the sessions are fake workers here: no processes
@ui::clients = ({out => '', account => undef, fh => $page_wr});
sub events {
    my $raw = '';
    my $rin = '';
    vec($rin, fileno($page_rd), 1) = 1;
    while (select(my $rout = $rin, undef, undef, 0)) {
        my $n = sysread($page_rd, my $buf, 65536);
        last unless $n;
        $raw .= $buf;
    }
    my @e;
    while ($raw =~ m/event: (\w+)\ndata: (.*?)\n\n/gs) { push @e, [$1, JSON::XS::decode_json($2)] }
    return @e;
}

ok(ui::_activate(undef, new => 1, project => 'acme/alpha'), "a session in acme/alpha");
my $one = $ui::active;
$ui::worker{$one} = {fake => 1, busy => 0, pending => 0, seen => time(), closing => 0};
is(ui::_master_state(undef)->{thinking}, '', "state: no setting of the session is ''");

# the worker sets it (ai::set_thinking in the session's directory): the master's state reads the file
{
    local $ai::AI_SESSION_DIR = "$ai::SESSIONS_DIR/$one";
    local $ai::EVENT_SINK = sub {};
    ai::set_thinking('high');
}
is(ui::_master_state(undef)->{thinking}, 'high', "state: the session's own setting");
{
    local $ai::AI_SESSION_DIR = "$ai::SESSIONS_DIR/$one";
    local $ai::EVENT_SINK = sub {};
    ai::set_thinking('3000');
}
is(ui::_master_state(undef)->{thinking}, 3000, "state: a budget of tokens");

# the event of the page's session goes to the page
events();
ui::_worker_event($one, {event => 'thinking', data => {level => 'low'}});
is_deeply([grep {$_->[0] eq 'thinking'} events()], [['thinking', {level => 'low'}]], "event: the page's session, to the page");

# another session's event does not change this page's menu
ok(ui::_activate(undef, new => 1, project => 'acme/alpha'), "another session");
my $two = $ui::active;
$ui::worker{$two} = {fake => 1, busy => 0, pending => 0, seen => time(), closing => 0};
is(ui::_master_state(undef)->{thinking}, '', "state: the other session has its own (none)");
events();
ui::_worker_event($one, {event => 'thinking', data => {level => 'off'}});
is(scalar(grep {$_->[0] eq 'thinking'} events()), 0, "event: not from a session the page is not on");

# the account's data (its settings, its device's position) goes to the workers of its sessions, not to another
# account's: a worker reads it at its start only (its sandbox may not read the settings later)
mkdir "$root/other" or die; mkdir "$root/other/beta" or die;
ok(ui::_activate(undef, new => 1, project => 'other/beta'), "a session of another account");
my $three = $ui::active;
$ui::worker{$three} = {fake => 1, busy => 0, pending => 0, seen => time(), closing => 0};
ai::locale_set('acme', {thinking => 'off', city => 'Utrecht'}) or die;
ai::position_set('acme', {lat => '52.1', lon => '5.2'}) or die;
$ui::OUTBOX = [];
ui::_send_account('acme');
is_deeply([sort map {$_->[0]} @$ui::OUTBOX], [sort $one, $two], "account: sent to the workers of its sessions");
my $sent = $ui::OUTBOX->[0][1]{account};
is($sent->{settings}{thinking}, 'off', "account: its settings (the thinking)");
is($sent->{settings}{city}, 'Utrecht', "account: its settings (the place)");
is($sent->{position}{lat}, '52.100000', "account: its device's position");
ok($sent->{position}{time}, "account: with its time (the worker checks it is fresh when it uses it)");
$ui::OUTBOX = [];

done_testing();
