#!/usr/bin/perl
# The two-step login set up on the page (auth.pl): GET /auth/me says who the session is, whether the account
# has a second step and whether its sign-in is recent; POST /auth/totp/setup makes a secret with its QR code,
# kept only by POST /auth/totp/confirm when the app's code is right. A set-up needs a sign-in of the last
# AI_AUTH_FRESH seconds (a stolen session is an old sign-in), and an account with a second step has none.
# The QR code is a stand-in here (qrencode is not needed); the codes are made with the same secret.
use strict; use warnings;

use Test::More;
# auth.pl keeps the two-step secrets encrypted with Crypt::Rijndael (its image has libcrypt-rijndael-perl)
plan skip_all => "Crypt::Rijndael is not installed (the Debian package libcrypt-rijndael-perl)" unless eval {require Crypt::Rijndael; 1};
use FindBin;
use File::Temp ();
use Crypt::OpenSSL::RSA ();

require "$FindBin::Bin/../auth.pl";
no strict 'vars'; no warnings 'once';

my $dir = File::Temp::tempdir("aicli_setup_XXXXXX", TMPDIR => 1, CLEANUP => 1);
local $ENV{AI_AUTH_TOTP} = "$dir/totp.json";
local $ENV{AI_AUTH_TOTP_KEY} = '0123456789abcdef' x 4; # a test key, not a secret
local $ENV{AI_AUTH_REVOKED} = "$dir/revoked.json";
local $ENV{AI_AUTH_THROTTLE} = "$dir/throttle.json";
local $ENV{AI_AUTH_EMAILS} = "$dir/emails.json";
local $ENV{AI_AUTH_STATE} = "$dir/state";
local $ENV{AI_AUTH_FRESH};   # the default (300 s) unless a case sets it
local *qr_svg = sub { my ($text) = @_; return "<svg>$text</svg>" }; # no qrencode needed

my $rsa = Crypt::OpenSSL::RSA->generate_key(2048);
my $NOW = 1_800_000_000;

# a session's token: the login was at $ses (default now), for the account $user
sub token_for {
    my (%o) = @_;
    return jwt_create($rsa, $o{user} // 'dana', [], 3600, $NOW, $o{ses} // $NOW, new_sid());
}

sub req_as {
    my ($method, $target, $token, $body, $now) = @_;
    my $cookie = defined $token ? "Cookie: $COOKIE=$token\r\n" : '';
    my $len    = defined $body ? "Content-Length: ".length($body)."\r\n" : '';
    my $raw = "$method $target HTTP/1.1\r\nHost: ai.example.test\r\n$cookie$len\r\n".($body // '');
    return handle($rsa, parse_request($raw), $now // $NOW);
}

sub json_of { my ($r) = @_; return JSON::XS->new->decode($r->[2]) }

# --- GET /auth/me -------------------------------------------------------------------------------------
{
    my $r = req_as('GET', '/auth/me', undef);
    is($r->[0], 401, 'me: no login, no answer about the account');
    my $fresh = token_for();
    $r = req_as('GET', '/auth/me', $fresh);
    is($r->[0], 200, 'me: a session answers 200');
    my $me = json_of($r);
    is($me->{user}, 'dana', 'me: the account of the session');
    ok(!$me->{totp}, 'me: no second step yet');
    ok($me->{fresh}, 'me: a sign-in of now is recent');
    my $old = token_for(ses => $NOW - 3600);
    $me = json_of(req_as('GET', '/auth/me', $old));
    ok(!$me->{fresh}, 'me: a sign-in an hour old is not recent');
    ok(!$me->{totp}, 'me: and the account still has no second step');
    my $fast = do { local $ENV{AI_AUTH_FRESH} = 60; json_of(req_as('GET', '/auth/me', token_for(ses => $NOW - 120))) };
    ok(!$fast->{fresh}, 'me: AI_AUTH_FRESH is the limit (120 s old with 60 s allowed: not recent)');
}

# --- no AI_AUTH_TOTP_KEY: the set-up is not offered (503), and nothing is kept --------------------------
{
    local $ENV{AI_AUTH_TOTP_KEY};
    my $r = req_as('POST', '/auth/totp/setup', token_for(), '');
    is($r->[0], 503, 'setup with no AI_AUTH_TOTP_KEY: 503');
    ok(!exists $TOTP_PENDING{dana}, 'setup with no key keeps no secret');
    $r = req_as('POST', '/auth/totp/confirm', token_for(), '{"code":"123456"}');
    is($r->[0], 503, 'confirm with no AI_AUTH_TOTP_KEY: 503');
}

# --- POST /auth/totp/setup ----------------------------------------------------------------------------
my ($setup, $secret_raw);
{
    my $r = req_as('POST', '/auth/totp/setup', undef, '');
    is($r->[0], 401, 'setup: no login, no secret');

    $r = req_as('POST', '/auth/totp/setup', token_for(ses => $NOW - 3600), '');
    is($r->[0], 403, 'setup: a sign-in that is not recent is refused');
    like($r->[2], qr/sign in again first/, 'setup: the refusal says to sign in again');
    ok(!exists $TOTP_PENDING{dana}, 'setup: a refused set-up keeps nothing');

    $r = req_as('POST', '/auth/totp/setup', token_for(), '');
    is($r->[0], 200, 'setup: a recent sign-in gets a secret');
    $setup = json_of($r);
    like($setup->{url}, qr{\Aotpauth://totp/aicli:dana\?secret=[A-Z2-7]+&issuer=aicli\z}, 'setup: the otpauth link, for the account');
    is($setup->{secret}, (split /secret=|&/, $setup->{url})[1], 'setup: the secret to type is the one in the link');
    like($setup->{svg}, qr/<svg>/, 'setup: the QR code (as SVG)');
    is($setup->{ttl}, 600, 'setup: the set-up lasts ten minutes');
    my ($cc) = map { $_->[1] } grep { $_->[0] eq 'Cache-Control' } @{ $r->[1] };
    is($cc, 'no-store', 'setup: the answer is not cached');
    $secret_raw = base32_decode($setup->{secret});
    is(length($secret_raw), 20, 'setup: a 20-byte secret');
    ok(!totp_enrolled('dana'), 'setup: nothing is kept before the app\'s code is confirmed');
}

# --- POST /auth/totp/confirm --------------------------------------------------------------------------
my $code_now = sprintf('%06d', hotp($secret_raw, int($NOW / $TOTP_STEP), $TOTP_DIGITS));
{
    my $r = req_as('POST', '/auth/totp/confirm', undef, '{"code":"000000"}');
    is($r->[0], 401, 'confirm: no login');

    $r = req_as('POST', '/auth/totp/confirm', token_for(ses => $NOW - 3600), qq({"code":"$code_now"}));
    is($r->[0], 403, 'confirm: an old sign-in cannot keep the secret, even with the right code');
    ok(!totp_enrolled('dana'), 'confirm: and nothing is kept');

    $r = req_as('POST', '/auth/totp/confirm', token_for(user => 'nobody'), qq({"code":"$code_now"}));
    is($r->[0], 400, 'confirm: another account has no set-up under way');

    my $wrong = sprintf('%06d', (int($code_now) + 1) % 1_000_000);
    $r = req_as('POST', '/auth/totp/confirm', token_for(), qq({"code":"$wrong"}));
    is($r->[0], 401, 'confirm: a wrong code is refused');
    like($r->[2], qr/not the code the app shows now/, 'confirm: and the answer says so');
    ok(!totp_enrolled('dana'), 'confirm: a wrong code keeps nothing');
    ok(exists $TOTP_PENDING{dana}, 'confirm: the set-up is still under way after a wrong code');

    $r = req_as('POST', '/auth/totp/confirm', token_for(), '{"code":12345}');
    is($r->[0], 401, 'confirm: a code of five digits is refused');

    $r = req_as('POST', '/auth/totp/confirm', token_for(), qq({"code":"$code_now"}));
    is($r->[0], 200, 'confirm: the app\'s right code keeps the secret');
    ok(totp_enrolled('dana'), 'confirm: the account has a second step now');
    my $mode = (stat "$dir/totp.json")[2] & 07777;
    is(sprintf('%o', $mode), '600', 'confirm: the secrets file is 0600');
    ok(!exists $TOTP_PENDING{dana}, 'confirm: the set-up is done (nothing pending)');
    is(json_of($r)->{totp}, 1, 'confirm: the answer says the second step is on');
}

# --- after the set-up ---------------------------------------------------------------------------------
{
    my $me = json_of(req_as('GET', '/auth/me', token_for()));
    ok($me->{totp}, 'me: the second step is on for the account now');

    my $again = req_as('POST', '/auth/totp/setup', token_for(), '');
    is($again->[0], 409, 'setup: an account with a second step gets no new one here');
    my $confirm = req_as('POST', '/auth/totp/confirm', token_for(), qq({"code":"$code_now"}));
    is($confirm->[0], 409, 'confirm: and nothing to confirm either');

    my $qr = req_as('POST', '/auth/qr/new', token_for());
    is($qr->[0], 200, 'the other-device login works once the second step is on');
}

# --- a set-up that ran out --------------------------------------------------------------------------
{
    my $r = req_as('POST', '/auth/totp/setup', token_for(user => 'daemon'), '');
    is($r->[0], 200, 'setup for daemon (no second step yet)');
    my $late = do { my $s = json_of($r); my $raw = base32_decode($s->{secret}); sprintf('%06d', hotp($raw, int(($NOW + 601) / $TOTP_STEP), $TOTP_DIGITS)) };
    # the sign-in is recent at that time too (its login is at that moment), so only the set-up's age is tested
    $r = req_as('POST', '/auth/totp/confirm', token_for(user => 'daemon', ses => $NOW + 601), qq({"code":"$late"}), $NOW + 601);
    is($r->[0], 400, 'confirm: a set-up of ten minutes and more is gone');
    ok(!totp_enrolled('daemon'), 'confirm: and nothing is kept');
}

done_testing();
