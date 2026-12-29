#!/usr/bin/perl
# the broker's side of the remote agents (remote_hub.pm), with no sockets: the agents of the
# config and their tokens (only the SHA-256 is kept), held polls and the jobs for the tags, the
# answers, and the times (a poll that ends, a job nobody takes, an agent that does not answer)
use strict; use warnings;

use Test::More;
use FindBin;
use MIME::Base64 ();
use Digest::SHA ();
use JSON::XS ();
use lib "$FindBin::Bin/..";

use remote_hub;
use File::Temp ();

my $J = JSON::XS->new->canonical(1)->utf8;

# the agents' tokens (the config has their hashes only)
my %TOKEN = (pi => 'pi-token-0123456789abcdef', strix => 'strix-token-0123456789abcdef');
sub hash_of { return Digest::SHA::sha256_hex($_[0]) }

# a connection: records what it was answered, in order
sub conn { my @got; return {got => \@got, send => sub { push @got, [@_] }} }

sub hub {
    return remote_hub->new(agents => {
        pi    => {tags => ['zigbee', 'armv6'], token_sha256 => hash_of($TOKEN{pi}), user => 'acme'},
        strix => {tags => ['arduino', 'gfx1151'], token_sha256 => hash_of($TOKEN{strix}), user => 'acme'},
    });
}

sub poll { my ($auth) = @_; return {method => 'GET', path => '/agents/poll',
    headers => {authorization => $auth}} }
sub bearer { my ($name) = @_; return "Bearer $TOKEN{$name}" }

sub result { my ($auth, $id, $body) = @_; return {method => 'POST', path => "/agents/result/$id",
    headers => {authorization => $auth}, body => $body} }

# the first answer of a connection, decoded when it has a job
sub job_of { my ($c) = @_; my $a = $c->{got}[0] or return undef; return $a->[0] == 200 ? $J->decode($a->[1]) : undef }

# nothing configured: disabled
ok(remote_hub->new(agents => {})->enabled, "no agents: the listener is still on, for an enrollment");
eval { remote_hub->new(agents => {'pi' => {tags => []}}) };
like($@, qr/its token/, "an agent without its token hash is refused");
eval { remote_hub->new(agents => {'bad name' => {tags => [], token_sha256 => hash_of('x')}}) };
like($@, qr/an agent's name/, "an agent name with a space is refused");
eval { remote_hub->new(agents => {pi => {tags => ['Big Tag'], token_sha256 => hash_of('x')}}) };
like($@, qr/a tag is a short lower-case word/, "a tag with a capital is refused");
eval { remote_hub->new(agents => {pi => {tags => [], token_sha256 => 'not-a-hash'}}) };
like($@, qr/its token/, "a token hash that is not sha256 is refused");

# who gets in: the token of a configured agent, and nothing else
{
    my $h = hub();
    my $c = conn();
    $h->http(poll('Bearer nope-nope-nope-nope-nope'), $c->{send}, 100);
    is($c->{got}[0][0], 403, "a token that is not any agent's: 403");
    $c = conn();
    $h->http(poll(undef), $c->{send}, 100);
    is($c->{got}[0][0], 403, "no token: 403");
    $c = conn();
    $h->http(poll('Basic '.$TOKEN{pi}), $c->{send}, 100);
    is($c->{got}[0][0], 403, "not a bearer token: 403");
    $c = conn();
    $h->http({method => 'GET', path => '/nope', headers => {authorization => bearer('pi')}}, $c->{send}, 100);
    is($c->{got}[0][0], 404, "a path that is not one of the agents': 404");
    is($h->agent_of_token($TOKEN{strix}), 'strix', "the token names its agent");
    is($h->agent_of_token(undef), undef, "no token names no agent");
}

# a held poll, a job for its tags, the answer
{
    my $h = hub();
    my $pi = conn();
    $h->http(poll(bearer('pi')), $pi->{send}, 100);
    ok(!@{$pi->{got}}, "a poll with no job is held");
    my ($done, $id);
    $id = $h->submit(project => 'acme/alpha', account => 'acme', tags => ['zigbee'], argv => ['perl', '-e', 'print 1'], timeout => 30,
        now => 101, done => sub { $done = shift });
    ok($id, "a job for the zigbee tag is queued");
    my $job = job_of($pi);
    ok($job, "the held poll of pi gets the job");
    is($job->{id}, $id, "the job's id");
    is_deeply($job->{argv}, ['perl', '-e', 'print 1'], "its argv");
    is($job->{project}, 'acme/alpha', "its project");
    ok(!defined $done, "the job is not answered yet");

    # the wrong agent cannot answer it
    my $strix = conn();
    $h->http(poll(bearer('strix')), $strix->{send}, 102);
    my $c = conn();
    $h->http(result(bearer('strix'), $id, '{"exit":0,"output":""}'), $c->{send}, 103);
    is($c->{got}[0][0], 404, "another agent cannot answer the job: 404");

    # a poll while busy
    $c = conn();
    $h->http(poll(bearer('pi')), $c->{send}, 103);
    is($c->{got}[0][0], 409, "a busy agent that polls again: 409");

    $c = conn();
    $h->http(result(bearer('pi'), $id, '{"exit":3,"output":"'.MIME::Base64::encode_base64("out\n", '').'"}'), $c->{send}, 104);
    is($c->{got}[0][0], 200, "the agent's answer: 200");
    is_deeply($done, {ok => JSON::XS::true(), exit => 3, output => "out\n"}, "the job's answer: exit and output");
    $c = conn();
    $h->http(result(bearer('pi'), $id, '{"exit":0,"output":""}'), $c->{send}, 105);
    is($c->{got}[0][0], 404, "an answer twice: 404");
}

# bad answers
{
    my $h = hub();
    my $pi = conn();
    $h->http(poll(bearer('pi')), $pi->{send}, 100);
    my $done;
    my $id = $h->submit(project => 'acme/alpha', account => 'acme', tags => ['zigbee'], argv => ['x'], timeout => 5, now => 100, done => sub { $done = shift });
    my $c = conn();
    $h->http(result(bearer('pi'), $id, 'not json'), $c->{send}, 101);
    is($c->{got}[0][0], 400, "an answer that is not JSON: 400");
    $c = conn();
    $h->http(result(bearer('pi'), 'a' x 24, '{"exit":0}'), $c->{send}, 101);
    is($c->{got}[0][0], 404, "an answer for a job that is not there: 404");
    ok(!defined $done, "and the job stays open");
}

# no agent for the tags, and no agent connected
{
    my $h = hub();
    my ($done, $r);
    $r = $h->submit(project => 'acme/alpha', account => 'acme', tags => ['rocm'], argv => ['x'], now => 100, done => sub { $done = shift });
    ok(!$r, "no agent has the rocm tag: no job");
    like($done->{error}, qr/no agent of acme with the tags \(rocm\) is configured/, "and the reason");
    $done = undef;
    $h->submit(project => 'acme/alpha', account => 'acme', tags => ['zigbee'], argv => ['x'], now => 100, done => sub { $done = shift });
    like($done->{error}, qr/is connected/, "an agent with the tag that never polled: not connected");
    $done = undef;
    $h->http(poll(bearer('pi')), conn()->{send}, 200);
    $h->tick(200);
    $h->submit(project => 'acme/alpha', account => 'acme', tags => ['zigbee'], argv => ['x'], now => 201, done => sub { $done = shift });
    ok(!defined $done, "an agent that polled lately (its poll held): the job queues");
}

# times: a held poll ends, a job nobody takes is refused, an agent that does not answer loses its job
{
    my $h = hub();
    my $pi = conn();
    $h->http(poll(bearer('pi')), $pi->{send}, 100);
    $h->tick(100 + $remote_hub::POLL_WAIT - 1);
    ok(!@{$pi->{got}}, "a poll is held until its time");
    $h->tick(100 + $remote_hub::POLL_WAIT);
    is($pi->{got}[0][0], 204, "then it ends with 204");

    # pi is not polling now, but polled lately: the job queues
    my $done;
    $h->submit(project => 'acme/alpha', account => 'acme', tags => ['zigbee'], argv => ['x'], now => 150, done => sub { $done = shift });
    ok(!defined $done, "a job waits for pi, which polled lately");
    $h->tick(150 + $remote_hub::JOB_WAIT - 1);
    ok(!defined $done, "still waiting before JOB_WAIT");
    $h->tick(150 + $remote_hub::JOB_WAIT);
    like($done->{error}, qr/no agent took the job/, "after JOB_WAIT the job is refused");
}
{
    my $h = hub();
    my $pi = conn();
    $h->http(poll(bearer('pi')), $pi->{send}, 300);
    my $done;
    my $id = $h->submit(project => 'acme/alpha', account => 'acme', tags => ['zigbee'], argv => ['x'], timeout => 20, now => 300, done => sub { $done = shift });
    ok(job_of($pi), "pi takes the job");
    $h->tick(300 + 20 + $remote_hub::GRACE - 1);
    ok(!defined $done, "the agent has its timeout and the grace to answer");
    $h->tick(300 + 20 + $remote_hub::GRACE);
    like($done->{error}, qr/did not answer in time/, "after that the job is refused");
    my $c = conn();
    $h->http(poll(bearer('pi')), $c->{send}, 400);
    ok(!$c->{got}[0] || $c->{got}[0][0] != 409, "and the agent is free again");
    $c = conn();
    $h->http(result(bearer('pi'), $id, '{"exit":0}'), $c->{send}, 401);
    is($c->{got}[0][0], 404, "a late answer is refused");
}

# an answer with a huge output is cut
{
    my $h = hub();
    my $pi = conn();
    $h->http(poll(bearer('pi')), $pi->{send}, 100);
    my $done;
    my $id = $h->submit(project => 'acme/alpha', account => 'acme', tags => ['zigbee'], argv => ['x'], timeout => 5, now => 100, done => sub { $done = shift });
    my $big = MIME::Base64::encode_base64('a' x ($remote_hub::MAX_OUT + 10), '');
    $h->http(result(bearer('pi'), $id, $J->encode({exit => 0, output => $big})), conn()->{send}, 101);
    like($done->{output}, qr/\[output cut\]\n\z/, "an output over the cap is cut");
    ok(length($done->{output}) < $remote_hub::MAX_OUT + 30, "to the cap");
}

# --- machines: one credential per machine, its agents per directory ---
{
    my $dir = File::Temp::tempdir(CLEANUP => 1);
    my $file = "$dir/state.json";
    my $h = remote_hub->new(state_file => $file);
    my $t1 = $h->issue_enroll('acme');
    my $m = $h->enroll_machine($t1, 'box', 1000);
    ok($m->{ok}, "an enrollment token makes a machine");
    my $mtok = $m->{token};
    is($m->{machine}, 'box', "and says its name");
    my ($again) = $h->enroll_machine($t1, 'box2', 1000);
    is($again->{status}, 403, "the enrollment token is used once: the second machine is refused");
    my $t2 = $h->issue_enroll('bob');
    is($h->enroll_machine($t2, 'box', 1000)->{status}, 409, "another user's machine of that name: refused");
    is($h->enroll_machine($h->issue_enroll('acme'), 'bad name', 1000)->{status}, 400, "a machine name is checked");

    # the same through the HTTP route: the machine token (not an enrollment token) makes an agent
    my $cr = conn();
    $h->http({method => 'POST', path => '/agents/enroll', body => $J->encode({token => $mtok, name => 'box-http', tags => ['regular']})}, $cr->{send}, 1000);
    is($cr->{got}[0][0], 200, "POST /agents/enroll with a machine token and a name: 200");
    my $a1 = $h->enroll_for_machine('box', 'box-aicli', ['regular'], 1000);
    ok($a1->{ok}, "the machine token makes an agent of its user");
    is_deeply([map {$_->{name}} @{$h->agents_of('acme')}], ['box-aicli', 'box-http'], "the agents are the user's");
    is($h->agents_of('acme')->[0]{machine}, 'box', "and says its machine");
    is($h->agent_of_token($mtok), undef, "a machine token is not an agent's token");
    my $c = conn();
    $h->http({method => 'GET', path => '/agents/poll', headers => {authorization => "Bearer $mtok"}}, $c->{send}, 1000);
    is($c->{got}[0][0], 403, "the machine token is refused on the poll (403)");

    my $a2 = $h->enroll_for_machine('box', 'box-two', ['regular'], 1000);
    ok($a2->{ok}, "the machine makes a second agent (a second directory)");
    my $a1b = $h->enroll_for_machine('box', 'box-aicli', ['regular'], 1000);
    ok($a1b->{ok}, "an offline agent of the user gets a new token");
    isnt($a1b->{token}, $a1->{token}, "and the new token is not the old one");
    my $a1c = $h->enroll_for_machine('box', 'box-aicli', ['regular'], 1000);
    is($a1c->{ok}, 1, "again (offline): ok");

    # the names of other users, of the config and of the internal hosts are taken
    my $bob = $h->issue_enroll('bob');
    my $bagent = $h->enroll($bob, 'bobs', ['regular'], 1000);
    ok($bagent->{ok}, "bob's agent");
    is($h->enroll_for_machine('box', 'bobs', ['regular'], 1000)->{status}, 409, "another user's agent name: taken");
    my $cfg = remote_hub->new(agents => {pi => {tags => ['zigbee'], token_sha256 => hash_of('pi-token-0123456789abcdef'), user => 'acme'}},
        state_file => "$dir/cfg.json");
    $cfg->enroll_machine($cfg->issue_enroll('acme'), 'box', 1000);
    is($cfg->enroll_for_machine('box', 'pi', ['regular'], 1000)->{status}, 409, "an agent of the config: taken");
    my $hm = $h->host_token('acme');
    is($h->enroll_for_machine('box', $hm->{name}, ['regular'], 1000)->{status}, 400, "the internal host's name is no agent name");

    # a connected agent is not replaced
    $h->{seen}{'box-two'} = 1000;
    is($h->enroll_for_machine('box', 'box-two', ['regular'], 1000)->{status}, 409, "a connected agent: stop it first");

    # the project a start announces: kept, cleared by a start without one
    my $tools = $J->encode({tools => []});
    $c = conn();
    $h->http({method => 'POST', path => '/agents/tools', headers => {authorization => "Bearer $a1c->{token}"}, body => $J->encode({tools => [], project => 'alpha'})}, $c->{send}, 1000);
    is($c->{got}[0][0], 200, "the tools with a project: ok");
    is($h->agents_of('acme')->[0]{project}, 'alpha', "agents_of gives the bound project");
    $h->http({method => 'POST', path => '/agents/tools', headers => {authorization => "Bearer $a1c->{token}"}, body => $tools}, $c->{send}, 1000);
    is($h->agents_of('acme')->[0]{project}, undef, "a start without a project clears it");
    $c = conn();
    $h->http({method => 'POST', path => '/agents/tools', headers => {authorization => "Bearer $a1c->{token}"}, body => $J->encode({tools => [], project => 'a/b'})}, $c->{send}, 1000);
    is($c->{got}[0][0], 400, "a bad project name is refused");

    # what the machine has (about, stage 2): kept, cleared by a start without one, each refusal named
    my $good = {os => 'Debian GNU/Linux 13 (trixie)', arch => 'x86_64', cpu => 'AMD RYZEN AI MAX+ 395', cores => 32,
        memory_gb => 125, gpu => ['gfx1151'], programs => ['gcc', 'hipcc'], devices => ['ttyACM0'], version => 'd90028847c0b 2026-12-29'};
    $c = conn();
    $h->http({method => 'POST', path => '/agents/tools', headers => {authorization => "Bearer $a1c->{token}"}, body => $J->encode({tools => [], about => $good})}, $c->{send}, 1000);
    is($c->{got}[0][0], 200, "an about: ok");
    is_deeply($h->agents_of('acme')->[0]{about}, $good, "agents_of gives the about");
    $h->http({method => 'POST', path => '/agents/tools', headers => {authorization => "Bearer $a1c->{token}"}, body => $J->encode({tools => []})}, $c->{send}, 1000);
    is($h->agents_of('acme')->[0]{about}, undef, "a start without an about clears it");
    my @bad = (
        [{nope => 1}, 'an unknown key'],
        [{cores => 'many'}, 'a cores that is not a number'],
        [{memory_gb => 1.5}, 'a memory with a fraction'],
        [{cpu => 'x' x 81}, 'a string of 81 characters'],
        [{os => 'Debian "13"'}, 'a string with a quote'],
        [{gpu => 'gfx1151'}, 'a list that is a string'],
        [{programs => [map {"p$_"} 1 .. 41]}, 'a list of 41 items'],
        [{devices => ['x' x 41]}, 'an item of 41 characters'],
        [{programs => ['gcc;rm']}, 'an item with a semicolon'],
        [{version => ['a']}, 'a string that is a list'],
        [{gpu => [map {'a' x 40} 1 .. 40], programs => [map {'b' x 40} 1 .. 40], devices => [map {'c' x 40} 1 .. 40]}, 'more than 4 KB'],
    );
    for my $case (@bad) {
        $c = conn();
        $h->http({method => 'POST', path => '/agents/tools', headers => {authorization => "Bearer $a1c->{token}"}, body => $J->encode({tools => [], about => $case->[0]})}, $c->{send}, 1000);
        is($c->{got}[0][0], 400, "an about with $case->[1] is refused");
    }
    is_deeply($h->agents_of('acme')->[0]{about}, undef, "a refused about keeps none");
    $h->http({method => 'POST', path => '/agents/tools', headers => {authorization => "Bearer $a1c->{token}"}, body => $J->encode({tools => [], about => $good})}, $c->{send}, 1000);
    my ($ok, $why) = remote_hub::check_about(undef);
    ok(!defined $ok && !defined $why, "no about: none, no reason");
    ($ok, $why) = remote_hub::check_about([1]);
    like($why, qr/object/, "a list is not an about");
    ($ok, $why) = remote_hub::check_about({gpu => ['gfx1151'], cores => 32});
    is_deeply($ok, {gpu => ['gfx1151'], cores => 32}, "a checked about keeps its known keys");
    ($ok) = remote_hub::check_about({gpu => []});
    is_deeply($ok, {gpu => []}, "an empty list is kept as it is");

    # the machines of the user, and the names of its agents
    my $ms = $h->machines_of('acme');
    is_deeply([map {$_->{name}} @$ms], ['box'], "the user's machines");
    is_deeply($ms->[0]{agents}, ['box-aicli', 'box-http', 'box-two'], "with their agents");
    is(scalar(@{$h->machines_of('bob')}), 0, "bob has no machines");

    # a reload keeps machines and their agents
    my $h2 = remote_hub->new(state_file => $file);
    is($h2->machines_of('acme')->[0]{name}, 'box', "the state file keeps the machine over a restart");
    is($h2->enroll_for_machine("box", "box-three", ["regular"], 1000)->{ok}, 1, "and its machine still makes agents");

    # revoking a machine: its agents go with it
    is($h->revoke_machine('bob', 'box')->{ok}, 0, "another user cannot revoke it");
    is($h->revoke_machine('acme', 'box')->{ok}, 1, "the owner revokes the machine");
    is(scalar(@{$h->machines_of('acme')}), 0, "the machine is gone");
    is_deeply([map {$_->{name}} @{$h->agents_of('acme')}], [], "and its agents with it");
    is($h->enroll_for_machine('box', 'box-x', ['regular'], 1000)->{status}, 403, "its token is refused now");
    is_deeply([map {$_->{name}} @{$h->agents_of('bob')}], ['bobs'], "another user's agent stays");
    my $h3 = remote_hub->new(state_file => $file);
    is(scalar(@{$h3->machines_of('acme')}), 0, "the revocation is saved");

    # a state file with no machines (from before) loads
    open(my $ofh, '>', "$dir/old.json") or die $!;
    print {$ofh} $J->encode({enroll => {}, agents => {}});
    close($ofh);
    ok(remote_hub->new(state_file => "$dir/old.json"), "a state file without machines loads");
}

done_testing();
