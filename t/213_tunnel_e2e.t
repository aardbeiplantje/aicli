#!/usr/bin/perl
# the tunnel end to end (remote_tunnel.pm, remote_hub.pm): a broker process with its agent listener,
# a host with the provider's key and a chat's client in this process, and a fake OpenAI compatible
# provider (t/lib/FakeLLM.pm). A chat's request with "tunnel:/v1/chat/completions" goes through the
# broker to the host, the provider answers, and the pieces come back to utils::http as they come.
# The key stays on the host, the answer's headers come back, two requests run at once, and an
# abort of the chat ends the provider's request on the host.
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
my $HOST_TOKEN = 'host-token-'.$$.'-0123456789abcdef';
my $CHAT_TOKEN = 'chat-token-'.$$.'-0123456789abcdef';
my $KEY = 'sk-test-key-123';

plan skip_all => "no perl for the child processes" unless -x $^X;

my $tmp = File::Temp::tempdir(CLEANUP => 1);

sub free_port {
    my $s = IO::Socket::IP->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1) or die "port: $!";
    my $p = $s->sockport; close $s; return $p;
}

sub wait_for {
    my ($test, $secs) = @_;
    for (1 .. $secs * 10) { return 1 if $test->(); select(undef, undef, undef, 0.1) }
    return 0;
}

# let the loop run for some seconds (the held polls and the reads register)
sub settle {
    my ($secs) = @_;
    my $t = 0;
    loop::timer($secs, sub { $t = 1 });
    loop::run(sub { $t });
    return;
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
ok(wait_for(sub { IO::Socket::IP->new(PeerAddr => '127.0.0.1', PeerPort => $port) }, 10),
    "the broker listens for its agents");

my $base = "http://127.0.0.1:$port";
my $host = remote_tunnel::host->new(url => $base, token => $HOST_TOKEN, endpoint => $llm, key => $KEY);
$host->start;
my $client = remote_tunnel::client->new(url => $base, token => $CHAT_TOKEN, poll_wait => 2)->install;
settle(1);

my $body = sub {
    my ($last) = @_;
    return $J->encode({model => 'fake-1', stream => JSON::XS::true(), messages => [{role => 'user', content => $last}]});
};
my $headers = ['Content-Type: application/json', 'Accept: text/event-stream'];

# a plain answer: the pieces come back in order, the provider's key is the host's, not the agent's
{
    my $text = '';
    my $pieces = 0;
    my $answer = utils::http('post', 'tunnel:/v1/chat/completions', $body->("RESULT_d170\nhello\nRESULT_d170"),
        'the-agents-own-key', sub { $text .= $_[0]; $pieces++ }, $headers);
    is($utils::http_code, 200, "the answer's status comes back");
    ok(!defined $utils::http_error, "and no error");
    like($text, qr/The tool said: hello/, "the provider's answer comes back");
    like($text, qr/auth: Bearer \Q$KEY\E/, "the host sent its own key to the provider");
    unlike($text, qr/the-agents-own-key/, "the agent's key was not sent on");
    like($text, qr/model: fake-1/, "the request's model reached the provider");
    ok($pieces > 1, "the answer came in pieces ($pieces)");
    is($answer, '', "with on_data, nothing is kept in the body");
}

# text outside ASCII: the hub's JSON carries the body, and the provider must get the same bytes (not encoded twice)
{
    my $text = '';
    my $word = "caf\x{e9} \x{d7} \x{221a}2 \x{1f600}";
    utils::http('post', 'tunnel:/v1/chat/completions', $body->("RESULT_d170\n$word\nRESULT_d170"), undef,
        sub { $text .= $_[0] }, $headers);
    is($utils::http_code, 200, "a request with text outside ASCII is answered");
    like($text, qr/The tool said: \Q@{[do {my $b = $word; utf8::encode($b); $b}]}\E/, "and its text arrives unchanged");
}

# a refusal of the provider: its status and body come back as the chat sees a refusal
{
    my $text = '';
    utils::http('post', 'tunnel:/v1/chat/completions', $body->("fail"), undef, sub { $text .= $_[0] }, $headers);
    is($utils::http_code, 429, "a 429 of the provider is the chat's 429");
    like($utils::http_error // '', qr/HTTP status 429/, "with the error the chat takes for a status");
    like($text, qr/rate limit of the fake/, "and its body");
}

# the headers the chat needs for its wait: Retry-After from the provider, once the marker is made
{
    my $marker = "$tmp/limited";
    my $text = '';
    utils::http('post', 'tunnel:/v1/chat/completions', $body->("limited $marker"), undef, sub { $text .= $_[0] }, $headers);
    is($utils::http_code, 429, "the first try is limited");
    is($utils::http_headers{'retry-after'}, 1, "its Retry-After is kept");
    utils::http('post', 'tunnel:/v1/chat/completions', $body->("limited $marker"), undef, sub { $text .= $_[0] }, $headers);
    is($utils::http_code, 200, "the second is answered");
}

# two requests at once: each gets its own answer
{
    my %text = (one => '', two => '');
    my $done = 0;
    for my $n (qw(one two)) {
        loop::http(method => 'post', url => 'tunnel:/v1/chat/completions', data => $body->("RESULT_d170\n$n\nRESULT_d170"),
            headers => $headers, on_data => sub { $text{$n} .= $_[0] }, on_done => sub { $done++ });
    }
    loop::run(sub { $done == 2 });
    like($text{one}, qr/The tool said: one"/, "the first of two at once gets its own answer");
    like($text{two}, qr/The tool said: two"/, "and the second its own");
}

# an abort of the chat: its request ends at once, and the host stops the provider's request
{
    my $text = '';
    my $ended;
    my $req = loop::http(method => 'post', url => 'tunnel:/v1/chat/completions', data => $body->("slow"),
        headers => $headers, on_data => sub { $text .= $_[0] }, on_done => sub { $ended = shift });
    loop::run(sub { length($text) > 0 });
    like($text, qr/let me think/, "the slow answer started");
    ok(loop::http_abort($req, 'cancelled'), "the chat cancels it");
    is($ended->{error}, 'cancelled', "its on_done gets the reason");
    # the host hears of it on its poll (cancel), and ends the provider's request
    my $t0 = time;
    loop::run(sub { !%{$host->{active}} or time - $t0 > 8 });
    ok(!%{$host->{active}}, "the host has stopped the provider's request");
}

# a token that is no agent's is refused by the hub, and the chat gets the refusal as an error
{
    my $other = remote_tunnel::client->new(url => $base, token => 'nobody-token-0123456789abcdef');
    my $ended;
    $other->request(method => 'post', path => '/v1/chat/completions', data => $body->("hi"),
        headers => $headers, on_done => sub { $ended = shift });
    loop::run(sub { $ended });
    is($ended->{code}, 403, "a refused request has the hub's status");
    like($ended->{error} // '', qr/did not take the request: forbidden/, "and the hub's reason");
}

done_testing();
