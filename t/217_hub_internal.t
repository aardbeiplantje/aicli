#!/usr/bin/perl
# The broker's hub for the web master (remote_hub.pm, "The internal host"; the mailboxes): host_token makes the
# account's internal host in memory (a new token replaces the old), the internal host is never saved, listed,
# given an exec job or revoked; a name with a leading "_" cannot enroll; an agent's start (its tools) is kept as
# its "started" time; a mailbox read with no offset starts at what is kept, and an offset past the end is 410.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use Digest::SHA ();
use JSON::XS ();
use lib "$FindBin::Bin/..";

use remote_hub;

my $J = JSON::XS->new->canonical(1)->utf8;
my $dir = File::Temp::tempdir(CLEANUP => 1);

my $AGENT_TOKEN = 'agent-token-0123456789abcdef';
sub hash_of { return Digest::SHA::sha256_hex($_[0]) }
sub conn { my @got; return {got => \@got, send => sub { push @got, [@_] }} }
sub bearer { my ($t) = @_; return {authorization => "Bearer $t"} }

my $state = "$dir/state.json";
my $hub = remote_hub->new(state_file => $state, agents => {
    strix => {tags => ['zigbee'], token_sha256 => hash_of($AGENT_TOKEN), user => 'acme'},
});

# host_token: the name, a token that works as a tunnel host, and the tag tunnel
my $h1 = $hub->host_token('acme');
ok($h1->{ok}, 'host_token answers ok');
is($h1->{name}, '_master-acme', 'the internal host is named _master-<account>');
ok(length($h1->{token}) >= 16, 'the token is long enough to be a bearer token');
is($hub->agent_of_token($h1->{token}), '_master-acme', 'the host token names the internal host');

# a new token replaces the old one: the old master is refused from now on
my $h2 = $hub->host_token('acme');
isnt($h2->{token}, $h1->{token}, 'a second host_token gives a new token');
is($hub->agent_of_token($h1->{token}), undef, 'the earlier token stops working');
is($hub->agent_of_token($h2->{token}), '_master-acme', 'the new token works');
my $other = $hub->host_token('globex');
is($other->{name}, '_master-globex', 'another account has its own internal host');

my $bad = $hub->host_token('a/b');
ok(!$bad->{ok}, 'an account name with a slash is refused');

# the internal host is listed for nobody, takes no exec job, cannot be revoked
is_deeply([map {$_->{name}} @{$hub->agents_of('acme')}], ['strix'], 'agents_of lists only the enrolled agents');
is_deeply([map {$_->{name}} @{$hub->tools_of('acme')}], ['strix'], 'tools_of lists only the enrolled agents');
my $r = $hub->revoke('acme', '_master-acme');
ok(!$r->{ok}, 'the internal host cannot be revoked');
my $got;
$hub->submit(account => 'acme', tags => ['tunnel'], project => 'acme/p', argv => ['true'], timeout => 5,
    now => time, done => sub { $got = shift });
ok($got && !$got->{ok}, 'an exec job for the tunnel tag is refused: no agent of acme has it (the host is no agent)');


# enrollment: a name with a leading "_" is refused (its enrollment token comes from issue_enroll)
my $etok = $hub->issue_enroll('acme');
my $e = $hub->enroll($etok, '_master-acme', ['zigbee']);
ok(!$e->{ok}, 'an enrollment cannot take a name beginning with _');
is($e->{status}, 400, 'it is refused as a bad name');
my $e2 = $hub->enroll($etok, 'pi', ['zigbee']);
ok($e2->{ok}, 'an ordinary name enrolls');

# the internal host is not saved: the state file (written by the enrollment) has no _master entry
my $saved = do { open(my $fh, "<", $state) or die "no state: $!"; local $/; JSON::XS->new->decode(<$fh>) };
ok(!exists $saved->{agents}{"_master-acme"}, "the internal host is not in the state file");

# started: the agent's tools announcement is its start; agents_of gives it
my $c2 = conn();
$hub->http({method => 'POST', path => '/agents/tools', headers => bearer($AGENT_TOKEN),
    body => $J->encode({tools => []})}, $c2->{send}, 1000);
my ($pi) = grep {$_->{name} eq 'strix'} @{$hub->agents_of('acme')};
is($pi->{started}, 1000, 'agents_of gives the time of the agent\'s last start (its tools announcement)');
my ($nop) = grep {$_->{name} eq 'pi'} @{$hub->agents_of('acme')};
is($nop->{started}, 0, 'an agent that has not started has started 0');

# mailboxes: a read with no offset starts at what is kept; an offset past the end is 410
my $wr = conn();
$hub->http({method => 'POST', path => '/agents/mail/strix/_ctl/up', headers => bearer($h2->{token}),
    body => $J->encode({data => 'aGVsbG8='})}, $wr->{send}, 1000);
is($wr->{got}[0][0], 200, 'the host writes the agent\'s control mailbox');
is($J->decode($wr->{got}[0][1])->{next}, 5, "the write answers the end offset (5 bytes)");

my $rd = conn();
$hub->http({method => 'GET', path => '/agents/mail/strix/_ctl/up', headers => bearer($AGENT_TOKEN), body => ''},
    $rd->{send}, 1000);
is($rd->{got}[0][0], 200, 'a read with no offset is answered at once when bytes are kept');
my $rj = $J->decode($rd->{got}[0][1]);
is($rj->{data}, 'aGVsbG8=', 'the read with no offset gives what is kept');
is($rj->{next}, 5, 'and its next offset');

my $past = conn();
$hub->http({method => 'GET', path => '/agents/mail/strix/_ctl/up?from=900', headers => bearer($AGENT_TOKEN), body => ''},
    $past->{send}, 1000);
is($past->{got}[0][0], 410, 'an offset past the end is 410 (the hub lost what the reader had)');

my $gone = conn();
$hub->http({method => 'GET', path => '/agents/mail/strix/_ctl/up?from=0', headers => bearer($AGENT_TOKEN), body => ''},
    $gone->{send}, 1000);
is($gone->{got}[0][0], 200, 'an offset inside what is kept is read as before');

done_testing();
