#!/usr/bin/perl
# a typed tool of a remote agent end to end: the broker process and an `ai.pl --agent --tools FILE` process
# (as t/124, the nginx in front is not here). The agent announces its tools; the account's agents and tools
# are listed (the broker's "remote_tools"); a "call" runs a tool with its arguments on the agent: the argv is
# built from the agent's spec (fixed args, flags, positional values, a boolean as its flag), the program runs
# in the project's directory on the agent, and its output and exit code come back. Refused before it runs:
# arguments that do not fit, a tool or an agent that is not there, another account's project.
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
use Digest::SHA ();
use lib "$FindBin::Bin/..";

my $J = JSON::XS->new->canonical(1)->utf8;
my $broker_pl = Cwd::abs_path("$FindBin::Bin/../broker.pl");
my $ai_pl     = Cwd::abs_path("$FindBin::Bin/../ai.pl");
my $TOKEN = 'agent-token-'.$$.'-0123456789abcdef';

plan skip_all => "no perl for the child processes" unless -x $^X;

my $tmp = File::Temp::tempdir(CLEANUP => 1, DIR => '/tmp');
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

my $agent_port = free_port();
my $socket = "$tmp/broker.sock";

my $cfg = {
    socket => $socket,
    agents => {strix => {tags => ['arduino'], token_sha256 => Digest::SHA::sha256_hex($TOKEN), user => 'acme'}},
};
open(my $cfh, '>', "$tmp/broker.json") or die $!;
print {$cfh} $J->encode($cfg);
close($cfh);

# the agent's tools: a program of its own list (perl), fixed args ("--" ends perl's options), typed parameters
my $tools = [
    {name => 'echo_words', description => 'print the words', program => 'perl',
        args => ['-e', 'print join(" ", @ARGV), qq{\n}', '--'],
        params => [{name => 'word', type => 'string', required => JSON::XS::true()},
            {name => 'loud', type => 'boolean', flag => '--loud', description => 'shouted'}]},
    {name => 'exit_with', description => 'exit with a code', program => 'perl', args => ['-e', 'exit shift', '--'],
        params => [{name => 'code', type => 'integer', min => 0, max => 9}]},
    {name => 'where', description => 'the directory of the job', program => 'perl',
        args => ['-MCwd', '-e', 'print Cwd::getcwd(), qq{\n}']},
];
open(my $tfh, '>', "$tmp/tools.json") or die $!;
print {$tfh} $J->encode($tools);
close($tfh);

# the broker: the Unix socket for the clients, the listener for the agents
my $broker_pid = fork();
if (!$broker_pid) {
    $ENV{AI_BROKER_CONFIG} = "$tmp/broker.json";
    $ENV{AI_BROKER_SOCKET} = $socket;
    $ENV{AI_BROKER_AGENT_LISTEN} = "127.0.0.1:$agent_port";
    open(STDERR, '>', "$tmp/broker.log");
    exec($^X, $broker_pl, 'serve') or POSIX::_exit(127);
}
ok(wait_for(sub { -S $socket and IO::Socket::IP->new(PeerAddr => '127.0.0.1', PeerPort => $agent_port) }, 10),
    "the broker listens for its clients and its agents");

# the agent: ai.pl --agent with its tools, no chat and no key
my $agent_pid = fork();
if (!$agent_pid) {
    %ENV = (AI_DIR => "$tmp/ai", PATH => $ENV{PATH}, HOME => $tmp);
    open(STDERR, '>', "$tmp/agent.log");
    exec($^X, $ai_pl, '--agent', '--broker', "http://127.0.0.1:$agent_port", '--name', 'strix',
        '--programs', 'perl', '--work', "$tmp/work", '--token', $TOKEN, '--tools', "$tmp/tools.json") or POSIX::_exit(127);
}

# a client's request: one JSON line to the Unix socket, the answer when the broker has it
sub ask {
    my ($req) = @_;
    my $c = IO::Socket::UNIX->new(Peer => $socket, Type => Socket::SOCK_STREAM()) or return {ok => 0, error => "no socket: $!"};
    print {$c} $J->encode($req)."\n";
    my $line = do { local $/ = "\n"; <$c> } // '';
    close($c);
    return eval {$J->decode($line)} // {ok => 0, error => "no answer: $line"};
}
sub call {
    my ($agent, $tool, $arguments, %o) = @_;
    return ask({op => 'call', project => $o{project} // 'acme/alpha', agent => $agent, tool => $tool,
        arguments => $arguments // {}, timeout => 20});
}

# the agent announces its tools (before that the broker has none for it)
my $listed;
ok(wait_for(sub {
    $listed = ask({op => 'remote_tools', user => 'acme'});
    $listed->{ok} and grep {$_->{name} eq 'strix' and @{$_->{tools}}} @{$listed->{agents}};
}, 20), "the agent announces its tools");
my ($strix) = grep {$_->{name} eq 'strix'} @{$listed->{agents}};
is(join(',', map {$_->{name}} @{$strix->{tools}}), 'echo_words,exit_with,where', "the account sees the agent's tools, by name");
ok($strix->{online}, "and the agent is connected");
ok(!exists $strix->{tools}[0]{params}[0]{flag}, "the tools are seen without their flags and programs");
ok(!exists $strix->{tools}[0]{program}, "and without the program");
my ($ew) = grep {$_->{name} eq 'echo_words'} @{$strix->{tools}};
is($ew->{params}[1]{name}, 'loud', "a boolean parameter is listed");
is(ask({op => 'remote_tools', user => 'bob'})->{agents}[0], undef, "another account sees none of them");

# a call runs the tool on the agent: the argv is the agent's (fixed args, the flag, the word)
my $r = call('strix', 'echo_words', {word => 'hi', loud => JSON::XS::true()});
ok($r->{ok}, "a call of a tool of the agent is answered");
is($r->{exit}, 0, "with the exit code of the program");
is(MIME::Base64::decode_base64($r->{output}), "hi --loud\n", "and the output of the program, built from the spec");

$r = call('strix', 'echo_words', {word => 'quiet', loud => JSON::XS::false()});
is(MIME::Base64::decode_base64($r->{output}), "quiet\n", "a boolean false is no flag");

$r = call('strix', 'exit_with', {code => 3});
is($r->{exit}, 3, "a tool that exits with a code: the code comes back");

$r = call('strix', 'where');
is(MIME::Base64::decode_base64($r->{output}), "$tmp/work/acme/alpha\n", "the job runs in the project's directory on the agent");

# what is refused: the broker checks the arguments first, the agent checks them again
$r = call('strix', 'exit_with', {code => 99});
ok(!$r->{ok}, "an argument out of its range: refused");
like($r->{error}, qr/the argument 'code' is between 0 and 9/, "and says so");

$r = call('strix', 'echo_words', {});
like($r->{error}, qr/the argument 'word' is needed/, "a required argument missing: refused");

$r = call('strix', 'echo_words', {word => '-x'});
like($r->{error}, qr/does not start with '-'/, "a value that starts with '-': refused (no option is smuggled in)");

$r = call('strix', 'echo_words', {word => 'x', shell => 'rm -rf /'});
like($r->{error}, qr/no argument 'shell'/, "an argument the tool does not have: refused");

$r = call('strix', 'bash');
like($r->{error}, qr/the agent strix has no tool bash/, "a tool the agent does not have: refused, the chat names none of the programs");

$r = call('nope', 'where');
like($r->{error}, qr/no agent named nope of acme is enrolled/, "an agent that is not there: refused");

$r = call('strix', 'where', {}, project => 'bob/alpha');
like($r->{error}, qr/no agent named strix of bob is enrolled/, "another account's project: refused");

kill 'TERM', $agent_pid, $broker_pid;
waitpid($_, 0) for $agent_pid, $broker_pid;

done_testing();
