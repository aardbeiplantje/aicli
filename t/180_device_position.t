#!/usr/bin/perl
# the device's position: a fix the page got from the browser ("use my position"), kept per account while it is
# fresh. The location tool reports it (first, with the settings' place after it); the system prompt and the chat do
# not have it. The route POST /settings/position keeps it for the account of the page's session, and the page's
# state carries it.
use strict; use warnings;

use Test::More;
use Cwd ();
use Socket ();
use JSON::XS ();
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::UI = 1;
$::ORIG_ENV{AI_PROJECT_FILE} = '';

use ai;
use ui;
use TestAI;

my $tmp  = TestAI::setup();
my $root = Cwd::abs_path("$tmp/master");
mkdir $root or die "mkdir: $!";
mkdir "$root/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" or die "mkdir: $!";
mkdir "$root/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/proj" or die "mkdir: $!";
$ai::ROOT = $root;
$ui::OUTBOX = [];
$ui::active = undef;
$ui::gate = 'gate-secret';
$ui::token = 'local-token-0123456789abcdef';
my $JSON = JSON::XS->new->utf8->canonical;
my $ACC  = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

# --- the fix as it is kept: six decimals, the accuracy whole metres, the rules ------------------
{
    my ($fix) = ai::position_clean({lat => '52.09071234', lon => ' 5.12145 ', accuracy => 20.7});
    is_deeply([$fix->{lat}, $fix->{lon}, $fix->{accuracy}], ['52.090712', '5.121450', 20], 'six decimals, the accuracy in whole metres');
    my ($no_acc) = ai::position_clean({lat => 52.5, lon => 5.5, accuracy => 'good'});
    ok(!defined $no_acc->{accuracy}, 'an accuracy that is not a number is left out');
    my (undef, $e1) = ai::position_clean({lon => '5'});
    like($e1, qr/numbers/, 'no latitude: refused');
    my (undef, $e2) = ai::position_clean({lat => '91', lon => '0'});
    like($e2, qr/lat: a number from -90 to 90/, 'a latitude above 90: refused');
    my (undef, $e3) = ai::position_clean({lat => '0', lon => '181'});
    like($e3, qr/lon: a number from -180 to 180/, 'a longitude above 180: refused');
}

# --- what is kept per account, and how long it is fresh ---------------------------------------
{
    my $now = 1_000_000;
    my ($kept) = ai::position_set($ACC, {lat => '52.0907', lon => '5.1214', accuracy => 12}, $now);
    is($kept->{time}, $now, 'the fix is kept with the server\'s time of it');
    ok(-f "$ai::BASE_DIR/locale/$ACC.position.json", 'in the locale dir, next to the settings of the account');
    ok(!-e "$ai::BASE_DIR/locale/$ACC.json", 'and the settings file is not made by it');

    my $fresh = ai::position_of($ACC, $now + 600);
    is($fresh->{lat}, '52.090700', 'a fix ten minutes old is fresh');
    is($fresh->{accuracy}, 12, 'with its accuracy');
    ok(!defined ai::position_of($ACC, $now + 3601), 'an hour and a second later it is not');
    {
        local $::ORIG_ENV{AI_POSITION_MAX_AGE} = 7200;
        ok(defined ai::position_of($ACC, $now + 3601), 'AI_POSITION_MAX_AGE names the age that counts');
    }
    ok(!defined ai::position_of($ACC, $now - 3600), 'a fix from the future (more than a minute ahead) is not used');
    ok(!defined ai::position_of('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', $now), 'another account has no fix');
    my (undef, $bad) = ai::position_set($ACC, {lat => 'north', lon => '5'}, $now);
    like($bad, qr/lat: a number/, 'a fix that is not valid is not kept');
    is(ai::position_of($ACC, $now + 1)->{time}, $now, 'and the kept one stays');
}

# --- the location tool: the fix first, the settings' place after it ----------------------------
{
    my $proj = "$root/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/proj";
    ai::locale_set($ACC, {city => 'Utrecht', timezone => 'Europe/Amsterdam'});
    ai::position_set($ACC, {lat => '52.09071234', lon => '5.12145', accuracy => 20}, time());
    my ($out) = ai::in_project($proj, sub { ai::execute_tool('location', 'location', []) });
    like($out, qr/^place: lat 52\.090712, lon 5\.121450, from the user's device \(under a minute ago, accuracy 20 m\)$/m,
        'a fresh fix is the place, from the device');
    like($out, qr/^place in the settings: Utrecht$/m, 'and the settings\' place comes after it');
    unlike($out, qr/the user sets/, 'a fix and a zone: nothing more to tell');

    ai::position_set($ACC, {lat => '52.09', lon => '5.12'}, time() - 7200);
    my ($stale) = ai::in_project($proj, sub { ai::execute_tool('location', 'location', []) });
    unlike($stale, qr/from the user's device/, 'a stale fix is not reported');
    like($stale, qr/^place: Utrecht$/m, 'the settings\' place is the place then');

    # the fix is not in the system prompt of a session
    ai::position_set($ACC, {lat => '52.09', lon => '5.12'}, time());
    ai::in_project($proj, sub { ai::init_session('position-prompt') });
    open(my $fh, '<', "$ai::SESSIONS_DIR/position-prompt/chat") or die "chat: $!";
    my ($system) = map {$_->{content}} grep {$_->{role} eq 'system'} map {$::JSON->decode($_)} <$fh>;
    close($fh);
    unlike($system, qr/52\.09|device/, 'the system prompt of a session does not have the fix');
}

# --- the page: POST /settings/position, and the state carries the fix --------------------------
sub dispatch {
    my ($m, $path, $h, $body) = @_;
    socketpair(my $a, my $b, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC()) or die "socketpair: $!";
    $a->blocking(0); $b->blocking(0);
    my $cn = {fh => $a, out => '', req => ''};
    ui::_dispatch($cn, $m, $path, {'x-aicli-gate' => 'gate-secret', %{$h // {}}}, $body // '');
    return ($cn, $a, $b);
}
sub reply {
    my ($cn, $a, $b) = @_;
    my $raw = '';
    for (1 .. 50) {
        my $n = sysread($b, my $buf, 65536);
        if (defined $n and $n > 0) { $raw .= $buf; next }
        last if $cn->{closed} or ($raw =~ m/\r\n\r\n/ and defined $n and $n == 0);
        select(undef, undef, undef, 0.01);
    }
    close($a); close($b);
    my ($code) = $raw =~ m{\AHTTP/1\.1 (\d+)};
    my ($json) = $raw =~ m/\r\n\r\n(.*)\z/s;
    return ($code, eval {JSON::XS->new->decode($json // '')} // {});
}
my $aaa = {'x-aicli-account' => $ACC};
my $bbb = {'x-aicli-account' => 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'};

{
    my ($code) = reply(dispatch('POST', '/project/new', $aaa, '{"name":"kappa"}'));
    is($code, 200, 'the login makes a project, and the page is on its session');

    @$ui::OUTBOX = ();
    my ($c, $d) = reply(dispatch('POST', '/settings/position', $aaa, '{"lat":"52.0907","lon":"5.1214","accuracy":9.4}'));
    is($c, 200, 'POST /settings/position: 200 for the account of the page\'s session');
    # the session's worker has its copy of the account's data (its sandbox may not read the file): it gets the new one
    my @sent = grep {exists $_->[1]{account}} @$ui::OUTBOX;
    is_deeply([map {$_->[0]} @sent], [$ui::active], 'the fix goes to the workers of the account\'s sessions');
    is($sent[0] && $sent[0][1]{account}{position}{lat}, '52.090700', '...in the account\'s data');
    is($d->{position}{lat}, '52.090700', 'the fix comes back, to six decimals');
    is($d->{position}{accuracy}, 9, 'with its accuracy');
    ok(defined $d->{position}{age} && $d->{position}{age} <= 5, 'and its age in seconds, the server\'s clock');

    my $state = ui::_master_state($ACC);
    is($state->{position}{lat}, '52.090700', 'the page\'s state carries the fix of the account');
    is(ui::_master_state('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb')->{position}, undef, 'another account\'s state has none');

    ($c, $d) = reply(dispatch('POST', '/settings/position', $bbb, '{"lat":"1","lon":"2"}'));
    is($c, 409, 'another account\'s page cannot keep a position for the page\'s session: 409');
    ($c, $d) = reply(dispatch('POST', '/settings/position', $aaa, '{"lat":"91","lon":"0"}'));
    is($c, 400, 'a latitude out of range: 400');
    like($d->{error}, qr/lat: a number from -90 to 90/, 'with the reason');
    ($c) = reply(dispatch('POST', '/settings/position', $aaa, 'not json'));
    is($c, 400, 'a body that is not an object: 400');
    ($c) = reply(dispatch('GET', '/settings/position', $aaa));
    is($c, 405, 'GET: 405');
}

done_testing();
