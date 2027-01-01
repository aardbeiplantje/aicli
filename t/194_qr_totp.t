#!/usr/bin/perl
# auth.pl: a login from another device needs the account's second step. A ticket is made only for an
# account with one (qr/new: 403 otherwise). The redeem takes the code: a wrong or missing code is 401
# and uses the ticket up; a code that was used is refused (one use per step); a wait is 429 and keeps
# the ticket; an account that lost its second step is 403 and keeps the ticket. The tries count in the
# throttle, and a login clears the account's. The accounts are 'daemon' (with a second step) and
# 'nobody' (without one): their system accounts are not changed (usermod is a stub here).
use strict; use warnings;

use Test::More;
# auth.pl keeps the two-step secrets encrypted with Crypt::Rijndael (its image has libcrypt-rijndael-perl)
plan skip_all => "Crypt::Rijndael is not installed (the Debian package libcrypt-rijndael-perl)" unless eval {require Crypt::Rijndael; 1};
use FindBin;
use File::Temp ();
use Crypt::OpenSSL::RSA ();

BEGIN {
    plan skip_all => 'needs the accounts daemon and nobody' unless getpwnam('daemon') and getpwnam('nobody');
}

require "$FindBin::Bin/../auth.pl";
no strict 'vars'; no warnings 'once'; # the globals of auth.pl (%QR, $JSON, $RUN)

my $dir = File::Temp::tempdir("aicli_qrtotp_XXXXXX", TMPDIR => 1, CLEANUP => 1);
local $ENV{AI_AUTH_TOTP} = "$dir/totp.json";
local $ENV{AI_AUTH_TOTP_KEY} = '0123456789abcdef' x 4; # a test key, not a secret
local $ENV{AI_AUTH_THROTTLE} = "$dir/throttle.json";
local $ENV{AI_AUTH_REVOKED} = "$dir/revoked.json";
local $ENV{AI_AUTH_STATE} = "$dir/state";
local $RUN = sub { 0 }; # no usermod: ensure_account_id fails inside its eval, the system is not changed

my $KEY = '12345678901234567890';
my $rsa = Crypt::OpenSSL::RSA->generate_key(2048);
my $NOW = 1_800_000_000;
totp_store('daemon', $KEY, 0);

sub code_at { my ($at) = @_; return hotp($KEY, int($at / 30), 6) }

sub req {
    my ($method, $path, $body, $cookie) = @_;
    $body //= '';
    my $h = "$method $path HTTP/1.1\r\nHost: ai.example.test\r\nX-Forwarded-Proto: https\r\nX-Forwarded-For: 10.2.0.1\r\n";
    $h .= "Cookie: __Host-aicli_jwt=$cookie\r\n" if defined $cookie;
    $h .= "Content-Length: ".length($body)."\r\n\r\n$body";
    return parse_request($h);
}

sub redeem {
    my ($ticket, $code, $at) = @_;
    my %b = (ticket => $ticket);
    $b{code} = $code if defined $code;
    return handle($rsa, req('POST', '/auth/qr/redeem', $JSON->encode(\%b)), $at);
}

sub peek {
    my ($ticket, $at) = @_;
    return handle($rsa, req('POST', '/auth/qr/peek', $JSON->encode({ ticket => $ticket })), $at);
}

sub header { my ($r, $name) = @_; for my $h (@{ $r->[1] }) { return $h->[1] if lc($h->[0]) eq lc($name) } return undef }

# --- making a ticket: only for an account with its second step -------------------------------------------

my $plain_live = jwt_create($rsa, 'nobody', ['aicli-user'], 3600, $NOW);
my $live = jwt_create($rsa, 'daemon', ['aicli-user'], 3600, $NOW);
my $open_before = scalar grep { $QR{$_}{sub} eq 'nobody' } keys %QR;
my $r = handle($rsa, req('POST', '/auth/qr/new', '', $plain_live), $NOW);
is($r->[0], 403, "an account with no second step gets no ticket: 403");
like($r->[2], qr/two-step login, which is not on for this account/, "and the answer says why");
is(scalar(grep { $QR{$_}{sub} eq 'nobody' } keys %QR), $open_before, "and no ticket is kept for it");
$r = handle($rsa, req('POST', '/auth/qr/new', '', $live), $NOW);
is($r->[0], 200, "an account with its second step gets a ticket (its QR code)") or diag($r->[2]);

# --- the redeem: the code is asked ----------------------------------------------------------------------

my $t1 = qr_issue('daemon', $NOW);
is(redeem($t1, undef, $NOW)->[0], 401, "a redeem with no code: 401");
is(peek($t1, $NOW)->[0], 401, "and the ticket is used up by it");
is(redeem($t1, code_at($NOW), $NOW)->[0], 401, "the right code does not bring a used ticket back");

my $t2 = qr_issue('daemon', $NOW + 1000);
is(redeem($t2, '000000', $NOW + 1000)->[0], 401, "a wrong code: 401");
is(peek($t2, $NOW + 1000)->[0], 401, "and the ticket is used up by it too");

my $at3 = $NOW + 2000;
my $t3 = qr_issue('daemon', $at3);
$r = redeem($t3, code_at($at3), $at3);
is($r->[0], 200, "the right code: a login from another device");
like(header($r, 'Set-Cookie') // '', qr/\A__Host-aicli_jwt=[^;]+; Path=\/; HttpOnly; Secure; SameSite=Lax/, "with the cookie of a new session");
my ($claims) = jwt_verify($rsa, (header($r, 'Set-Cookie') =~ m/__Host-aicli_jwt=([^;]*)/)[0], $at3);
is($claims->{sub}, 'daemon', "and the cookie is the account's");

# the code of a step is used once: the same code on another ticket is refused
my $t4 = qr_issue('daemon', $at3);
is(redeem($t4, code_at($at3), $at3)->[0], 401, "the code of a step already used is refused");

# --- an account that lost its second step: 403, the ticket is kept ---------------------------------------

my $at5 = $NOW + 4000;
my $t5 = qr_issue('daemon', $at5);
totp_remove('daemon');
is(redeem($t5, code_at($at5), $at5)->[0], 403, "an account without its second step any more: 403");
is(peek($t5, $at5)->[0], 200, "and its ticket is not used up by that");
totp_store('daemon', $KEY, 0);
is(redeem($t5, code_at($at5), $at5)->[0], 200, "back with its second step, the ticket and the code log in");

# --- tries count in the throttle, and a wait keeps the ticket ----------------------------------------------

my $base = $NOW + 5000;
for my $i (0 .. 4) {
    my $at = $base + 200 * $i;
    my $t = qr_issue('daemon', $at);
    is(redeem($t, '000000', $at)->[0], 401, "wrong code " . ($i + 1) . ": 401");
}
my $last_failure = $base + 200 * 4;
my $t6 = qr_issue('daemon', $last_failure);
$r = redeem($t6, code_at($last_failure), $last_failure);
is($r->[0], 429, "after five wrong codes the account waits, even with the right code");
is(header($r, 'Retry-After'), 60, "for 60 s");
is(peek($t6, $last_failure)->[0], 200, "and the ticket is kept while it waits");
my $at7 = $last_failure + 60;
is(redeem($t6, code_at($at7), $at7)->[0], 200, "after the wait the ticket and the code log in");

# --- the state of the throttle: a login clears the account's tries ---------------------------------------

ok(!exists load_throttle()->{accounts}{daemon}, "the login cleared the account's tries");

done_testing();
