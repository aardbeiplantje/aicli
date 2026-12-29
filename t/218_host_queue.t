#!/usr/bin/perl
# the master's host of an account (ui.pm _host_for): one host_token request in flight per account, the others
# wait for its answer and are called back with it. A second token would replace the first one the host keeps.
# The broker is a stand-in (ui::BROKER_ASK) that keeps its callbacks until the test answers them.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";

$::DEBUG = 0;
use ai;
use utils;
use ui;
use remote_tunnel ();

# the host does not poll here: starting it is not what this checks
{ no warnings 'redefine'; *remote_tunnel::host::start = sub { return $_[0] } }

$ui::AGENT_URL = 'http://127.0.0.1:9';
$ai::MAIN_ENDPOINT = 'http://127.0.0.1:8';

my $account = 'a' x 32;
my (@asked, @answers);
$ui::BROKER_ASK = sub { my ($req, $cb) = @_; push @asked, $req; push @answers, $cb };

# three callers while the first request is in flight
my @got;
ui::_host_for($account, sub { push @got, [@_] }) for 1 .. 3;
is(scalar(@asked), 1, "one host_token request for three callers");
is($asked[0]{op}, 'host_token', "the request is host_token");
is($asked[0]{user}, $account, "for the account");
is(scalar(@got), 0, "the callers wait for the answer");

# the answer comes: all three are called back, none with an error
$answers[0]->({ok => JSON::XS::true(), token => 'tok-1'});
is(scalar(@got), 3, "all three waiting callers are called back");
ok(!grep({ defined $_->[0] } @got), "without an error");
ok($ui::HOST{$account} && $ui::HOST{$account}{token} eq 'tok-1', "the host keeps the first token");

# a later caller is answered at once, with no new request
my @late;
ui::_host_for($account, sub { push @late, [@_] });
is(scalar(@asked), 1, "no second request once the host is up");
is(scalar(@late), 1, "a later caller is called back at once");

# a failed request: its waiting callers get the error, and the next caller asks again
my $other = 'b' x 32;
my @err;
@asked = (); @answers = ();
ui::_host_for($other, sub { push @err, [@_] }) for 1 .. 2;
is(scalar(@asked), 1, "one request for two callers of another account");
$answers[0]->({ok => JSON::XS::false(), error => 'no such account'});
is(scalar(@err), 2, "both callers are called back");
ok((grep { defined $_->[0] and $_->[0] eq 'no such account' } @err) == 2, "with the broker's error");
ok(!$ui::HOST{$other}, "no host for it");

my @again;
ui::_host_for($other, sub { push @again, [@_] });
is(scalar(@asked), 2, "the next caller asks again");

done_testing();
