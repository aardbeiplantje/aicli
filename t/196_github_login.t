#!/usr/bin/perl
# auth.pl: the sign-in with GitHub. A GitHub login is for the account whose stored address is one of the
# addresses GitHub verified for the user (case does not matter), the first one that an account has. GitHub's
# own two-step is the second step, so no TOTP code is asked for it. The state is used once and kept ten
# minutes, per provider; a refusal makes no session. GitHub is not reached here: the https calls are a
# stub, and the curl runner is tested with a stand-in curl on the PATH. The accounts are 'daemon' and
# 'nobody' (their system accounts are not changed: usermod is a stub here).
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use Crypt::OpenSSL::RSA ();
use JSON::XS ();

BEGIN {
    plan skip_all => 'needs the accounts daemon and nobody' unless getpwnam('daemon') and getpwnam('nobody');
}

require "$FindBin::Bin/../auth.pl";
no strict 'vars'; no warnings 'once'; # the globals of auth.pl and the stubs below

my $dir = File::Temp::tempdir("aicli_github_XXXXXX", TMPDIR => 1, CLEANUP => 1);
local $ENV{AI_AUTH_EMAILS} = "$dir/emails.json";
local $ENV{AI_AUTH_THROTTLE} = "$dir/throttle.json";
local $ENV{AI_AUTH_REVOKED} = "$dir/revoked.json";
local $ENV{AI_AUTH_TOTP} = "$dir/totp.json";
local $ENV{AI_AUTH_TOTP_KEY} = '0123456789abcdef' x 4; # a test key, not a secret
local $ENV{AI_AUTH_STATE} = "$dir/state";
local $ENV{AI_AUTH_GITHUB_CLIENT_ID} = 'test-app-id';
local $ENV{AI_AUTH_GITHUB_SECRET} = 'the-secret';
local $ENV{AI_AUTH_GITHUB_REDIRECT} = 'https://ai.example.test/auth/github/callback';
local $ENV{AI_AUTH_GOOGLE_CLIENT_ID} = 'test-client.apps.googleusercontent.com'; # for the cross-provider cases
local $ENV{AI_AUTH_GOOGLE_SECRET} = 'the-google-secret';
local $ENV{AI_AUTH_GOOGLE_REDIRECT} = 'https://ai.example.test/auth/google/callback';
local $RUN = sub { 0 }; # no usermod: ensure_account_id fails inside its eval, the system is not changed

my $APP  = 'test-app-id';
my $DANA = 'dana@example.org';
my $NOW  = 1_800_000_000;
my $rsa  = Crypt::OpenSSL::RSA->generate_key(2048); # the auth service's key (its tokens)

# the https stub: the token endpoint and the addresses endpoint answer what the test sets
our $TOKEN_ANSWER  = sub { (500, '') };
our $EMAILS_ANSWER = sub { (500, '') };
my @sent;
local $HTTPS = sub {
    my ($method, $url, $form, $headers) = @_;
    push @sent, [$method, $url, $form, $headers];
    return $TOKEN_ANSWER->() if $url eq $GITHUB_TOKEN;
    return $EMAILS_ANSWER->() if $url eq $GITHUB_EMAILS;
    return (404, '');
};

sub req_get {
    my ($target) = @_;
    return parse_request("GET $target HTTP/1.1\r\nHost: ai.example.test\r\n\r\n");
}

# /auth/github/start: the answer and the parameters of its redirect
sub start {
    my $r = handle($rsa, req_get('/auth/github/start'), $NOW);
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
    return handle($rsa, req_get("/auth/github/callback?$query"), $NOW);
}

# a whole sign-in: the start, then GitHub's answers as the test sets them
sub sign_in {
    my (%o) = @_;
    my ($r, $q) = start();
    local $TOKEN_ANSWER  = $o{token} // sub { (200, $JSON->encode({ access_token => 'gho_test', token_type => 'bearer' })) };
    local $EMAILS_ANSWER = $o{emails} // sub {
        (200, $JSON->encode([ { email => $DANA, verified => JSON::XS::true, primary => JSON::XS::true } ]))
    };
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

ok(github_configured(), 'configured: the app ID, the secret and the redirect are set');

# --- not set up: 503, nothing kept ----------------------------------------------------------------
{
    local $ENV{AI_AUTH_GITHUB_SECRET} = '';
    ok(!github_configured(), 'not configured without the secret');
    is(handle($rsa, req_get('/auth/github/start'), $NOW)->[0], 503, 'start: 503 when not set up');
    is(callback('code=x&state=y')->[0], 503, 'callback: 503 when not set up');
}

# --- the start -----------------------------------------------------------------------------------
{
    my ($r, $q) = start();
    is($r->[0], 302, 'start: a redirect');
    my ($loc) = map { $_->[1] } grep { $_->[0] eq 'Location' } @{ $r->[1] };
    like($loc, qr/\A\Q$GITHUB_AUTH\E\?/, 'start: the redirect goes to GitHub');
    is($q->{client_id}, $APP, 'start: the app ID');
    is($q->{redirect_uri}, 'https%3A%2F%2Fai.example.test%2Fauth%2Fgithub%2Fcallback', 'start: the callback, escaped');
    is($q->{scope}, 'user%3Aemail', 'start: the e-mail scope (the addresses of the user)');
    is($q->{allow_signup}, 'false', 'start: no sign-up on GitHub from the sign-in');
    ok(!exists $q->{nonce}, 'start: no nonce (GitHub signs no ID token)');
    like($q->{state}, qr/\A[A-Za-z0-9_-]{30,}\z/, 'start: a state');
    my $kept = $OAUTH_STATE{Digest::SHA::sha256_hex($q->{state})};
    is($kept->{provider}, 'github', 'start: the state is kept by its hash, for GitHub');
}

# --- the state: per provider, used once, ten minutes ----------------------------------------------
{
    my ($gr, $gq) = (handle($rsa, req_get('/auth/google/start'), $NOW));
    my ($gstate) = map { $_->[1] } grep { $_->[0] eq 'Location' } @{ $gr->[1] };
    ($gstate) = $gstate =~ m/[?&]state=([^&]+)/;
    is($gr->[0], 302, 'a Google start for the cross-provider cases');
    my $c = callback("code=abc&state=$gstate");
    is($c->[0], 400, 'a Google state is refused by the GitHub callback');
    ok(oauth_state_take('google', $gstate, $NOW), 'and it is still there for its own callback');

    my ($r1, $q1) = start();
    my $g = handle($rsa, req_get("/auth/google/callback?code=abc&state=$q1->{state}"), $NOW);
    is($g->[0], 400, 'a GitHub state is refused by the Google callback');
    ok(oauth_state_take('github', $q1->{state}, $NOW), 'and it is still there for its own callback');
}
{
    my ($r, $q) = start();
    my $late = handle($rsa, req_get("/auth/github/callback?code=abc&state=$q->{state}"), $NOW + $OAUTH_STATE_TTL + 1);
    is($late->[0], 400, 'a state that ran out (ten minutes) is refused');
}

# --- the callback's refusals before any token ------------------------------------------------------
{
    is(callback('code=abc&state=never-made')->[0], 400, 'callback: a state that was never made is refused');
    my ($r0, $q0) = start();
    is(callback("state=$q0->{state}")->[0], 400, 'callback: no code is refused');
    is(callback('code=abc')->[0], 400, 'callback: no state is refused');
    is(callback("error=access_denied&state=$q0->{state}")->[0], 403, 'callback: GitHub said no is refused');
    # the state of that start is still good: the refusals above did not use it
    local $TOKEN_ANSWER = sub { (200, '{"error":"bad_verification_code"}') };
    is(callback("code=abc123&state=$q0->{state}")->[0], 401, 'a code GitHub does not take is a 401');
    is(callback("code=abc123&state=$q0->{state}")->[0], 400, 'and the state is used up by that try');
}

# --- the sign-in that checks out -----------------------------------------------------------------
{
    my $clean = email_set('daemon', 'Dana@Example.ORG');
    is($clean, $DANA, 'user email: the address is kept in lower case');
    my ($r, $q) = sign_in(emails => sub {
        (200, $JSON->encode([ { email => 'DANA@example.org', verified => JSON::XS::true, primary => JSON::XS::true } ]))
    });
    is($r->[0], 302, 'a GitHub sign-in for a verified address of an account: a redirect');
    my ($loc) = map { $_->[1] } grep { $_->[0] eq 'Location' } @{ $r->[1] };
    is($loc, '/', 'the redirect goes to the page');
    my $tok = session_token_of($r);
    ok($tok, 'the session cookie is set');
    my ($claims) = jwt_verify($rsa, $tok, $NOW);
    is($claims->{sub}, 'daemon', 'the session is the account of the address (not case)');
    ok(index(join('', map { $_->[1] } @{ $r->[1] }), 'gho_test') < 0, 'the GitHub token is in no answer');

    my ($tx) = reverse grep { $_->[1] eq $GITHUB_TOKEN } @sent;
    is($tx->[0], 'POST', 'the exchange is a POST to the token endpoint');
    is($tx->[2]{code}, 'abc123', 'the exchange sends the code');
    is($tx->[2]{client_secret}, 'the-secret', 'and the app secret');
    is($tx->[2]{client_id}, $APP, 'and the app ID');
    is($tx->[2]{redirect_uri}, 'https://ai.example.test/auth/github/callback', 'and the callback address');
    ok((grep { $_ eq 'Accept: application/json' } @{ $tx->[3] // [] }), 'the exchange asks for JSON');

    my ($em) = reverse grep { $_->[1] eq $GITHUB_EMAILS } @sent;
    is($em->[0], 'GET', 'the addresses are read with a GET');
    ok((grep { $_ eq 'Authorization: Bearer gho_test' } @{ $em->[3] // [] }), 'with the token as a Bearer header');
    ok((grep { m/^Accept: / } @{ $em->[3] // [] }), 'and an Accept header');

    is(callback("code=abc123&state=$q->{state}")->[0], 400, 'the state is used once');
}

# a verified address that no account has is passed over; the next verified one that one has is the login
{
    my ($r) = sign_in(emails => sub {
        (200, $JSON->encode([
            { email => 'stranger@example.org', verified => JSON::XS::true, primary => JSON::XS::true },
            { email => 'Dana@Example.org', verified => JSON::XS::true, primary => JSON::XS::false },
        ]))
    });
    is($r->[0], 302, 'the second verified address is the one the account has');
    my ($claims) = jwt_verify($rsa, session_token_of($r), $NOW);
    is($claims->{sub}, 'daemon', 'and the session is that account');
}

# --- the refusals: no session in any of them ------------------------------------------------------
my @refusals = (
    ['an address with no account', sub { (200, $JSON->encode([ { email => 'stranger@example.org', verified => JSON::XS::true } ])) }],
    ['an address GitHub did not verify', sub { (200, $JSON->encode([ { email => $DANA, verified => JSON::XS::false } ])) }],
    ['no addresses at all', sub { (200, '[]') }],
);
for my $case (@refusals) {
    my ($what, $emails) = @$case;
    my ($r) = sign_in(emails => $emails);
    is($r->[0], 403, "refused: $what");
    ok(!defined session_token_of($r), "refused: $what makes no session");
}
{
    my ($r) = sign_in(emails => sub { (200, '[{"email":"stranger@example.org","verified":true}]') });
    is($r->[2], "no login is linked to this GitHub account\n", 'an address with no account is said so');
}

# --- GitHub failing: 502 (or 401 for a code it does not take), no session ---------------------------
{
    my ($r) = sign_in(token => sub { (500, '') });
    is($r->[0], 502, 'GitHub failing the exchange: a 502');
    ($r) = sign_in(token => sub { (200, '{"access_token":""}') });
    is($r->[0], 502, 'an answer with no token and no error: a 502');
    ($r) = sign_in(token => sub { (200, 'not json') });
    is($r->[0], 502, 'an answer that is not JSON: a 502');
    ($r) = sign_in(emails => sub { (500, '') });
    is($r->[0], 502, 'GitHub failing the addresses: a 502');
    ($r) = sign_in(emails => sub { (200, '{"message":"Bad credentials"}') });
    is($r->[0], 502, 'an answer of the addresses that is no list: a 502');
    ok(!defined session_token_of($r), 'and no session in any of them');
}

# --- the admin's side: the same address serves both providers -------------------------------------
{
    my ($ok, $out) = run_cmd('email', 'nobody', 'nobody@example.org');
    ok($ok, 'user email: a second account gets its address');
    like($out, qr/nobody signs in with Google or GitHub as nobody\@example\.org/, 'user email: said for both');
    is(account_of_address('NOBODY@example.org'), 'nobody', 'the lookup of an address ignores case');
    my ($got) = sign_in(emails => sub { (200, '[{"email":"nobody@example.org","verified":true}]') });
    is($got->[0], 302, 'a GitHub sign-in for that account');
    my ($claims) = jwt_verify($rsa, session_token_of($got), $NOW);
    is($claims->{sub}, 'nobody', 'and its session is nobody');
    run_cmd('email', 'off', 'nobody');
}

# --- the curl runner: the headers are in its configuration, not on its command line ---------------
{
    my $cfg = curl_config('GET', 'https://api.github.com/user/emails', undef, ['Authorization: Bearer gho_1"x']);
    ok(index($cfg, qq{header = "Authorization: Bearer gho_1\\"x"}) >= 0, 'curl config: a header line, with " escaped');
    like($cfg, qr/^user-agent = "aicli-auth"$/m, 'curl config: the user agent is the service\'s, no one\'s name');
    unlike($cfg, qr/^request = /m, 'curl config: a GET has no request line');
    ok(!eval { curl_config('GET', 'https://x', undef, ["A: b\nc"]); 1 }, 'curl config: a line break in a header is refused');

    my $bin = "$dir/bin";
    mkdir $bin or die "mkdir: $!";
    my $seen = "$dir/curl-input.txt";
    my $args = "$dir/curl-args.txt";
    open my $fh, '>', "$bin/curl" or die "write: $!";
    print {$fh} <<"SH";
#!/bin/sh
printf '%s\\n' "\$@" > '$args'
cat > '$seen'
printf '[]200'
SH
    close $fh;
    chmod 0755, "$bin/curl";
    local $ENV{PATH} = "$bin:$ENV{PATH}";
    local $HTTPS = undef;

    my ($s, $b) = https_request('GET', $GITHUB_EMAILS, undef, ['Authorization: Bearer gho_9']);
    is($s, 200, 'curl: the status of the addresses request');
    is($b, '[]', 'curl: and its body');
    open my $in, '<', $seen or die "read: $!";
    my $in_cfg = do { local $/; <$in> };
    close $in;
    ok(index($in_cfg, 'header = "Authorization: Bearer gho_9"') >= 0, 'curl: the token is in its configuration');
    open my $ar, '<', $args or die "read: $!";
    my $argv = do { local $/; <$ar> };
    close $ar;
    ok(index($argv, 'gho_9') < 0, 'curl: the token is not on its command line');
}

# --- the auth image has a CA bundle: curl without one fails every https call ------------------------
# (libcurl only recommends ca-certificates, and the image installs without recommendations)
{
    open my $df, '<', "$FindBin::Bin/../Dockerfile.auth" or die "no Dockerfile.auth: $!";
    my $dockerfile = do { local $/; <$df> };
    close $df;
    # the install's line and its continuation lines (each ends with a backslash)
    my ($apt) = $dockerfile =~ m/(apt-get install(?:[^\n]*\\\n)*[^\n]*)/;
    ok(defined $apt && $apt =~ m/\bcurl\b/, 'Dockerfile.auth: curl is installed');
    ok(defined $apt && $apt =~ m/\bca-certificates\b/, 'Dockerfile.auth: and the CA bundle of ca-certificates with it');
}

done_testing();
