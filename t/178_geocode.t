#!/usr/bin/perl
# the look-up of a city's place (the page's "look up" next to the city): the request goes to the geocoder
# (ai::geo_url) through the web proxy with an identifying User-Agent, its answer is checked (ai::geo_answer), and
# the page's route (POST /settings/locate) answers when the geocoder does. One look-up at a time, and not two within
# a second; a city only, for a page with an account's session; the city goes nowhere else.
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

use ai;
use ui;
use utils;
use TestAI;

my $html_file = Cwd::abs_path("$FindBin::Bin/../ai/ui/index.html"); # before TestAI::setup changes the directory
my $tmp  = TestAI::setup();
my $root = Cwd::abs_path("$tmp/master");
mkdir $root or die "mkdir: $!";
mkdir "$root/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" or die "mkdir: $!";
$ai::ROOT = $root;
$ui::OUTBOX = [];
$ui::active = undef;
$ui::gate = 'gate-secret';
$ui::token = 'local-token-0123456789abcdef';
$::ORIG_ENV{AI_PROJECT_FILE} = '';

my $JSON = JSON::XS->new->utf8->canonical;
my $NOMINATIM = 'https://nominatim.openstreetmap.org/search?format=jsonv2&limit=1&q=';

# --- the request and the answer -------------------------------------------------------------
{
    is(ai::geo_url('Utrecht'), "${NOMINATIM}Utrecht", 'the search of a city: the open geocoder, its first place');
    is(ai::geo_url("S\x{e3}o Paulo"), "${NOMINATIM}S%C3%A3o%20Paulo", 'the letters are UTF-8, percent-coded');
    is(ai::geo_url('a&b=c/d?'), "${NOMINATIM}a%26b%3Dc%2Fd%3F", 'a mark that means something in a URL is coded');
    {
        local $::ORIG_ENV{AI_GEO_URL} = 'http://geo.test/search';
        like(ai::geo_url('Oslo'), qr{\Ahttp://geo\.test/search\?format=jsonv2&limit=1&q=Oslo\z}, 'AI_GEO_URL names another service');
    }

    my ($c0, $d0) = ai::geo_answer({code => 0, error => 'Could not resolve host'});
    is($c0, 502, 'no answer from the geocoder: 502');
    like($d0->{error}, qr/did not answer: Could not resolve host/, 'with the reason');
    my ($c5, $d5) = ai::geo_answer({code => 503, body => ''});
    is($c5, 502, 'an HTTP error of the geocoder: 502');
    like($d5->{error}, qr/HTTP 503/, 'with its code');
    my ($cj) = ai::geo_answer({code => 200, body => 'not json'});
    is($cj, 502, 'an answer that is not JSON: 502');
    my ($ce, $de) = ai::geo_answer({code => 200, body => '[]'});
    is($ce, 404, 'no place of that name: 404');
    like($de->{error}, qr/no place of that name/, 'with the reason');
    my ($cb) = ai::geo_answer({code => 200, body => '[{"lat":"95","lon":"5"}]'});
    is($cb, 502, 'a latitude out of range: 502, nothing kept');
    my ($cn) = ai::geo_answer({code => 200, body => '[{"lat":"north","lon":"5"}]'});
    is($cn, 502, 'a latitude that is not a number: 502');

    my ($ok_c, $ok) = ai::geo_answer({code => 200, body => $JSON->encode([
        {lat => '52.0907', lon => '5.1214', display_name => 'Utrecht, Nederland'}, {lat => '1', lon => '1'},
    ])});
    is($ok_c, 200, 'a place: 200');
    is_deeply($ok, {lat => '52.0907', lon => '5.1214', name => 'Utrecht, Nederland'},
        'its position to four decimals, and its name (the first place only)');
    my ($num_c, $num) = ai::geo_answer({code => 200, body => '[{"lat":52.09071,"lon":5.12144}]'});
    is_deeply([$num_c, $num->{lat}, $num->{lon}, $num->{name}], [200, '52.0907', '5.1214', ''],
        'a position given as numbers is read the same, and no name is no name');
}

# --- the page: POST /settings/locate ---------------------------------------------------------
sub dispatch {
    my ($m, $path, $h, $body) = @_;
    socketpair(my $a, my $b, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC()) or die "socketpair: $!";
    $a->blocking(0); $b->blocking(0);
    my $cn = {fh => $a, out => '', req => ''};
    ui::_dispatch($cn, $m, $path, {'x-aicli-gate' => 'gate-secret', %{$h // {}}}, $body // '');
    return ($cn, $a, $b);
}
# the answer of a connection, once it is written (the route answers now or on the loop's callback)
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

# the geocoder is a stand-in: each request of the page is kept, and its answer is the test's to give (on_done)
my @asked;
{
    no warnings 'redefine';
    *loop::http = sub { my (%r) = @_; push @asked, \%r; return {} };
}

my $aaa   = {'x-aicli-account' => 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'};
my $bbb   = {'x-aicli-account' => 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'};
my $local = {'x-aicli-gate' => undef, authorization => "Bearer $ui::token"};

{
    my ($code) = reply(dispatch('POST', '/project/new', $aaa, '{"name":"kappa"}'));
    is($code, 200, 'the login makes a project, and the page is on its session');
}

# a look-up: asks the geocoder for the city, the connection waits for the answer
{
    local $::ORIG_ENV{AI_WEB_PROXY} = 'http://proxy.test:3128';
    my ($cn, $a, $b) = dispatch('POST', '/settings/locate', $aaa, '{"city":"Utrecht"}');
    is(scalar @asked, 1, 'a look-up asks the geocoder once');
    my $r = $asked[0];
    is($r->{url}, ai::geo_url('Utrecht'), 'for the city, at the geocoder\'s search');
    is($r->{proxy}, 'http://proxy.test:3128', 'through the web proxy');
    is_deeply($r->{headers}, ['Accept: application/json', 'User-Agent: aicli/1.0'], 'with an identifying User-Agent');
    ok($ui::LOCATE_BUSY, 'the look-up is running');

    my ($busy) = reply(dispatch('POST', '/settings/locate', $aaa, '{"city":"Utrecht"}'));
    is($busy, 429, 'a second look-up while one runs: 429');

    $r->{on_done}->({code => 200, body => $JSON->encode([{lat => '52.0907', lon => '5.1214', display_name => 'Utrecht, Nederland'}])});
    my ($code, $d) = reply($cn, $a, $b);
    is($code, 200, 'the answer of the geocoder comes to the page: 200');
    is_deeply($d, {lat => '52.0907', lon => '5.1214', name => 'Utrecht, Nederland'}, 'with the position and the name');
    ok(!$ui::LOCATE_BUSY, 'and the look-up is no longer running');

    my ($soon, $soon_d) = reply(dispatch('POST', '/settings/locate', $aaa, '{"city":"Oslo"}'));
    is($soon, 429, 'a look-up a moment after the last one: 429');
    like($soon_d->{error}, qr/wait a second/, 'the reason');
    is(scalar @asked, 1, 'and that one is not sent to the geocoder');
}

# the answers that are not a position: the page is told why, and nothing is filled in
sub ask {
    my ($city, $h) = @_;
    $ui::LOCATE_AT = 0; # a second has gone by
    my $n = @asked;
    my ($cn, $a, $b) = dispatch('POST', '/settings/locate', $h // $aaa, $JSON->encode({city => $city}));
    return ($cn, $a, $b, $asked[$n]);
}
{
    my ($cn, $a, $b, $r) = ask('Nowhere');
    $r->{on_done}->({code => 0, error => 'Could not resolve host'});
    my ($code, $d) = reply($cn, $a, $b);
    is($code, 502, 'the geocoder does not answer: 502 to the page');
    like($d->{error}, qr/Could not resolve host/, 'with the reason');

    ($cn, $a, $b, $r) = ask('Nowhere');
    $r->{on_done}->({code => 503, body => ''});
    ($code) = reply($cn, $a, $b);
    is($code, 502, 'an HTTP error of the geocoder: 502');

    ($cn, $a, $b, $r) = ask('Nowhere');
    $r->{on_done}->({code => 200, body => '[]'});
    ($code, $d) = reply($cn, $a, $b);
    is($code, 404, 'no place of that name: 404');
    like($d->{error}, qr/no place of that name/, 'with the reason');

    # the page's connection closed while the look-up ran: nothing is written, the look-up is over
    ($cn, $a, $b, $r) = ask('Gone');
    $cn->{closed} = 1;
    $r->{on_done}->({code => 200, body => '[{"lat":"1","lon":"2"}]'});
    is($cn->{out}, '', 'a connection closed while the look-up ran gets no answer');
    ok(!$ui::LOCATE_BUSY, 'and the look-up is over');
    close($a); close($b);

    # the User-Agent can be named for the service
    {
        local $::ORIG_ENV{AI_GEO_USER_AGENT} = 'my-check/2.0';
        ($cn, $a, $b, $r) = ask('Oslo');
        is_deeply($r->{headers}, ['Accept: application/json', 'User-Agent: my-check/2.0'], 'AI_GEO_USER_AGENT names the User-Agent');
        $r->{on_done}->({code => 0, error => 'no network'});
        reply($cn, $a, $b);
    }
}

# the refusals: nothing is asked of the geocoder
{
    my $n = @asked;
    my ($code, $d) = reply(dispatch('POST', '/settings/locate', $aaa, '{"city":""}'));
    is($code, 400, 'no city: 400');
    like($d->{error}, qr/give a city first/, 'with the reason');
    ($code, $d) = reply(dispatch('POST', '/settings/locate', $aaa, '{"city":"Utrecht<script>"}'));
    is($code, 400, 'a city with marks outside the list: 400');
    like($d->{error}, qr/city:/, 'with the reason');
    ($code) = reply(dispatch('POST', '/settings/locate', $aaa, 'not json'));
    is($code, 400, 'a body that is not an object: 400');
    ($code) = reply(dispatch('POST', '/settings/locate', $bbb, '{"city":"Utrecht"}'));
    is($code, 409, 'another account\'s page: 409, the page has no session of its own');
    ($code) = reply(dispatch('GET', '/settings/locate', $aaa));
    is($code, 405, 'GET: 405');
    is(scalar @asked, $n, 'and no request of any of them went to the geocoder');
}

# the local operator's page looks up for the active session's account too
{
    $ui::LOCATE_AT = 0;
    my ($cn, $a, $b) = dispatch('POST', '/settings/locate', $local, '{"city":"Lagos"}');
    is(scalar @asked > 0 ? $asked[-1]{url} : '', ai::geo_url('Lagos'), 'the local operator\'s page asks for the active session\'s account');
    $asked[-1]{on_done}->({code => 0, error => 'no network'});
    reply($cn, $a, $b);
}

# the page has the look-up button and the time zone field
{
    open(my $fh, '<', $html_file) or die "$html_file: $!";
    my $html = do { local $/; <$fh> };
    close($fh);
    like($html, qr{id="setlocate"}, 'the page has the look-up button, next to the city');
    like($html, qr{fetch\("/settings/locate"}, 'and it asks the route');
    like($html, qr{id="timezone" list="zones"}, 'the page has the time zone field, with the browser\'s list');
}

done_testing();
