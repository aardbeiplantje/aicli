#!/usr/bin/perl
# the typed tools of the agents at the broker, without sockets (broker.pl's dispatch, remote_hub.pm): an
# agent announces its tools (POST /agents/tools: the public form, checked; kept in the state file); the
# account's agents and tools are listed (remote_tools); a call (op "call") is checked against the agent's
# tools here, then goes to the agent it names, and only that one: it is refused before it is queued when
# the agent, the tool or the arguments are wrong, and the agent gets a job with the tool and its arguments
# (never an argv), and the answer comes back to the call.
use strict; use warnings;

use Test::More;
use FindBin;
use MIME::Base64 ();
use Digest::SHA ();
use File::Temp ();
use JSON::XS ();
use lib "$FindBin::Bin/..";

require "$FindBin::Bin/../broker.pl";
use remote_tools ();

my $J = JSON::XS->new->canonical(1)->utf8;
my %TOKEN = (pi => 'pi-token-0123456789abcdef', strix => 'strix-token-0123456789abcdef');
sub hash_of { return Digest::SHA::sha256_hex($_[0]) }
sub bearer { my ($name) = @_; return "Bearer $TOKEN{$name}" }
sub conn { my @got; return {got => \@got, send => sub { push @got, [@_] }} }
sub poll { my ($auth) = @_; return {method => 'GET', path => '/agents/poll', headers => {authorization => $auth}} }
sub announce { my ($auth, $tools) = @_; return {method => 'POST', path => '/agents/tools',
    headers => {authorization => $auth}, body => $J->encode({tools => $tools})} }
sub result { my ($auth, $id, $body) = @_; return {method => 'POST', path => "/agents/result/$id",
    headers => {authorization => $auth}, body => $J->encode($body)} }
sub call { my ($b, $req, $send) = @_; return $b->_dispatch($J->encode($req), $send) }

# the public tools an agent announces: the full specs of its file, in their public form
my $full = remote_tools::load([
    {name => 'runner_verify', description => 'check the runners', program => 'perl', args => ['-e', '1'],
        params => [
            {name => 'runner', type => 'string', flag => '--name', pattern => '[a-z0-9-]{1,40}'},
            {name => 'limit', type => 'integer', flag => '--limit', min => 1, max => 50},
            {name => 'quiet', type => 'boolean', flag => '--quiet'},
            {name => 'word', type => 'string', required => 1},
        ]},
    {name => 'runner_list', description => 'the runners', program => 'perl', args => ['-e', '1']},
], programs => {perl => 1});
my @PUBLIC = map {remote_tools::public_of($_)} sort {$a->{name} cmp $b->{name}} values %$full;

my $dir = File::Temp::tempdir(CLEANUP => 1);
my $state = "$dir/state.json";     # not there yet: the broker writes it when an agent announces
my $b = broker->new(socket => '/tmp/unused-184.sock', state_file => $state, agents => {
    pi    => {tags => ['arduino'], token_sha256 => hash_of($TOKEN{pi}), user => 'acme'},
    strix => {tags => ['arduino'], token_sha256 => hash_of($TOKEN{strix}), user => 'acme'},
});
my $hub = $b->{hub};

# the agents announce their tools: checked, and only by their own token
{
    my $c = conn();
    $hub->http(announce('Bearer nope-nope-nope-nope-nope', \@PUBLIC), $c->{send}, time);
    is($c->{got}[0][0], 403, "tools from a token that is not an agent's: 403");
    $c = conn();
    $hub->http(announce(bearer('strix'), \@PUBLIC), $c->{send}, time);
    is($c->{got}[0][0], 200, "strix announces its tools");
    $c = conn();
    $hub->http({method => 'POST', path => '/agents/tools', headers => {authorization => bearer('pi')},
        body => $J->encode({tools => 'runner_verify'})}, $c->{send}, time);
    is($c->{got}[0][0], 400, "tools that are not a list: 400");
    $c = conn();
    $hub->http(announce(bearer('pi'), [{name => 'Bad Name', description => 'x', params => []}]), $c->{send}, time);
    is($c->{got}[0][0], 400, "a tool with a bad name: 400");
    like($c->{got}[0][1], qr/a tool's name is a lower-case word/, "and says so");
    $c = conn();
    $hub->http(announce(bearer('pi'), [{name => 'runner_list', description => 'x', params => [{name => 'p', type => 'list'}]}]),
        $c->{send}, time);
    is($c->{got}[0][0], 400, "a parameter of a type that is not one: 400");
    $c = conn();
}

# the account's agents and their tools, for the chat; another account has none
{
    my $list = $b->_dispatch($J->encode({op => 'remote_tools', user => 'acme'}), undef);
    ok($list->{ok}, "remote_tools of an account: ok");
    my ($strix) = grep {$_->{name} eq 'strix'} @{$list->{agents}};
    ok($strix, "the account's agent is listed");
    is(join(',', map {$_->{name}} @{$strix->{tools}}), 'runner_list,runner_verify', "with its tools, by name");
    ok($strix->{online}, "and online (it announced its tools just now)");
    my ($pi) = grep {$_->{name} eq 'pi'} @{$list->{agents}};
    is(scalar @{$pi->{tools}}, 0, "pi, which has announced nothing, has no tools");
    my $bob = $b->_dispatch($J->encode({op => 'remote_tools', user => 'bob'}), undef);
    is_deeply($bob->{agents}, [], "another account sees none of them");
    ok(!$b->_dispatch($J->encode({op => 'remote_tools', user => 'a b'}), undef)->{ok}, "a bad account name: refused");
}

# the calls that are refused before anything is queued
{
    my $c = conn();
    my $base = {op => 'call', project => 'acme/alpha', agent => 'strix', tool => 'runner_verify', arguments => {word => 'hi'}};
    my %bad = (
        'an unknown tool'         => [{%$base, tool => 'nope_x'}, qr/the agent strix has no tool nope_x \(its tools: runner_list, runner_verify\)/],
        'an unknown agent'        => [{%$base, agent => 'zed'}, qr/no agent named zed of acme is enrolled/],
        'another account\'s'      => [{%$base, project => 'bob/alpha'}, qr/no agent named strix of bob is enrolled/],
        'an argument out of range' => [{%$base, arguments => {word => 'hi', limit => 99}}, qr/the argument 'limit' is between 1 and 50/],
        'a required argument missing' => [{%$base, arguments => {}}, qr/the argument 'word' is needed/],
        'an unknown argument'     => [{%$base, arguments => {word => 'hi', nope => 1}}, qr/no argument 'nope'/],
        'a value with a leading -' => [{%$base, arguments => {word => '-rf'}}, qr/does not start with '-'/],
        'arguments that are a list' => [{%$base, arguments => ['hi']}, qr/the arguments are a JSON object/],
        'a tool name that is not one' => [{%$base, tool => 'Runner Verify'}, qr/a name of a tool is wanted/],
        'an agent name that is not one' => [{%$base, agent => 'a b'}, qr/a name of an agent is wanted/],
        'a timeout over the limit' => [{%$base, timeout => 500}, qr/a timeout \(seconds\) is wanted/],
        'a project that is not one' => [{%$base, project => 'acme'}, qr/no such project/],
    );
    for my $what (sort keys %bad) {
        my $r = call($b, $bad{$what}[0], $c->{send});
        ok(!$r->{ok}, "$what: refused");
        like($r->{error}, $bad{$what}[1], "and says why");
    }
    my $r = call($b, $base, undef);
    like($r->{error}, qr/needs a connection to answer on/, "a call with no connection to answer on: refused");
    is(scalar @{$c->{got}}, 0, "no refusal was sent to the connection (the answers are the returns)");
}

# a call is one job for the agent it names: the agent gets the tool and its arguments, and its answer
# goes back to the call (strix's poll; pi, held the same way, is not given it)
{
    my $cp = conn();
    $hub->http(poll(bearer('pi')), $cp->{send}, time);     # pi is free and waiting
    my $c = conn();
    my $res = call($b, {op => 'call', project => 'acme/alpha', agent => 'strix', tool => 'runner_verify',
        arguments => {word => 'hi', limit => 3, quiet => JSON::XS::true()}, session => 's1'}, $c->{send});
    ok(!defined $res, "a valid call is answered later");
    is(scalar @{$cp->{got}}, 0, "pi, waiting, is not given a call that names strix");

    my $cs = conn();
    $hub->http(poll(bearer('strix')), $cs->{send}, time);
    is($cs->{got}[0][0], 200, "strix's poll gets the call");
    my $job = $J->decode($cs->{got}[0][1]);
    is($job->{tool}, 'runner_verify', "the job names the tool");
    is_deeply($job->{arguments}, {word => 'hi', limit => 3, quiet => JSON::XS::true()}, "and its arguments, as the chat sent them");
    ok(!exists $job->{argv}, "the job carries no argv: the agent builds it from its own spec");
    is($job->{project}, 'acme/alpha', "the project");

    my $done = conn();
    $hub->http(result(bearer('strix'), $job->{id}, {exit => 0, output => MIME::Base64::encode_base64("ok hi\n", '')}),
        $done->{send}, time);
    is($c->{got}[0][0]{ok}, 1, "the call's answer is ok");
    is($c->{got}[0][0]{exit}, 0, "with the exit code");
    is(MIME::Base64::decode_base64($c->{got}[0][0]{output}), "ok hi\n", "and the output");
    $hub->tick(time + 1000);        # pi's held poll ends (204)
    is($cp->{got}[0][0], 204, "pi's held poll ends when its time is up");
}

# a named agent that is not connected: refused at once, no other agent takes its call
{
    my $c = conn();
    my $r = $hub->submit(project => 'acme/alpha', account => 'acme', agent => 'strix', tool => 'runner_list',
        arguments => {}, timeout => 10, now => time + 1000, done => sub { $c->{res} = $_[0] });
    like($c->{res}{error}, qr/the agent strix is not connected/, "a call to an agent that is not connected: refused at once");
}

# the tools of an agent are kept in the state file: a broker that starts again knows them
{
    my $again = remote_hub->new(state_file => $state, agents => {});
    my ($spec, $why) = $again->tool_of('acme', 'strix', 'runner_verify');
    ok($spec, "after a restart the agent's tools are there") or diag($why);
    is($spec->{name}, 'runner_verify', "the same tool");
    ok(!exists $spec->{program}, "and the state keeps the public form only");
    my ($none, $why2) = $again->tool_of('acme', 'pi', 'runner_verify');
    ok(!$none, "a tool the agent does not have: none");
    like($why2, qr/the agent pi has no tool runner_verify/, "and says so");
}

done_testing();
