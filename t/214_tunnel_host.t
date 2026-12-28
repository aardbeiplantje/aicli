#!/usr/bin/perl
# the tunnel host as a process (ai.pl --tunnel-host): it takes its broker, name and token like an
# agent, uses the chat's provider (AI_LOCAL_SERVER here) with no key of the agent's, and answers the
# model requests of its account. Refusals: no provider, no broker, a mode of its own with --ui.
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
use FakeLLM ();

my $J = JSON::XS->new->canonical(1)->utf8;
my $broker_pl = Cwd::abs_path("$FindBin::Bin/../broker.pl");
my $ai_pl = Cwd::abs_path("$FindBin::Bin/../ai.pl");
my $HOST_TOKEN = 'host-token-'.$$.'-0123456789abcdef';
my $CHAT_TOKEN = 'chat-token-'.$$.'-0123456789abcdef';

plan skip_all => "no perl for the child processes" unless -x $^X;

my $tmp = File::Temp::tempdir(CLEANUP => 1);
mkdir "$tmp/ai";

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

# run ai.pl with the environment given, its output in a file; returns the exit status and the output
sub ai {
    my ($args, %env) = @_;
    my $out = "$tmp/ai-".int(rand(1e9)).".out";
    my $pid = fork();
    if (!$pid) {
        %ENV = (AI_DIR => "$tmp/ai", PATH => $ENV{PATH}, HOME => $tmp, %env);
        open(STDOUT, '>', $out);
        open(STDERR, '>&', \*STDOUT);
        exec($^X, $ai_pl, @$args) or POSIX::_exit(127);
    }
    waitpid($pid, 0);
    my $text = do { local $/; open(my $fh, '<', $out) or return ''; <$fh> } // '';
    return ($? >> 8, $text);
}

# the modes that are refused, before anything starts
{
    my ($rc, $text) = ai(['--tunnel-host', '--broker', 'http://127.0.0.1:1', '--name', 'h', '--token', $HOST_TOKEN, '--ui'], AI_LOCAL_SERVER => 'http://127.0.0.1:1');
    isnt($rc, 0, "a tunnel host with --ui is refused");
    like($text, qr/a mode of its own/, "and says so");
    ($rc, $text) = ai(['--tunnel-host', '--name', 'h', '--token', $HOST_TOKEN, '--broker', 'http://127.0.0.1:1'], AI_DIR => "$tmp/ai");
    isnt($rc, 0, "with no provider it is refused");
    like($text, qr/needs a provider|AI_API_KEY|AI_LOCAL_SERVER/, "and says the provider is missing");
}

my $llm = FakeLLM::start();
my $port = free_port();
my $socket = "$tmp/broker.sock";
open(my $cfh, '>', "$tmp/broker.json") or die $!;
print {$cfh} $J->encode({socket => $socket, agents => {
    host => {tags => ['tunnel'], token_sha256 => Digest::SHA::sha256_hex($HOST_TOKEN), user => 'acme'},
    chat => {tags => ['chat'], token_sha256 => Digest::SHA::sha256_hex($CHAT_TOKEN), user => 'acme'},
}});
close($cfh);

my $broker_pid = fork();
if (!$broker_pid) {
    $ENV{AI_BROKER_CONFIG} = "$tmp/broker.json";
    $ENV{AI_BROKER_SOCKET} = $socket;
    $ENV{AI_BROKER_AGENT_LISTEN} = "127.0.0.1:$port";
    open(STDERR, '>', "$tmp/broker.log");
    exec($^X, $broker_pl, 'serve') or POSIX::_exit(127);
}
END { if ($broker_pid) { local $?; kill('TERM', $broker_pid); waitpid($broker_pid, 0) } }
ok(wait_for(sub { IO::Socket::IP->new(PeerAddr => '127.0.0.1', PeerPort => $port) }, 10), "the broker listens");

my $base = "http://127.0.0.1:$port";

# the host: ai.pl --tunnel-host, its own process, with the provider of the chat
my $host_pid = fork();
if (!$host_pid) {
    %ENV = (AI_DIR => "$tmp/ai", PATH => $ENV{PATH}, HOME => $tmp, AI_LOCAL_SERVER => $llm);
    open(STDERR, '>', "$tmp/host.log");
    exec($^X, $ai_pl, '--tunnel-host', '--broker', $base, '--name', 'host1', '--token', $HOST_TOKEN)
        or POSIX::_exit(127);
}
END { if ($host_pid) { local $?; kill('TERM', $host_pid); waitpid($host_pid, 0) } }

# the host's poll reaches the broker a moment after it starts: the chat's request is asked again until
# the broker has a host of the account (before that the broker answers 503)
my $client = remote_tunnel::client->new(url => $base, token => $CHAT_TOKEN, poll_wait => 2)->install;
my $body_probe = $J->encode({model => 'fake-1', stream => JSON::XS::true(), messages => [{role => 'user', content => 'probe'}]});
my $tries = 0;
for (1 .. 50) {
    $tries++;
    utils::http('post', 'tunnel:/v1/chat/completions', $body_probe, undef, sub {}, ['Content-Type: application/json']);
    last unless $utils::http_code == 503;
    settle(0.2);
}
is($utils::http_code, 200, "the host connects to the broker (after $tries tries the request is answered)");

my $body = $J->encode({model => 'fake-1', stream => JSON::XS::true(), messages => [{role => 'user',
    content => "RESULT_d170\nthrough the host\nRESULT_d170"}]});
my $text = '';
utils::http('post', 'tunnel:/v1/chat/completions', $body, 'the-agents-own-key', sub { $text .= $_[0] },
    ['Content-Type: application/json', 'Accept: text/event-stream']);
is($utils::http_code, 200, "the chat's request through the host is answered");
like($text, qr/The tool said: through the host/, "with the provider's answer");
like($text, qr/model: fake-1/, "and the model it asked for");

done_testing();
