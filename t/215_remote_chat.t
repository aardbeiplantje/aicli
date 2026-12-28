#!/usr/bin/perl
# a chat that runs on a device, end to end (remote_chat.pm, remote_tunnel.pm, remote_hub.pm "The
# mailboxes"): a broker process; a host (ai.pl --tunnel-host, the provider's key: a fake one here,
# t/lib/FakeLLM.pm); an agent (ai.pl --agent --chat) that runs the session's worker in its project
# directory; and this process as the page's side, a socket from remote_chat::open_session. A message
# goes out through the mailboxes, the worker's model requests go through the tunnel to the host, its
# bash call runs on the agent, and the answer comes back to the page's socket. Closing the page ends
# the worker on the agent.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
use File::Temp ();
use Cwd ();
use POSIX ();
use IO::Socket::IP ();
use JSON::XS ();
use Digest::SHA ();
use utils ();
use remote_tunnel ();
use remote_chat ();
use FakeLLM ();

my $J = JSON::XS->new->canonical(1)->utf8;
my $broker_pl = Cwd::abs_path("$FindBin::Bin/../broker.pl");
my $ai_pl = Cwd::abs_path("$FindBin::Bin/../ai.pl");
my %TOKEN = map {($_ => "$_-token-".$$.'-0123456789abcdef')} qw(host agent probe page);

plan skip_all => "no perl for the child processes" unless -x $^X;

my $tmp = File::Temp::tempdir(CLEANUP => !$ENV{KEEP_TMP});
my $work = "$tmp/work";

sub free_port {
    my $s = IO::Socket::IP->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1) or die "port: $!";
    my $p = $s->sockport; close $s; return $p;
}

sub wait_for {
    my ($test, $secs) = @_;
    for (1 .. $secs * 10) { return 1 if $test->(); select(undef, undef, undef, 0.1) }
    return 0;
}

sub settle {
    my ($secs) = @_;
    my $t = 0;
    loop::timer($secs, sub { $t = 1 });
    loop::run(sub { $t });
    return;
}

sub slurp { my ($f) = @_; open(my $fh, '<', $f) or return ''; local $/; my $t = <$fh>; close($fh); return $t // '' }

my $llm = FakeLLM::start();
my $port = free_port();
my $base = "http://127.0.0.1:$port";
my $socket = "$tmp/broker.sock";
open(my $cfh, '>', "$tmp/broker.json") or die $!;
print {$cfh} $J->encode({socket => $socket, agents => {
    host  => {tags => ['tunnel'], token_sha256 => Digest::SHA::sha256_hex($TOKEN{host}), user => 'acme'},
    strix => {tags => ['chat'], token_sha256 => Digest::SHA::sha256_hex($TOKEN{agent}), user => 'acme'},
    probe => {tags => ['chat'], token_sha256 => Digest::SHA::sha256_hex($TOKEN{probe}), user => 'acme'},
    page  => {tags => ['tunnel'], token_sha256 => Digest::SHA::sha256_hex($TOKEN{page}), user => 'acme'},
}});
close($cfh);

my @kids;
sub spawn_child {
    my ($name, $code) = @_;
    my $pid = fork();
    if (!$pid) { $code->(); POSIX::_exit(127) }
    push @kids, $pid;
    return $pid;
}
END { for my $pid (@kids) { local $?; kill('TERM', $pid); waitpid($pid, 0) } }

spawn_child('broker', sub {
    $ENV{AI_BROKER_CONFIG} = "$tmp/broker.json";
    $ENV{AI_BROKER_SOCKET} = $socket;
    $ENV{AI_BROKER_AGENT_LISTEN} = "127.0.0.1:$port";
    open(STDERR, '>', "$tmp/broker.log");
    exec($^X, $broker_pl, 'serve');
});
ok(wait_for(sub { IO::Socket::IP->new(PeerAddr => '127.0.0.1', PeerPort => $port) }, 10), "the broker listens");

spawn_child('host', sub {
    %ENV = (AI_DIR => "$tmp/host-ai", PATH => $ENV{PATH}, HOME => $tmp, AI_LOCAL_SERVER => $llm);
    open(STDERR, '>', "$tmp/host.log");
    exec($^X, $ai_pl, '--tunnel-host', '--broker', $base, '--name', 'host1', '--token', $TOKEN{host});
});

my $agent_log = "$tmp/agent.log";
spawn_child('agent', sub {
    %ENV = (AI_DIR => "$tmp/agent-ai", PATH => $ENV{PATH}, HOME => $tmp);
    open(STDERR, '>', $agent_log);
    exec($^X, $ai_pl, '--agent', '--chat', '--debug', '--broker', $base, '--name', 'strix', '--programs', 'bash',
        '--work', $work, '--token', $TOKEN{agent});
});

# this process is the probe: its chat's requests reach the host through the tunnel once it is connected
my $client = remote_tunnel::client->new(url => $base, token => $TOKEN{probe})->install;
my $probe = $J->encode({model => 'fake-1', stream => JSON::XS::true(), messages => [{role => 'user', content => 'probe'}]});
my $tries = 0;
for (1 .. 100) {
    $tries++;
    utils::http('post', 'tunnel:/v1/chat/completions', $probe, undef, sub {}, ['Content-Type: application/json']);
    last unless $utils::http_code == 503;
    settle(0.2);
}
is($utils::http_code, 200, "the host is connected (after $tries tries)");

# the page's side: a socket for the session of the device's chat, in a project of the account
my $page = remote_chat::open_session(url => $base, token => $TOKEN{page}, agent => 'strix', session => 's1',
    project => 'acme/proj');
my $out = '';
loop::watch($page, sub {
    my $n = sysread($page, my $buf, 65536);
    if (!$n) { loop::unwatch($page); $out .= "\n<EOF>\n"; return }
    $out .= $buf;
});
print {$page} $J->encode({text => "hi there"})."\n";

my $got = wait_for_out(sub { $out =~ /e2e-42/ }, 60);
sub wait_for_out {
    my ($test, $secs) = @_;
    my $t0 = time;
    loop::run(sub { $test->() or time - $t0 > $secs });
    return $test->();
}
ok($got, "the answer of the chat, with the output of its bash call on the device, comes back to the page")
    or diag("the page got: ".substr($out, -1500));
like($out, qr/"event"\s*:\s*"state"/, "the worker's first state reaches the page");

# the device ran the call in the project's directory of its work
ok(-d "$work/acme/proj", "the project is on the device, in its work directory");

# the page closes its end: the worker on the device ends
loop::unwatch($page);
close($page);
my $ended = 0;
my $t0 = time;
loop::run(sub { $ended = slurp($agent_log) =~ /session s1 ended/ ? 1 : 0; $ended or time - $t0 > 20 });
ok($ended, "the device ends the session's worker when the page closes it");

done_testing();
