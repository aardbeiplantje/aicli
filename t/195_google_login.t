#!/usr/bin/perl
# auth.pl: the sign-in with Google. A Google login is for the account whose stored address is the one
# Google verified (case does not matter); Google's own two-step is its second step, so no TOTP code is
# asked for it. The ID token is checked: Google's signature with the keys it publishes, the issuer, the
# client ID, the nonce, the expiry, the verified address. The state is used once, and a refusal makes no
# session. Google is not reached here: the https calls are a stub, and the curl runner is tested with a
# stand-in curl on the PATH. The accounts are 'daemon' and 'nobody' (their system accounts are not
# changed: usermod is a stub here).
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use Crypt::OpenSSL::RSA ();
use MIME::Base64 ();
use JSON::XS ();

BEGIN {
    plan skip_all => 'needs the accounts daemon and nobody' unless getpwnam('daemon') and getpwnam('nobody');
}

require "$FindBin::Bin/../auth.pl";
no strict 'vars'; no warnings 'once'; # the globals of auth.pl and the stubs below

my $dir = File::Temp::tempdir("aicli_google_XXXXXX", TMPDIR => 1, CLEANUP => 1);
local $ENV{AI_AUTH_EMAILS} = "$dir/emails.json";
local $ENV{AI_AUTH_THROTTLE} = "$dir/throttle.json";
local $ENV{AI_AUTH_REVOKED} = "$dir/revoked.json";
local $ENV{AI_AUTH_TOTP} = "$dir/totp.json";
local $ENV{AI_AUTH_TOTP_KEY} = '0123456789abcdef' x 4; # a test key, not a secret
local $ENV{AI_AUTH_STATE} = "$dir/state";
local $ENV{AI_AUTH_GOOGLE_CLIENT_ID} = 'test-client.apps.googleusercontent.com';
local $ENV{AI_AUTH_GOOGLE_SECRET} = 'the-secret';
local $ENV{AI_AUTH_GOOGLE_REDIRECT} = 'https://ai.example.test/auth/google/callback';
local $RUN = sub { 0 }; # no usermod: ensure_account_id fails inside its eval, the system is not changed

my $CLIENT = 'test-client.apps.googleusercontent.com';
my $DANA   = 'dana@example.org';
my $NOW    = 1_800_000_000;
my $rsa    = Crypt::OpenSSL::RSA->generate_key(2048); # the auth service's key (its tokens)
my $gkey   = Crypt::OpenSSL::RSA->generate_key(2048); # Google's key, as Google would sign with it
my $other  = Crypt::OpenSSL::RSA->generate_key(2048); # a key that is not Google's

sub b64_int {
    my ($bi) = @_;
    my $h = $bi->to_hex;
    $h = "0$h" if length($h) % 2;
    return MIME::Base64::encode_base64url(pack('H*', $h));
}
my ($gn, $ge) = $gkey->get_key_parameters;
my $JWKS = $JSON->encode({ keys => [ { kty => 'RSA', kid => 'k1', alg => 'RS256', use => 'sig',
                                       n => b64_int($gn), e => b64_int($ge) } ] });

# the https stub: the token endpoint answers what the test sets, the keys endpoint Google's keys
our $TOKEN_ANSWER = sub { (500, '') };
my @sent;
local $HTTPS = sub {
    my ($method, $url, $form) = @_;
    push @sent, [$method, $url, $form];
    return $TOKEN_ANSWER->() if $url eq $GOOGLE_TOKEN;
    return (200, $JWKS) if $url eq $GOOGLE_KEYS;
    return (404, '');
};

sub sign_rs256 {
    my ($key, $data) = @_;
    $key->use_sha256_hash();
    $key->use_pkcs1_padding() if $key->can('use_pkcs1_padding');
    return $key->sign($data);
}

# a Google ID token: the claims that are right unless the test changes them
sub id_token {
    my (%o) = @_;
    my %claims = (
        iss => 'https://accounts.google.com', aud => $CLIENT, exp => $NOW + 3600, iat => $NOW,
        nonce => $o{nonce}, email => $DANA, email_verified => JSON::XS::true,
        %{ $o{claims} // {} },
    );
    delete $claims{$_} for @{ $o{drop} // [] };
    my $head = MIME::Base64::encode_base64url($JSON->encode({ alg => $o{alg} // 'RS256', kid => $o{kid} // 'k1', typ => 'JWT' }));
    my $body = MIME::Base64::encode_base64url($JSON->encode(\%claims));
    my $sig  = sign_rs256($o{key} // $gkey, "$head.$body");
    return "$head.$body.".MIME::Base64::encode_base64url($sig);
}

sub req_get {
    my ($target) = @_;
    return parse_request("GET $target HTTP/1.1\r\nHost: ai.example.test\r\n\r\n");
}

# /auth/google/start: the answer and the parameters of its redirect
sub start {
    my $r = handle($rsa, req_get('/auth/google/start'), $NOW);
    my ($loc) = map { $_->[1] } grep { $_->[0] eq 'Location' } @{ $r->[1] };
    my %q;
    if (defined $loc) {
        my ($query) = $loc =~ m/\?(.*)\z/;
        %q = map { split /=/, $_, 2 } split /&/, $query // '';
    }
    return ($r, \%q);
}

sub callback {
    my ($query) = @_;
    return handle($rsa, req_get("/auth/google/callback?$query"), $NOW);
}

# a whole sign-in: the start, then Google's answer with a token made with the given options
sub sign_in {
    my (%o) = @_;
    my ($r, $q) = start();
    my $tok = id_token(nonce => $q->{nonce}, %o);
    local $TOKEN_ANSWER = $o{answer} // sub { (200, $JSON->encode({ id_token => $tok })) };
    return (callback("code=abc123&state=$q->{state}"), $q);
}

sub session_token_of {
    my ($r) = @_;
    my ($c) = map { $_->[1] } grep { $_->[0] eq 'Set-Cookie' } @{ $r->[1] };
    return undef unless defined $c;
    my ($t) = $c =~ m/\Q$COOKIE\E=([^;]+)/;
    return $t;
}

# a user command: its output and its error, the command is not run in the test's own output
sub run_cmd {
    my @args = @_;
    my ($out, $ok, $err) = ('', 0, '');
    {
        local *STDOUT;
        open(STDOUT, '>', \$out) or die "no buffer: $!";
        $ok = eval { user_command(@args); 1 };
        $err = $@;
    }
    return ($ok, $out, $err);
}

ok(google_configured(), 'configured: the client, the secret and the redirect are set');

# --- the start -----------------------------------------------------------------------------------
{
    my ($r, $q) = start();
    is($r->[0], 302, 'start: a redirect');
    my ($loc) = map { $_->[1] } grep { $_->[0] eq 'Location' } @{ $r->[1] };
    like($loc, qr/\A\Q$GOOGLE_AUTH\E\?/, 'start: the redirect goes to Google');
    is($q->{client_id}, $CLIENT, 'start: the client ID');
    is($q->{redirect_uri}, 'https%3A%2F%2Fai.example.test%2Fauth%2Fgoogle%2Fcallback', 'start: the callback, escaped');
    is($q->{scope}, 'openid%20email', 'start: the openid and email scopes');
    is($q->{response_type}, 'code', 'start: the code flow');
    like($q->{state}, qr/\A[A-Za-z0-9_-]{30,}\z/, 'start: a state');
    like($q->{nonce}, qr/\A[A-Za-z0-9_-]{30,}\z/, 'start: a nonce');
    ok(exists $OAUTH_STATE{Digest::SHA::sha256_hex($q->{state})}, 'start: the state is kept, by its hash');
}

# --- the callback's refusals before any token ------------------------------------------------------
{
    is(callback('code=abc&state=never-made')->[0], 400, 'callback: a state that was never made is refused');
    my ($r0, $q0) = start();
    is(callback("state=$q0->{state}")->[0], 400, 'callback: no code is refused');
    is(callback("error=access_denied&state=$q0->{state}")->[0], 403, 'callback: Google said no is refused');
    # the state is still good: a valid token gets to the account check (no account has the address yet)
    local $TOKEN_ANSWER = sub { (200, $JSON->encode({ id_token => id_token(nonce => $q0->{nonce}) })) };
    is(callback("code=abc123&state=$q0->{state}")->[0], 403, 'callback: the state of that start still works after the refusals');
}

# --- the sign-in that checks out -----------------------------------------------------------------
{
    my $clean = email_set('daemon', 'Dana@Example.ORG');
    is($clean, $DANA, 'user email: the address is kept in lower case');
    my ($r, $q) = sign_in(claims => { email => 'DANA@example.org' });
    is($r->[0], 302, 'a Google sign-in for the address of an account: a redirect');
    my ($loc) = map { $_->[1] } grep { $_->[0] eq 'Location' } @{ $r->[1] };
    is($loc, '/', 'the redirect goes to the page');
    my $tok = session_token_of($r);
    ok($tok, 'the session cookie is set');
    my ($claims) = jwt_verify($rsa, $tok, $NOW);
    is($claims->{sub}, 'daemon', 'the session is the account of the address (not case)');
    is(callback("code=abc123&state=$q->{state}")->[0], 400, 'the state is used once');
    my ($tx) = grep { $_->[1] eq $GOOGLE_TOKEN } @sent;
    is($tx->[0], 'POST', 'the exchange is a POST to the token endpoint');
    is($tx->[2]{code}, 'abc123', 'the exchange sends the code');
    is($tx->[2]{client_secret}, 'the-secret', 'and the client secret');
    is($tx->[2]{grant_type}, 'authorization_code', 'and the grant');
}

# the issuer may also be written with its scheme
{
    my ($r) = sign_in(claims => { iss => 'accounts.google.com' });
    is($r->[0], 302, 'the issuer without its scheme is Google too');
}

# --- the refusals: no session in any of them ------------------------------------------------------
my @refusals = (
    ['an address with no account',        { claims => { email => 'stranger@example.org' } }, 403],
    ['an address not verified by Google', { claims => { email_verified => JSON::XS::false } }, 401],
    ['another client',                    { claims => { aud => 'other-client.apps.googleusercontent.com' } }, 401],
    ['an expired token',                  { claims => { exp => $NOW - 1 } }, 401],
    ['a token from the future',           { claims => { iat => $NOW + 3600 } }, 401],
    ['another nonce',                     { nonce => 'someone-else' }, 401],
    ['another issuer',                    { claims => { iss => 'https://evil.example' } }, 401],
    ['an HS256 header',                   { alg => 'HS256' }, 401],
    ['a signature of another key',        { key => $other }, 401],
    ['a key Google does not publish',     { kid => 'nope' }, 401],
    ['a token with no address',           { drop => ['email'] }, 401],
);
for my $case (@refusals) {
    my ($what, $o, $want) = @$case;
    my ($r) = sign_in(%$o);
    is($r->[0], $want, "refused: $what");
    ok(!defined session_token_of($r), "refused: $what makes no session");
}
{
    my ($r) = sign_in(claims => { email => 'stranger@example.org' });
    is($r->[2], "no login is linked to this Google account\n", 'an address with no account is said so');
}
{
    my ($r) = sign_in(answer => sub { (500, '') });
    is($r->[0], 502, 'Google failing the exchange: a 502');
    ($r) = sign_in(answer => sub { (200, '{"access_token":"x"}') });
    is($r->[0], 502, 'an answer with no ID token: a 502');
}

# --- the admin's side: user email ------------------------------------------------------------------
{
    my ($ok, $out, $err) = run_cmd('email', 'nobody', 'Dana@example.org');
    ok(!$ok, 'user email: the address of another account is refused');
    like($err, qr/is the address of daemon already/, 'user email: and says whose it is');
    ($ok, $out, $err) = run_cmd('email', 'daemon', 'not-an-address');
    ok(!$ok, 'user email: a value that is not an address is refused');
    like($err, qr/not an e-mail address/, 'user email: the reason');
    ($ok, $out, $err) = run_cmd('email', 'no-such-account', 'x@example.org');
    ok(!$ok, 'user email: an account that does not exist is refused');
    like($err, qr/no account/, 'user email: the reason');
    ($ok, $out) = run_cmd('email', 'nobody', 'nobody@example.org');
    ok($ok, 'user email: a second account gets its address');
    like($out, qr/nobody signs in with Google or GitHub as nobody\@example\.org/, 'user email: said');
    is(account_of_address('NOBODY@example.org'), 'nobody', 'the lookup of an address ignores case');
    ($ok, $out) = run_cmd('email', 'off', 'nobody');
    ok($ok, 'user email off: the address goes');
    is(account_of_address('nobody@example.org'), undef, 'and no account has it now');
    ($ok, $out, $err) = run_cmd('email', 'off', 'nobody');
    ok(!$ok, 'user email off: an account with no address is said so');
    ($ok, $out, $err) = run_cmd('email');
    ok(!$ok, 'user email: no arguments is the usage');
    my $mode = (stat "$dir/emails.json")[2] & 07777;
    is(sprintf('%o', $mode), '600', 'the addresses file is 0600');
}

# a file of addresses that is not JSON is an error (the sign-in is refused), not an empty list
{
    open my $fh, '>', "$dir/emails.json" or die "write: $!";
    print {$fh} "not json\n";
    close $fh;
    ok(!eval { account_of_address($DANA); 1 }, 'a file of addresses that is not JSON: an error');
    like($@, qr/is not the addresses' state/, 'and the error says what is wrong');
    unlink "$dir/emails.json";
}

# --- the https runner: a stand-in curl on the PATH --------------------------------------------------
{
    my $bin  = "$dir/bin";
    mkdir $bin or die "mkdir: $!";
    my $seen = "$dir/curl-input.txt";
    open my $fh, '>', "$bin/curl" or die "write: $!";
    print {$fh} <<"SH";
#!/bin/sh
cat > '$seen'
if grep -q 'fail' '$seen'; then exit 6; fi
if grep -q 'oauth2.googleapis.com/token' '$seen'; then printf '{"id_token":"x"}200'; exit 0; fi
printf 'nope404'
SH
    close $fh;
    chmod 0755, "$bin/curl";
    local $ENV{PATH} = "$bin:$ENV{PATH}";
    local $HTTPS = undef;

    my ($s, $b) = https_request('POST', $GOOGLE_TOKEN, { code => 'c"1', client_secret => 'S\\3"x' });
    is($s, 200, 'curl: the status is the one at the end of its output');
    is($b, '{"id_token":"x"}', 'curl: the body is the rest');
    open my $in, '<', $seen or die "read: $!";
    my $cfg = do { local $/; <$in> };
    close $in;
    ok(index($cfg, 'request = "POST"') >= 0, 'curl: a POST');
    ok(index($cfg, 'proto = "=https"') >= 0, 'curl: https only');
    my $want = 'data-urlencode = "client_secret=S' . '\\\\' . '3' . '\\"' . 'x"';
    ok(index($cfg, $want) >= 0, 'curl: the secret is in its configuration, with \ and " escaped');
    my ($s2, $b2) = https_request('GET', 'https://example.test/none', undef);
    is($s2, 404, 'curl: another status is read the same way');
    is($b2, 'nope', 'curl: and its body');
    my ($s3) = https_request('GET', 'https://fail.example.test/', undef);
    is($s3, 0, 'curl: a run that fails is status 0');
    ok(!eval { curl_config('GET', "https://x\n/", undef); 1 }, 'curl: a line break in a value is refused');
}

done_testing();
