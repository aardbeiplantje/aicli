#!/usr/bin/perl
# the locale of an account: the units (Celsius or Fahrenheit, metric or imperial) and the place (a city, a
# latitude and a longitude), kept per account and told to the model in one line of a session's system prompt.
# A session takes them when it is made (its prompt is made once); the page reads and keeps them through
# /settings, and an account's settings are not shown to, or kept by, another account.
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
use TestAI;

my $tmp  = TestAI::setup();
my $root = Cwd::abs_path("$tmp/master");
mkdir $root or die "mkdir: $!";
mkdir "$root/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" or die "mkdir: $!";
mkdir "$root/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" or die "mkdir: $!";
$ai::ROOT = $root;
$ui::OUTBOX = [];
$ui::active = undef;
$ui::gate = 'gate-secret';
$::ORIG_ENV{AI_PROJECT_FILE} = '';
delete $::ORIG_ENV{AI_ASR_LANGUAGE}; # the speech language's default is en, unless this says otherwise

my $JSON = JSON::XS->new->utf8->canonical;

# --- what is kept: defaults, the rules ------------------------------------------------
{
    my ($s) = ai::locale_clean({});
    is_deeply($s, {temperature => 'celsius', measures => 'metric', timezone => '', city => '', lat => '', lon => '', speech_language => '', thinking => '', vision_model => '', ocr_model => '', agent_model => '', asr_model => ''},
        'the defaults: Celsius, metric, no time zone, no place, the speech language by default');
    my ($f) = ai::locale_clean({temperature => 'Fahrenheit', measures => 'IMPERIAL'});
    is($f->{temperature}, 'fahrenheit', 'the unit is kept in lower case');
    is($f->{measures}, 'imperial', 'and so are the measures');

    my (undef, $e1) = ai::locale_clean({temperature => 'kelvin'});
    like($e1, qr/temperature: celsius or fahrenheit/, 'a temperature unit that is not one of two: refused');
    my (undef, $e2) = ai::locale_clean({measures => 'nautical'});
    like($e2, qr/measures: metric or imperial/, 'measures that are not metric or imperial: refused');
    my (undef, $e3) = ai::locale_clean({city => "Utrecht<script>"});
    like($e3, qr/city:/, 'a city with marks outside the list: refused');
    my (undef, $e4) = ai::locale_clean({city => 'x' x 81});
    like($e4, qr/city:/, 'a city longer than 80 characters: refused');
    my ($c80) = ai::locale_clean({city => 'x' x 80});
    is(length($c80->{city}), 80, 'and one of 80 is kept');
    my ($u) = ai::locale_clean({city => "  S\x{e3}o   Paulo  "});
    is($u->{city}, "S\x{e3}o Paulo", 'a city with letters outside ASCII is kept, the spaces made one');

    my ($pl) = ai::locale_clean({lat => '52.090712', lon => ' 5.1214 '});
    is_deeply([$pl->{lat}, $pl->{lon}], ['52.0907', '5.1214'], 'a place: the coordinates to four decimals');
    my ($num) = ai::locale_clean({lat => 52.0907, lon => 5.1214});
    is($num->{lat}, '52.0907', 'a latitude given as a JSON number is read the same');
    # the speech language of the mic: a code, auto, or '' for the default
    my ($sl) = ai::locale_clean({speech_language => 'NL'});
    is($sl->{speech_language}, 'nl', 'the speech language is kept in lower case');
    my ($sa) = ai::locale_clean({speech_language => ' auto '});
    is($sa->{speech_language}, 'auto', 'auto is kept too');
    my (undef, $esl) = ai::locale_clean({speech_language => 'English'});
    like($esl, qr/speech language: a code/, 'a speech language that is not a code: refused');
    my (undef, $esl2) = ai::locale_clean({speech_language => ['nl']});
    like($esl2, qr/speech language: a code/, 'a speech language that is a list: refused');
    # the thinking of the sessions on default: a level, on, off, a token budget, or '' for the default
    for my $t (['Medium ', 'medium'], ['off', 'off'], ['4000', '4000'], ['', '']) {
        my ($st) = ai::locale_clean({thinking => $t->[0]});
        is($st->{thinking}, $t->[1], "the thinking '$t->[0]' is kept as '$t->[1]'");
    }
    for my $bad ('lots', '-5', '12345678', ['low']) {
        my (undef, $et) = ai::locale_clean({thinking => $bad});
        like($et, qr/thinking: off, on, low/, 'a thinking that is not one of them: refused ('.(ref $bad ? 'a list' : $bad).')');
    }
    my (undef, $e5) = ai::locale_clean({lat => '52.0907'});
    like($e5, qr/go together/, 'a latitude with no longitude: refused');
    my (undef, $e6) = ai::locale_clean({lat => '91', lon => '0'});
    like($e6, qr/lat: a number from -90 to 90/, 'a latitude above 90: refused');
    my (undef, $e7) = ai::locale_clean({lat => '0', lon => '181'});
    like($e7, qr/lon: a number from -180 to 180/, 'a longitude above 180: refused');
    my (undef, $e8) = ai::locale_clean({lat => 'north', lon => '5'});
    like($e8, qr/lat:/, 'a latitude that is not a number: refused');
}

# --- the time zone: a name of the zone database of this machine ------------------------
{
    my ($none) = ai::zone_clean('');
    is($none, '', 'no zone is this machine\'s zone');
    for my $name (qw(Europe/Amsterdam UTC Etc/GMT+1 America/Argentina/Buenos_Aires)) {
        my ($z, $e) = ai::zone_clean($name);
        is($z, $name, "a zone of the database is kept by its name: $name") or diag $e;
    }
    my ($trim) = ai::zone_clean("  Europe/Amsterdam  ");
    is($trim, 'Europe/Amsterdam', 'the spaces around it are not part of it');
    my (undef, $e1) = ai::zone_clean('Mars/Olympus');
    like($e1, qr{no zone named Mars/Olympus on this machine}, 'a zone the machine does not know: refused, not read as UTC');
    my (undef, $e2) = ai::zone_clean('../../etc/passwd');
    like($e2, qr/a name of the time zone database/, 'a path is not a zone');
    my (undef, $e3) = ai::zone_clean('Europe//Amsterdam');
    like($e3, qr/a name of the time zone database/, 'an empty part of a name: refused');
    my (undef, $e4) = ai::zone_clean('Europe');
    like($e4, qr/no zone named Europe/, 'a folder of the database is no zone');
    my (undef, $e5) = ai::zone_clean('x' x 41);
    like($e5, qr/a name of the time zone database/, 'a name longer than 40 characters: refused');
    {
        local $ai::ZONEINFO = "$tmp/no-zoneinfo";
        my (undef, $e6) = ai::zone_clean('UTC');
        like($e6, qr/this machine has no time zone database/, 'without the database no zone is taken');
    }
    my (undef, $e7) = ai::locale_clean({timezone => 'Mars/Olympus'});
    like($e7, qr/timezone: no zone named/, 'settings with a zone the machine does not know: refused, and say so');
    my ($kept) = ai::locale_clean({timezone => 'Europe/Amsterdam'});
    is($kept->{timezone}, 'Europe/Amsterdam', 'the settings keep the zone');

    # a zone the machine has no more (a tzdata update): read as this machine's zone, the rest stays
    mkdir "$ai::BASE_DIR/locale" unless -d "$ai::BASE_DIR/locale";
    ai::spew("$ai::BASE_DIR/locale/cccccccccccccccccccccccccccccccc.json",
        $JSON->encode({timezone => 'Mars/Olympus', city => 'Utrecht'})."\n");
    my $gone = ai::locale_settings('cccccccccccccccccccccccccccccccc');
    is($gone->{timezone}, '', 'a zone the machine has no more is read as this machine\'s zone');
    is($gone->{city}, 'Utrecht', 'and the city is kept');
}

# --- what is stored, per account ----------------------------------------------------
{
    is_deeply(ai::locale_settings('nobody'), {temperature => 'celsius', measures => 'metric', timezone => '', city => '', lat => '', lon => '', speech_language => '', thinking => '', vision_model => '', ocr_model => '', agent_model => '', asr_model => ''},
        'an account with no settings has the defaults');
    my ($s) = ai::locale_set('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        {temperature => 'fahrenheit', measures => 'imperial', timezone => 'Europe/Amsterdam', city => 'Utrecht', lat => '52.0907', lon => '5.1214', speech_language => 'nl', thinking => 'low'});
    ok($s, 'a valid setting is kept');
    ok(-f "$ai::BASE_DIR/locale/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json", 'in the state dir, one file per account');
    is_deeply(ai::locale_settings('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'),
        {temperature => 'fahrenheit', measures => 'imperial', timezone => 'Europe/Amsterdam', city => 'Utrecht', lat => '52.0907', lon => '5.1214', speech_language => 'nl', thinking => 'low', vision_model => '', ocr_model => '', agent_model => '', asr_model => ''},
        'and read back as they were kept');
    is_deeply(ai::locale_settings('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'),
        {temperature => 'celsius', measures => 'metric', timezone => '', city => '', lat => '', lon => '', speech_language => '', thinking => '', vision_model => '', ocr_model => '', agent_model => '', asr_model => ''},
        'the other account is not changed');

    # a save that does not name the thinking (a page of before it was in the settings) keeps it; one that does changes it
    ai::locale_set('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', {temperature => 'fahrenheit', measures => 'imperial', timezone => 'Europe/Amsterdam',
        city => 'Utrecht', lat => '52.0907', lon => '5.1214', speech_language => 'nl'});
    is(ai::locale_settings('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')->{thinking}, 'low', 'a save with no thinking keeps the one there is');
    my $in = {thinking => ''};
    ai::locale_set('dddddddddddddddddddddddddddddddd', $in);
    is_deeply($in, {thinking => ''}, 'the input is not changed');

    my (undef, $bad) = ai::locale_set('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', {temperature => 'kelvin'});
    like($bad, qr/temperature/, 'a setting that is not valid is not kept, and says why');
    is($ai::BASE_DIR ? ai::locale_settings('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')->{temperature} : '', 'fahrenheit',
        'and the kept one stays');

    my (undef, $nofile) = ai::locale_set('../escape', {});
    like($nofile, qr/no account/, 'a name that is not a plain account name: nothing kept');
    ok(!-e "$ai::BASE_DIR/escape.json" && !-e "$ai::BASE_DIR/../escape.json", 'and no file is written outside the locale dir');

    ai::spew("$ai::BASE_DIR/locale/junk.json", "{not json");
    is_deeply(ai::locale_settings('junk'), {temperature => 'celsius', measures => 'metric', timezone => '', city => '', lat => '', lon => '', speech_language => '', thinking => '', vision_model => '', ocr_model => '', agent_model => '', asr_model => ''},
        'a file that is not JSON gives the defaults');
}

# --- the account of a directory ----------------------------------------------------------
{
    is(ai::locale_account("$root/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/gamma"), 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 'a project: its account');
    is(ai::locale_account("$root/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 'the account directory itself');
    ok(!defined ai::locale_account($root), 'the root has no account');
    ok(!defined ai::locale_account("$tmp/elsewhere/x"), 'a directory outside the root has none');
    ok(!defined ai::locale_account("$root/.hidden/x"), 'a name that cannot be an account has none');
}

# --- the line of the system prompt --------------------------------------------------------
{
    my $in_a = "$root/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/gamma";
    mkdir $in_a or die "mkdir: $!";
    my ($line) = ai::in_project($in_a, sub { ai::locale_line() });
    is($line, "The user's locale: Fahrenheit temperatures, imperial measures, time zone Europe/Amsterdam. Location: Utrecht, lat 52.0907, lon 5.1214.\n",
        'the line: the units, the time zone, then the place');
    my ($prompt) = ai::in_project($in_a, sub { ai::prompt_context() });
    like($prompt, qr/\n\n\Q$line\E\z/, 'the prompt ends with the line');

    my $in_b = "$root/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/delta";
    mkdir $in_b or die "mkdir: $!";
    my ($in_b_line) = ai::in_project($in_b, sub { ai::locale_line() });
    is($in_b_line, '', 'an account with the defaults and no place: nothing to tell');
    ai::locale_set('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', {city => 'Lagos'});
    my ($lagos_line) = ai::in_project($in_b, sub { ai::locale_line() });
    is($lagos_line, "The user's locale: Celsius temperatures, metric measures. Location: Lagos.\n",
        'a city alone is the place');
    is(ai::locale_line(), '', 'outside a project the defaults: nothing to tell');
    ai::locale_set('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', {measures => 'imperial'});
    my ($imp_line) = ai::in_project($in_b, sub { ai::locale_line() });
    is($imp_line, "The user's locale: Celsius temperatures, imperial measures.\n", 'one unit that is not the default: it is told');
    ai::locale_set('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', {city => 'Lagos', timezone => 'Europe/Amsterdam'});
    my ($zone_line) = ai::in_project($in_b, sub { ai::locale_line() });
    is($zone_line, "The user's locale: Celsius temperatures, metric measures, time zone Europe/Amsterdam. Location: Lagos.\n",
        'the time zone is told in the line, before the place');
    ai::locale_set('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', {timezone => 'UTC'});
    my ($zone_only) = ai::in_project($in_b, sub { ai::locale_line() });
    is($zone_only, "The user's locale: Celsius temperatures, metric measures, time zone UTC.\n", 'a time zone alone is told too');
    ai::locale_set('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', {city => 'Lagos'});
}

# --- a session takes the settings it is made with; a session made before keeps its prompt -----
{
    my $proj = "$root/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/delta";
    ai::locale_set('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', {temperature => 'fahrenheit', city => 'Utrecht'});
    ai::in_project($proj, sub { ai::init_session('locale-first') });
    my ($first) = map {$_->{content}} grep {$_->{role} eq 'system'} do {
        open(my $fh, '<', "$ai::SESSIONS_DIR/locale-first/chat") or die $!; map {$JSON->decode($_)} <$fh>;
    };
    like($first, qr/The user's locale: Fahrenheit temperatures, metric measures\. Location: Utrecht\.\n\z/,
        'a session made now has the settings in its prompt');

    ai::locale_set('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', {temperature => 'celsius', city => 'Oslo'});
    ai::in_project($proj, sub { ai::init_session('locale-second') });
    my ($second) = map {$_->{content}} grep {$_->{role} eq 'system'} do {
        open(my $fh, '<', "$ai::SESSIONS_DIR/locale-second/chat") or die $!; map {$JSON->decode($_)} <$fh>;
    };
    like($second, qr/Celsius temperatures, metric measures\. Location: Oslo\.\n\z/, 'a session made after a change has the new ones');
    open(my $fh, '<', "$ai::SESSIONS_DIR/locale-first/chat") or die $!;
    my $kept = do { local $/; <$fh> };
    like($kept, qr/Fahrenheit temperatures/, 'and the session made before keeps the prompt it started with');
}

# --- the page: /settings for the account of the active session ----------------------------------
sub call {
    my ($m, $path, $h, $body) = @_;
    socketpair(my $a, my $b, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC()) or die "socketpair: $!";
    $a->blocking(0); $b->blocking(0);
    my $cn = {fh => $a, out => '', req => ''};
    ui::_dispatch($cn, $m, $path, {'x-aicli-gate' => 'gate-secret', %{$h // {}}}, $body // '');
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
my $aaa = {'x-aicli-account' => 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'};
my $bbb = {'x-aicli-account' => 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'};
$ui::token = 'local-token-0123456789abcdef';
my $local = {'x-aicli-gate' => undef, authorization => "Bearer $ui::token"};

{
    # the account's project: its session is the page's active one
    my ($code) = call('POST', '/project/new', $aaa, '{"name":"kappa"}');
    is($code, 200, 'the login makes a project, and the page is on its session');

    ($code, my $d) = call('GET', '/settings', $aaa);
    is($code, 200, 'GET /settings: 200 for the account of the active session');
    is($d->{locale}{temperature}, 'fahrenheit', 'the settings of the account (the ones kept above)');

    ($code, $d) = call('POST', '/settings', $aaa, '{"temperature":"celsius","measures":"metric","city":"Utrecht","lat":"52.0907","lon":"5.1214"}');
    is($code, 200, 'POST /settings: 200');
    is($d->{locale}{temperature}, 'celsius', 'the saved settings come back');
    is($JSON->decode(ai::slurp("$ai::BASE_DIR/locale/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json"))->{city}, 'Utrecht',
        'and are kept for the account');

    ($code, $d) = call('POST', '/settings', $aaa, '{"temperature":"kelvin"}');
    is($code, 400, 'a setting that is not valid: 400');
    like($d->{error}, qr/temperature/, 'with the reason');
    ($code, $d) = call('POST', '/settings', $aaa, '{"timezone":"Mars/Olympus"}');
    is($code, 400, 'a time zone the machine does not know: 400');
    like($d->{error}, qr{no zone named Mars/Olympus}, 'with the reason');
    ($code, $d) = call('POST', '/settings', $aaa, '{"temperature":"celsius","timezone":"Europe/Amsterdam","city":"Utrecht","lat":"52.0907","lon":"5.1214"}');
    is($d->{locale}{timezone}, 'Europe/Amsterdam', 'a time zone is saved with the rest, and comes back');
    ($code) = call('POST', '/settings', $aaa, 'not json');
    is($code, 400, 'a body that is not an object: 400');

    # the speech language is one of the settings: saved with the rest (the whole object, as the page sends it)
    my $place = '"temperature":"celsius","timezone":"Europe/Amsterdam","city":"Utrecht","lat":"52.0907","lon":"5.1214"';
    ($code, $d) = call('POST', '/settings', $aaa, "{$place,\"speech_language\":\"NL\"}");
    is($code, 200, 'the speech language is saved with the rest: 200');
    is($d->{locale}{speech_language}, 'nl', 'in lower case, and it comes back');
    is($d->{locale}{speech_language_default}, 'en', 'with the default, en, for the page\'s placeholder');
    ($code, $d) = call('POST', '/settings', $aaa, "{$place,\"speech_language\":\"auto\"}");
    is($d->{locale}{speech_language}, 'auto', 'auto is a choice too');
    ($code, $d) = call('POST', '/settings', $aaa, "{$place,\"speech_language\":\"English\"}");
    is($code, 400, 'a language that is not a code: 400');
    like($d->{error}, qr/speech language: a code/, '...with the reason');
    ($code, $d) = call('GET', '/state', $aaa);
    is($d->{locale}{speech_language}, 'auto', 'the state carries the choice, and the refused one changed nothing');
    ($code, $d) = call('POST', '/settings', $aaa, "{$place,\"speech_language\":\"\"}");
    is($d->{locale}{speech_language}, '', 'an empty one is the default');
    is(ai::locale_settings('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')->{city}, 'Utrecht', 'and the other settings stay');
    ($code, $d) = call('POST', '/settings', $aaa, "{$place,\"speech_language\":\"nl\"}");

    # the thinking of the sessions on default: saved with the rest, its default (AI_THINKING) comes with it
    {
        local $::ORIG_ENV{AI_THINKING} = 'Medium';
        @$ui::OUTBOX = ();
        ($code, $d) = call('POST', '/settings', $aaa, "{$place,\"speech_language\":\"nl\",\"thinking\":\"High\"}");
        is($code, 200, 'the thinking is saved with the rest: 200');
        my @sent = grep {exists $_->[1]{account}} @$ui::OUTBOX;
        is_deeply([map {$_->[0]} @sent], [$ui::active], 'and sent to the workers of the account\'s sessions (the page\'s session)');
        is($sent[0] && $sent[0][1]{account}{settings}{thinking}, 'high', '...the settings as kept');
        is($d->{locale}{thinking}, 'high', 'in lower case, and it comes back');
        is($d->{locale}{thinking_default}, 'medium', 'with the default, AI_THINKING, for the page');
    }
    ($code, $d) = call('GET', '/settings', $aaa);
    is($d->{locale}{thinking_default}, '', 'no AI_THINKING: the default is the server\'s (empty)');
    ($code, $d) = call('POST', '/settings', $aaa, "{$place,\"speech_language\":\"nl\",\"thinking\":\"lots\"}");
    is($code, 400, 'a thinking that is not one of them: 400');
    like($d->{error}, qr/thinking: off, on, low/, '...with the reason');
    is(ai::locale_settings('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')->{thinking}, 'high', 'and the kept one stays');
    ($code, $d) = call('POST', '/settings', $aaa, "{$place,\"speech_language\":\"nl\",\"thinking\":\"\"}");
    is($d->{locale}{thinking}, '', 'an empty one is the default');

    # the page saves a field the moment it changes: a POST of that field alone keeps the others as they are kept
    @$ui::OUTBOX = ();
    ($code, $d) = call('POST', '/settings', $aaa, '{"thinking":"off"}');
    is($code, 200, 'one field alone: 200');
    is($d->{locale}{thinking}, 'off', 'it is saved');
    is_deeply([@{$d->{locale}}{qw(temperature timezone city lat lon speech_language)}],
        ['celsius', 'Europe/Amsterdam', 'Utrecht', '52.0907', '5.1214', 'nl'], '...and the others stay as they were');
    is(scalar(grep {exists $_->[1]{account}} @$ui::OUTBOX), 1, 'the workers of the account get the settings');
    ($code, $d) = call('POST', '/settings', $aaa, '{"measures":"imperial"}');
    is($d->{locale}{measures}, 'imperial', 'another field alone');
    is($d->{locale}{thinking}, 'off', '...keeps the one saved before it');
    ($code, $d) = call('POST', '/settings', $aaa, '{"lat":"","lon":""}');
    is($code, 200, 'the position emptied (both together): 200');
    is_deeply([@{$d->{locale}}{qw(lat lon city)}], ['', '', 'Utrecht'], '...and the city stays');
    ($code, $d) = call('POST', '/settings', $aaa, '{"lat":"51.0543"}');
    is($code, 400, 'a latitude with no longitude kept: 400');
    like($d->{error}, qr/lat and lon go together/, '...with the reason');
    ($code, $d) = call('POST', '/settings', $aaa, '{"city":"Ghent","lat":"51.0543","lon":"3.7174"}');
    is_deeply([@{$d->{locale}}{qw(city lat lon measures)}], ['Ghent', '51.0543', '3.7174', 'imperial'],
        'a look-up saves the city and its position, the rest stays');
    ($code, $d) = call('POST', '/settings', $aaa, '{}');
    is($code, 200, 'an empty object changes nothing: 200');
    is($d->{locale}{city}, 'Ghent', '...the settings as they are');
    ($code, $d) = call('POST', '/settings', $aaa, "{$place,\"measures\":\"metric\",\"thinking\":\"\"}");
    is($d->{locale}{city}, 'Utrecht', 'the whole object still saves all of them');

    ($code, $d) = call('GET', '/state', $aaa);
    is($d->{locale}{city}, 'Utrecht', 'the page state carries the account\'s settings');

    ($code, $d) = call('GET', '/settings', $local);
    is($d->{locale}{city}, 'Utrecht', 'the local operator sees the settings of the active project\'s account');

    ($code, $d) = call('GET', '/settings', $bbb);
    is($code, 200, 'another account: 200 with no settings');
    ok(!defined $d->{locale}, 'and none: the active session is not its own');
    ($code, $d) = call('POST', '/settings', $bbb, '{"city":"Lagos"}');
    is($code, 409, 'another account cannot keep settings for the page\'s session: 409');
    is($JSON->decode(ai::slurp("$ai::BASE_DIR/locale/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json"))->{city}, 'Utrecht',
        'and the account\'s settings are not changed');

    ($code) = call('PUT', '/settings', $aaa, '{}');
    is($code, 405, 'only GET and POST');
}

done_testing();
