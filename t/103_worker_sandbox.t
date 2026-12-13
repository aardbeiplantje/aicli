#!/usr/bin/perl
# a session worker is confined by the kernel: it writes in its workspace, the
# temp directory and its session, nowhere else; it reads everywhere; the tools'
# children inherit that limit. Checked in a forked worker (landlock).
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use POSIX ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;

use ai;
use worker;
use TestAI;

{
    local $sandbox::ABI;
    plan(skip_all => "this kernel has no landlock") unless sandbox::abi();
}

TestAI::setup(AI_SANDBOX => 'auto');
my $tmp = $TestAI::TMP;
my $ws  = "$tmp/workspace";
mkdir $ws or die "mkdir: $!";
ai::init_session('s-conf');
ai::set_workspace($ws);

# outside everything the worker may write: the test directory, not under /tmp
my $outside = "$FindBin::Bin/sandbox-probe-$$";

pipe(my $rd, my $wr) or die "pipe: $!";
my $pid = fork() // die "fork: $!";
if (!$pid) {
    close $rd;
    ai::use_session('s-conf');
    my $confined = worker::confine();
    my $try = sub {
        my ($path) = @_;
        my $fh;
        return 0 unless open($fh, '>', $path);
        return close($fh) ? 1 : 0;
    };
    my $can_read = sub { my $fh; return open($fh, '<', $_[0]) ? 1 : 0 };
    my %r = (
        confined => $confined,
        ws       => $try->("$ws/inside.txt"),
        session  => $try->("$ai::AI_SESSION_DIR/probe.txt"),
        outside  => $try->($outside),
        read     => $can_read->('/etc/hosts'),
        child    => system('sh', '-c', "echo x > $outside 2>/dev/null") == 0 ? 1 : 0,
    );
    print {$wr} join(' ', map {"$_=$r{$_}"} sort keys %r)."\n";
    close $wr;
    POSIX::_exit(0);
}
close $wr;
my $line = do { local $/ = "\n"; <$rd> } // '';
waitpid($pid, 0);
my %r = map {split /=/, $_, 2} split ' ', $line;
unlink $outside;

is($r{confined}, 1, "the worker is confined");
is($r{ws}, 1, "it writes in its workspace");
is($r{session}, 1, "and in its session");
is($r{outside}, 0, "not outside them");
is($r{read}, 1, "it reads everywhere");
is($r{child}, 0, "and the tools' children cannot write outside either");
ok(!-e $outside, "the probe file was not made");

# --- a worker in a project: its workspace is the project, and the limit is that one

{
    my $base = "$FindBin::Bin/projects-probe-$$";
    mkdir $base or die "mkdir: $!";
    mkdir "$base/alpha" or die "mkdir: $!";
    mkdir "$base/beta" or die "mkdir: $!";
    pipe(my $prd, my $pwr) or die "pipe: $!";
    my $ppid = fork() // die "fork: $!";
    if (!$ppid) {
        close $prd;
        chdir("$base/alpha") or POSIX::_exit(3);
        ai::set_workspace("$base/alpha");
        worker::confine() or POSIX::_exit(4);
        my $fh;
        my $in_alpha = open($fh, '>', "$base/alpha/ok.txt") ? 1 : 0;
        close($fh) if $in_alpha;
        my $in_beta = open($fh, '>', "$base/beta/no.txt") ? 1 : 0;
        close($fh) if $in_beta;
        print {$pwr} "alpha=$in_alpha beta=$in_beta\n";
        close $pwr;
        POSIX::_exit(0);
    }
    close $pwr;
    my $got = do { local $/ = "\n"; <$prd> } // '';
    waitpid($ppid, 0);
    is($? >> 8, 0, "the worker in its project was confined");
    my %r = map {split /=/, $_, 2} split ' ', $got;
    is($r{alpha}, 1, "it writes in its project");
    is($r{beta}, 0, "and not in another project");
    unlink("$base/alpha/ok.txt", "$base/beta/no.txt");
    rmdir("$base/alpha"); rmdir("$base/beta"); rmdir($base);
}

# --- reads limited (AI_SANDBOX_READ) and the state directory outside them (a deployment's /workspace/.aicli): the
# account's thinking is read before the sandbox closes, and a change comes as a message. The settings' "off" was
# ignored when the worker read them at each request
{
    my $base = "$FindBin::Bin/account-probe-$$";
    my $state = "$base/state";
    mkdir $_ or die "mkdir $_: $!" for $base, $state;
    my $root = "$tmp/root";
    mkdir $_ or die "mkdir $_: $!" for $root, "$root/acct", "$root/acct/proj";
    pipe(my $prd, my $pwr) or die "pipe: $!";
    my $ppid = fork() // die "fork: $!";
    if (!$ppid) {
        close $prd;
        local $ai::BASE_DIR = $state;
        ai::locale_set('acct', {thinking => 'off'}) or POSIX::_exit(5);
        local $::ORIG_ENV{AI_SANDBOX_READ} = 'system';
        local $::ORIG_ENV{AI_THINKING} = 'high';
        $ai::ROOT = $root;
        chdir("$root/acct/proj") or POSIX::_exit(3);
        ai::set_workspace("$root/acct/proj");
        worker::read_account();
        worker::confine() or POSIX::_exit(4);
        my $fh;
        my %r = (readable => (open($fh, '<', "$state/locale/acct.json") ? 1 : 0), start => ai::thinking_setting() // '');
        worker::_message({account_thinking => 'low'});
        $r{changed} = ai::thinking_setting() // '';
        worker::_message({account_thinking => ''});
        $r{none} = ai::thinking_setting() // '';
        print {$pwr} join(' ', map {"$_=$r{$_}"} sort keys %r)."\n";
        close $pwr;
        POSIX::_exit(0);
    }
    close $pwr;
    my $got = do { local $/ = "\n"; <$prd> } // '';
    waitpid($ppid, 0);
    is($? >> 8, 0, "account: the worker was confined, reads limited");
    my %r = map {split /=/, $_, 2} split ' ', $got;
    is($r{readable}, 0, "account: the settings are not readable in the sandbox");
    is($r{start}, 'off', "account: the thinking was read before it closed: off");
    is($r{changed}, 'low', "account: the master's message changes it");
    is($r{none}, 'high', "account: none is the default again (AI_THINKING)");
    unlink("$state/locale/acct.json");
    rmdir("$state/locale"); rmdir($state); rmdir($base);
}

done_testing();
