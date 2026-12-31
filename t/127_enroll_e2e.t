#!/usr/bin/perl
# the enrollment end to end: a broker process with its state file, the socket operations the
# web interface uses (a token for a user, the agents of a user, a revocation), `ai.pl --enroll`
# on a machine (the agent's token is kept in agent.json), `ai.pl --agent` with that file (no
# token on its command line) running a job, and the revoked agent's job refused.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use Cwd ();
use POSIX ();
use MIME::Base64 ();
use IO::Socket::UNIX ();
use IO::Socket::IP ();
use JSON::XS ();
use lib "$FindBin::Bin/..";

my $J = JSON::XS->new->canonical(1)->utf8;
my $broker_pl = Cwd::abs_path("$FindBin::Bin/../broker.pl");
my $ai_pl     = Cwd::abs_path("$FindBin::Bin/../ai.pl");

my $tmp = File::Temp::tempdir(CLEANUP => 1, DIR => '/tmp');
mkdir "$tmp/ai";
my $socket = "$tmp/broker.sock";

sub free_port {
    my $s = IO::Socket::IP->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1) or die "port: $!";
    my $p = $s->sockport; close $s; return $p;
}
sub wait_for {
    my ($test, $secs) = @_;
    for (1 .. $secs * 10) { return 1 if $test->(); select(undef, undef, undef, 0.1) }
    return 0;
}

my $agent_port = free_port();
open(my $cfh, '>', "$tmp/broker.json") or die $!;
print {$cfh} $J->encode({socket => $socket});
close($cfh);

my $broker_pid = fork();
if (!$broker_pid) {
    $ENV{AI_BROKER_CONFIG} = "$tmp/broker.json";
    $ENV{AI_BROKER_SOCKET} = $socket;
    $ENV{AI_BROKER_AGENT_LISTEN} = "127.0.0.1:$agent_port";
    $ENV{AI_BROKER_STATE} = "$tmp/state.json";
    open(STDERR, '>', "$tmp/broker.log");
    exec($^X, $broker_pl, 'serve') or POSIX::_exit(127);
}
ok(wait_for(sub { -S $socket and IO::Socket::IP->new(PeerAddr => '127.0.0.1', PeerPort => $agent_port) }, 10),
    "the broker listens for its tools and its agents");

# one request on the Unix socket, the answer when there is one
sub ask {
    my ($req) = @_;
    my $c = IO::Socket::UNIX->new(Peer => $socket, Type => Socket::SOCK_STREAM()) or return {ok => 0, error => "no socket: $!"};
    print {$c} $J->encode($req)."\n";
    my $line = do { local $/ = "\n"; <$c> } // '';
    close($c);
    return eval {$J->decode($line)} // {ok => 0, error => "no answer: $line"};
}

# the web interface's operations for a user
my $t = ask({op => 'enroll_token', user => 'acme'});
ok($t->{ok}, "a token for alice");
my $token = $t->{token};
ok(length($token) >= 40, "a long one");
ok(!ask({op => 'agents'})->{ok}, "the agents need a user");

# a wrong token is refused by ai.pl --enroll, and nothing is kept
my $out = `$^X $ai_pl --enroll not-the-token-0123456789abcdef --broker http://127.0.0.1:$agent_port --name strix --tags arduino 2>&1`;
my $rc = $? >> 8;
is($rc, 1, "a wrong token: ai.pl --enroll fails");
like($out, qr/the enrollment token is not any user/, "and says so");
ok(!-e "$tmp/ai/agent.json", "no agent.json for a refused enrollment");

# a directory the agent cannot write: the enrollment says so before the broker is asked, the
# token is not used, and the same token enrolls once the directory can be written
SKIP: {
    skip "the unwritable directories need a user who is not root", 11 if $< == 0;
    # its own user (roa), so the agents of acme are the ones above
    my $ro = "$tmp/ro";
    mkdir $ro or die "mkdir $ro: $!";
    chmod 0500, $ro or die "chmod $ro: $!";
    my $token_ro = ask({op => 'enroll_token', user => 'roa'})->{token};
    $out = `AI_DIR=$ro $^X $ai_pl --enroll $token_ro --broker http://127.0.0.1:$agent_port --name roagent --tags arduino 2>&1`;
    is($? >> 8, 1, "an unwritable AI_DIR: --enroll fails");
    like($out, qr/cannot keep the agent's credentials in \Q$ro\E:/, "and names the directory");
    like($out, qr/owned by uid \d+, this process runs as uid \d+; the enrollment token was not used/, "the owner, our uid and that the token was not used");
    ok(!-e "$ro/agent.json", "no agent.json there");
    chmod 0700, $ro or die "chmod $ro: $!";
    $out = `AI_DIR=$ro $^X $ai_pl --enroll $token_ro --broker http://127.0.0.1:$agent_port --name roagent --tags arduino 2>&1`;
    is($? >> 8, 0, "the same token enrolls once the directory is writable");
    like($out, qr/enrolled roagent/, "and says so");
    ok(-f "$ro/agent.json", "its credentials are kept there");

    # an unwritable work directory of --agent: checked (and not made over) before the enrollment
    my $rowork = "$tmp/rowork";
    mkdir $rowork or die "mkdir $rowork: $!";
    chmod 0500, $rowork or die "chmod $rowork: $!";
    my $token3 = ask({op => 'enroll_token', user => 'roa'})->{token};
    $out = `AI_DIR=$tmp/ai6 $^X $ai_pl --enroll $token3 --broker http://127.0.0.1:$agent_port --name wk --tags arduino --agent --work $rowork 2>&1`;
    is($? >> 8, 1, "an unwritable work directory: --enroll --agent fails");
    like($out, qr/cannot keep the agent's work directory in \Q$rowork\E\b/, "and names the work directory");
    ok(!-e "$tmp/ai6/agent.json", "nothing enrolled");
    $out = `AI_DIR=$tmp/ai6 $^X $ai_pl --enroll $token3 --broker http://127.0.0.1:$agent_port --name wk --tags arduino 2>&1`;
    is($? >> 8, 0, "the token is still there: enrolled without --agent");
    chmod 0700, $rowork or die "chmod $rowork: $!";
}

# the enrollment of this machine
$out = `AI_DIR=$tmp/ai $^X $ai_pl --enroll $token --broker http://127.0.0.1:$agent_port --name strix --tags arduino,gfx1151 2>&1`;
is($? >> 8, 0, "ai.pl --enroll succeeds");
like($out, qr/enrolled strix \(tags: arduino, gfx1151\)/, "and says what it enrolled");
ok(-f "$tmp/ai/agent.json", "its credentials are kept");
is((stat("$tmp/ai/agent.json"))[2] & 07777, 0600, "in a file only the user reads");
unlike($out, qr/\Q$token\E/, "the enrollment token is not printed");

# a second enrollment on the same machine reuses its agent: no second agent, the file kept
my $file_before = do { local $/; open(my $fh, '<', "$tmp/ai/agent.json") or die $!; <$fh> };
$out = `AI_DIR=$tmp/ai $^X $ai_pl --enroll $token --broker http://127.0.0.1:$agent_port --name strix --tags arduino 2>&1`;
is($? >> 8, 0, "a second enrollment on this machine: ok");
like($out, qr/reusing strix/, "it reuses strix");
is(do { local $/; open(my $fh, '<', "$tmp/ai/agent.json") or die $!; <$fh> }, $file_before, "agent.json is kept as it was");
$out = `AI_DIR=$tmp/ai $^X $ai_pl --enroll $token --broker http://127.0.0.1:$agent_port --name other --tags arduino 2>&1`;
is($? >> 8, 1, "another name on this machine: refused");
like($out, qr/this machine's agent is strix/, "and says so");

my $list = ask({op => 'agents', user => 'acme'});
is_deeply([map {$_->{name}} @{$list->{agents}}], ['strix'], "alice's agents: strix");
is_deeply($list->{agents}[0]{tags}, ['arduino', 'gfx1151'], "with its tags");
is(ask({op => 'agents', user => 'bob'})->{agents}[0], undef, "bob has none");

# the agent runs, with the credentials of its file only
my $agent_pid = fork();
if (!$agent_pid) {
    %ENV = (AI_DIR => "$tmp/ai", PATH => $ENV{PATH}, HOME => $tmp);
    open(STDERR, '>', "$tmp/agent.log");
    exec($^X, $ai_pl, '--agent', '--work', "$tmp/work") or POSIX::_exit(127);
}

my $first;
ok(wait_for(sub {
    $first = ask({op => 'exec', project => 'acme/alpha', tags => ['arduino'], argv => ['perl', '-e', 'print "from strix\n"']});
    ($first->{error} // '') !~ /is connected/;
}, 20), "the enrolled agent connects");
is($first->{exit}, 0, "the job runs on it");
is(MIME::Base64::decode_base64($first->{output}), "from strix\n", "its output comes back");

# a revocation: the job is refused from then on
my $rev = ask({op => 'agent_revoke', user => 'acme', name => 'strix'});
ok($rev->{ok}, "acme revokes strix");
is_deeply(ask({op => 'agents', user => 'acme'})->{agents}, [], "and it is gone");
my $after = ask({op => 'exec', project => 'acme/alpha', tags => ['arduino'], argv => ['perl', '-v']});
like($after->{error}, qr/no agent of acme with the tags \(arduino\) is configured/, "a job for its tags: no agent now");

# the token is used up by strix: another machine with it is refused
$out = `AI_DIR=$tmp/ai3 $^X $ai_pl --enroll $token --broker http://127.0.0.1:$agent_port --name third --tags arduino 2>&1`;
is($? >> 8, 1, "the used token on another machine: refused");
like($out, qr/the enrollment token is not any user/, "and says so");

# one command: the enrollment with --agent runs the agent at once (no second run, no --token).
# An enrollment token is used once, so this one has a new token of its own
my $token2 = ask({op => 'enroll_token', user => 'acme'})->{token};
my $one_pid = fork();
if (!$one_pid) {
    %ENV = (AI_DIR => "$tmp/ai2", PATH => $ENV{PATH}, HOME => $tmp);
    open(STDERR, '>', "$tmp/one.log");
    open(STDOUT, '>', "$tmp/one.out");
    exec($^X, $ai_pl, '--enroll', $token2, '--broker', "http://127.0.0.1:$agent_port", '--name', 'oneshot',
        '--tags', 'arduino', '--agent', '--work', "$tmp/work2") or POSIX::_exit(127);
}
my $one;
ok(wait_for(sub {
    $one = ask({op => 'exec', project => 'acme/alpha', tags => ['arduino'], argv => ['perl', '-e', 'print "one command\n"']});
    ($one->{error} // '') !~ /is connected|is configured/;
}, 20), "the enrollment runs the agent at once");
is(MIME::Base64::decode_base64($one->{output} // ''), "one command\n", "and its job runs");
ok(-f "$tmp/ai2/agent.json", "its credentials are kept for the next start");

# AI_AGENT_WORK is the work directory of --agent when --work is not given; --work wins over it
sub agent_run {
    my ($env_work, @args) = @_;
    my $pid = fork();
    if (!$pid) {
        %ENV = (AI_DIR => "$tmp/ai", PATH => $ENV{PATH}, HOME => $tmp, AI_AGENT_WORK => $env_work);
        open(STDERR, '>', "$tmp/envwork.log");
        exec($^X, $ai_pl, '--agent', @args) or POSIX::_exit(127);
    }
    return $pid;
}
my $log_has = sub {
    open(my $fh, '<', "$tmp/envwork.log") or return '';
    return do { local $/; <$fh> };
};
my $envwork = "$tmp/envwork";
my $p1 = agent_run($envwork);
ok(wait_for(sub { $log_has->() =~ /work directory \Q$envwork\E/ }, 20), "AI_AGENT_WORK: the agent's audit line names it");
ok(-d $envwork, "AI_AGENT_WORK: the directory is made");
kill 'TERM', $p1; waitpid($p1, 0);

my ($cliwork, $envwork2) = ("$tmp/cliwork", "$tmp/envwork2");
my $p2 = agent_run($envwork2, '--work', $cliwork);
ok(wait_for(sub { $log_has->() =~ /work directory \Q$cliwork\E/ }, 20), "--work wins: the audit line names it");
ok(-d $cliwork && !-e $envwork2, "--work wins: its directory is used, AI_AGENT_WORK's is not made");
kill 'TERM', $p2; waitpid($p2, 0);

# --- a machine: one enrollment for the machine (--machine-file), then an agent in each directory ---
# (the user "mach", so the agents above are not in its list). The machine's file is kept (0600), the
# directory of the file is checked before the token is used, and the agents of two directories are online at once.
my $mtok = ask({op => 'enroll_token', user => 'mach'})->{token};
my $mfile = "$tmp/mcfg/machine.json";
my $mdir1 = "$tmp/mdirs/one/deeper";
my $mdir2 = "$tmp/mdirs/two";
$out = `AI_DIR=$mdir1 $^X $ai_pl --enroll $mtok --machine-file $mfile --broker http://127.0.0.1:$agent_port --machine mhost --name dirone --tags regular 2>&1`;
is($? >> 8, 0, "machine: the enrollment makes the machine file and this directory's agent");
like($out, qr/enrolled machine mhost/, "and says so");
ok(-f $mfile, "the machine file is kept");
is((stat($mfile))[2] & 07777, 0600, "in a file only the user reads");
ok(-f "$mdir1/agent.json", "the agent's credentials are in its directory (made several levels deep)");
unlike($out, qr/\Q$mtok\E/, "the machine token is not printed");

$out = `AI_DIR=$mdir2 $^X $ai_pl --machine-file $mfile --name dirtwo --tags regular 2>&1`;
is($? >> 8, 0, "machine: a second directory's agent, with the machine file and no token");
like($out, qr/reusing the machine file/, "the machine file is reused");
ok(-f "$mdir2/agent.json", "its credentials are kept in its own directory");

$out = `AI_DIR=$tmp/mdirs/three $^X $ai_pl --machine-file $tmp/nofile/machine.json --name x --tags regular 2>&1`;
is($? >> 8, 1, "machine: a machine file that does not exist and no enrollment: refused");
like($out, qr/machine file .* does not exist/, "and says so");

# an unwritable directory of the machine file: refused before the token is used; the token still works
my $ro = "$tmp/mro";
mkdir $ro or die "mkdir $ro: $!";
chmod 0500, $ro or die "chmod $ro: $!";
my $mtok2 = ask({op => 'enroll_token', user => 'mach'})->{token};
SKIP: {
    skip "the unwritable directory needs a user who is not root", 3 if $< == 0;
    $out = `AI_DIR=$tmp/mdirs/four $^X $ai_pl --enroll $mtok2 --machine-file $ro/machine.json --broker http://127.0.0.1:$agent_port --name y --tags regular 2>&1`;
    is($? >> 8, 1, "machine: an unwritable machine directory: refused");
    like($out, qr/cannot keep the agent's credentials in \Q$ro\E: .*the enrollment token was not used/, "and says the token was not used");
    chmod 0700, $ro or die "chmod $ro: $!";
    $out = `AI_DIR=$tmp/mdirs/four $^X $ai_pl --enroll $mtok2 --machine-file $ro/machine.json --broker http://127.0.0.1:$agent_port --machine mhost2 --name y --tags regular 2>&1`;
    is($? >> 8, 0, "the same token enrolls the machine once the directory is writable");
    # this machine is for the check only: its agent and it are revoked again
    ok(ask({op => 'machine_revoke', user => 'mach', name => 'mhost2'})->{ok}, "the check's machine is revoked");
}

# with the machine's file a directory's agent is enrolled again by itself: revoked on the page, or a new name
{
    my $go = sub { my ($n) = @_; return scalar `AI_DIR=$tmp/mdirs/again $^X $ai_pl --machine-file $mfile --name $n --tags regular 2>&1` };
    like($go->('again'), qr/enrolled again /, "an agent of the machine");
    like($go->('again'), qr/reusing again /, "the next start reuses it");
    ok(ask({op => 'agent_revoke', user => 'mach', name => 'again'})->{ok}, "it is revoked on the page");
    my $o = $go->('again');
    is($? >> 8, 0, "the next start goes on");
    like($o, qr/enrolled again: it was revoked/, "enrolled again, with the reason");
    $o = $go->('newname');
    is($? >> 8, 0, "another name for the directory's agent");
    like($o, qr/enrolled again: its name is now newname/, "is a new enrollment");
    ok(ask({op => 'agent_revoke', user => 'mach', name => $_})->{ok}, "the check's agent $_ is removed") for qw(again newname);
}

# the directories' agents run at once: one with the bound project, one without
my $bwork = "$tmp/bwork";
my $dirs_pid1 = fork();
if (!$dirs_pid1) {
    %ENV = (AI_DIR => $mdir1, PATH => $ENV{PATH}, HOME => $tmp, AI_AGENT_PROJECT => 'alpha');
    open(STDERR, '>', "$tmp/m1.log");
    exec($^X, $ai_pl, '--agent', '--work', $bwork) or POSIX::_exit(127);
}
my $dirs_pid2 = fork();
if (!$dirs_pid2) {
    %ENV = (AI_DIR => $mdir2, PATH => $ENV{PATH}, HOME => $tmp);
    open(STDERR, '>', "$tmp/m2.log");
    exec($^X, $ai_pl, '--agent', '--work', "$tmp/mwork2") or POSIX::_exit(127);
}
my $both;
ok(wait_for(sub {
    my $l = ask({op => 'agents', user => 'mach'});
    my @on = grep {$_->{online}} @{$l->{agents} // []};
    $both = $l;
    @on == 2;
}, 20), "two agents of one machine are online at once");
is_deeply([sort map {$_->{machine} // ''} @{$both->{agents}}], ['mhost', 'mhost'], "both say their machine");
is_deeply([sort map {$_->{project} // ''} @{$both->{agents}}], ['', 'alpha'], "one has the bound project");
is_deeply([map {$_->{name}} @{$both->{machines}}], ['mhost'], "the machines list has it");
is_deeply([sort @{$both->{machines}[0]{agents}}], ['dirone', 'dirtwo'], "with its two agents");

# a job for the bound project runs in the bound directory (the work directory itself); a job for another
# project runs under the agent's own directory, never in the bound checkout
my $j1 = ask({op => 'exec', project => 'mach/alpha', tags => ['regular'], agent => 'dirone',
    argv => ['perl', '-e', 'open(my $f, ">", "marker-bound") or die $!; print "bound\n"']});
is($j1->{exit}, 0, "a job for the bound project runs");
ok(-f "$bwork/marker-bound", "in the bound checkout (the work directory)");
my $j2 = ask({op => 'exec', project => 'mach/beta', tags => ['regular'], agent => 'dirone',
    argv => ['perl', '-e', 'open(my $f, ">", "marker-other") or die $!; print "other\n"']});
ok(!-e "$bwork/marker-other", "another project's job does not write there");
ok(-f "$mdir1/work/mach/beta/marker-other", "it runs under AI_DIR/work/<account>/<project>");
is($j2->{exit}, 0, "that job ran");

# revoking the machine: its agents go with it, and its machine token is refused for a new agent
my $mrev = ask({op => 'machine_revoke', user => 'mach', name => 'mhost'});
ok($mrev->{ok}, "mach revokes the machine");
is_deeply(ask({op => 'agents', user => 'mach'})->{machines}, [], "and the machine is gone");
$out = `AI_DIR=$tmp/mdirs/five $^X $ai_pl --machine-file $mfile --name late --tags regular 2>&1`;
is($? >> 8, 1, "a revoked machine's file: no new agent");
like($out, qr/this machine's enrollment was revoked: remove its machine file and enroll again/, "and says so");
# with a new token the revoked file is replaced; a token that is refused leaves the file as it was
my $old_file = do { open(my $h, '<', $mfile) or die "$mfile: $!"; local $/; <$h> };
$out = `AI_DIR=$tmp/mdirs/six $^X $ai_pl --enroll not-a-token --machine-file $mfile --broker http://127.0.0.1:$agent_port --machine mhost --name again --tags regular 2>&1`;
is($? >> 8, 1, "a revoked machine's file and a token that is not good: refused");
is(do { open(my $h, '<', $mfile) or die "$mfile: $!"; local $/; <$h> }, $old_file, "and the file is as it was");
my $ntok = ask({op => 'enroll_token', user => 'mach'})->{token};
$out = `AI_DIR=$tmp/mdirs/six $^X $ai_pl --enroll $ntok --machine-file $mfile --broker http://127.0.0.1:$agent_port --machine mhost --name again --tags regular 2>&1`;
is($? >> 8, 0, "a revoked machine's file and a new token: enrolled again") or diag($out);
like($out, qr/enrollment was revoked: it is enrolled again/, "and says so");
unlike($out, qr/\Q$ntok\E/, "the token is not printed");
is_deeply([map {$_->{name}} @{ask({op => 'agents', user => 'mach'})->{machines}}], ['mhost'], "the machine is there again");
$out = `AI_DIR=$tmp/mdirs/seven $^X $ai_pl --machine-file $mfile --name more --tags regular 2>&1`;
is($? >> 8, 0, "and its new file enrolls the next directory's agent");

kill 'TERM', $dirs_pid1, $dirs_pid2;
waitpid($_, 0) for $dirs_pid1, $dirs_pid2;

kill 'TERM', $one_pid, $agent_pid, $broker_pid;
waitpid($_, 0) for $one_pid, $agent_pid, $broker_pid;

done_testing();
