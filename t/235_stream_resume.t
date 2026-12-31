#!/usr/bin/perl
# the event stream goes on after a cut connection: the events kept with their IDs, what a page missed (pieces of one text joined,
# only what its account sees), an ID that is not known any more (the whole chat then), and the running answer for a page that
# opens the chat in the middle of a turn
use strict; use warnings;

use Test::More;
use FindBin;
use JSON::XS ();
use Socket ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::UI = 1;
use ai;
use ui;
use TestAI;
use SSE;
TestAI::setup();

my $A = 'a' x 32; my $B = 'b' x 32;
sub client {
    my ($acct) = @_;
    socketpair(my $a, my $b, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0) or die "socketpair: $!";
    $a->blocking(0); $b->blocking(0);
    return {cn => {fh => $a, out => '', account => $acct}, peer => $b};
}
sub got { my ($c) = @_; my $r = ''; while (my $n = sysread($c->{peer}, my $buf, 65536)) { $r .= $buf } return $r }
sub ids { return $_[0] =~ m/^id: (\S+)$/mg }
sub events { my $s = shift; return [map {[$_->[0], JSON::XS::decode_json($_->[1])]} SSE::take(\$s)] }

my $c = client($A);
@ui::clients = ($c->{cn});
ui::publish(tool => {text => 'one'}, project => "$A/p");
my ($first) = ids(got($c));
like($first, qr/\A[0-9a-f]+-\d+\z/, 'an event has its ID');
is(ui::_ev_missed($A, $first), '', 'nothing missed after the last event');

# the connection is gone: the events go on being kept
@ui::clients = (); $ui::EV_LEFT = time();
ui::publish(think => {text => "caf\x{e9} "}, project => "$A/p");
ui::publish(think => {text => 'two'}, project => "$A/p");
ui::publish(tool => {text => 'secret'}, project => "$B/p");
ui::publish(text => {text => 'x'}, project => "$A/p");
ui::publish(text => {text => 'y'}, project => "$A/p");
ui::publish(usage => {text => 'u'}, project => "$A/p");
is_deeply(events(ui::_ev_missed($A, $first)), [[think => {text => "caf\x{e9} two"}], [text => {text => 'xy'}], [usage => {text => 'u'}]],
    'what was missed, in order, the pieces of a text as one, nothing of another account');
is_deeply([grep {$_->[1]{text} eq 'secret'} @{events(ui::_ev_missed($B, $first))}], [[tool => {text => 'secret'}]], 'the other account gets its own');

# not known: another start, a number that did not come yet, no ID, garbage, too old, too much
(my $other = $first) =~ s/\A[0-9a-f]+/abc/;
(my $future = $first) =~ s/\d+\z/999999/;
is(ui::_ev_missed($A, $_), undef, 'the whole chat for: '.($_ // 'no ID')) for $other, $future, undef, '', "x\ny", '1-';
{
    local $ui::EV_REPLAY = 20;
    is(ui::_ev_missed($A, $first), undef, 'the whole chat when more was missed than is sent again');
}
{
    local $ui::EV_MAX = 300;
    ui::publish(text => {text => 'z' x 100}, project => "$A/p") for 1 .. 5;
    is(ui::_ev_missed($A, $first), undef, 'the whole chat when the events are not kept any more');
    ok(scalar(@ui::EV) <= 4, 'what is kept has its limit');
}
# nobody reads for a long time: nothing is kept
$ui::EV_LEFT = time() - 10 * $ui::EV_KEEP;
my $last = "$ui::EV_BOOT-$ui::EV_ID";
ui::publish(text => {text => 'gone'}, project => "$A/p");
is(scalar(@ui::EV), 0, 'no page for a long time: nothing kept');
is(ui::_ev_missed($A, $last), undef, 'and a page of before gets the whole chat');

# the running answer
is_deeply([ui::_turn_events('s')], [], 'no turn: nothing');
ui::_turn_note('s', text => {text => 'stray'});
is_deeply([ui::_turn_events('s')], [], 'a text outside a turn is not kept');
ui::_turn_note('s', turn => {state => 'start'});
ui::_turn_note('s', wait => {text => 'waiting'});
is_deeply([ui::_turn_events('s')], [[turn => {state => 'start'}], [wait => {text => 'waiting'}]], 'a turn that waits');
ui::_turn_note('s', think => {text => 'a'}); ui::_turn_note('s', think => {text => 'b'}); ui::_turn_note('s', text => {text => 'c'});
is_deeply([ui::_turn_events('s')], [[turn => {state => 'start'}], [think => {text => 'ab'}], [text => {text => 'c'}]], 'what it thought and said');
ui::_turn_note('s', tool => {text => 'bash'});
is_deeply([ui::_turn_events('s')], [[turn => {state => 'start'}]], 'after a tool call the chat has it');
ui::_turn_note('s', turn => {state => 'end'});
is_deeply([ui::_turn_events('s')], [], 'the turn is over');

done_testing();
