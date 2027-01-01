#!/usr/bin/perl
# auth.pl's two-step login (TOTP, RFC 6238): the HOTP and TOTP codes against the RFC's own vectors,
# base32 (RFC 4648), the steps that are accepted (the one before and after, each once), the secret
# kept in a 0600 file, the enrollment on the terminal (`user totp NAME`: kept only with the app's
# right code; `user totp off NAME`; `user del` takes the second step away), and the login: the
# password, then the code, a code counted as a failure by the throttle. PAM is a stub here.
use strict; use warnings;

use Test::More;
# auth.pl keeps the two-step secrets encrypted with Crypt::Rijndael (its image has libcrypt-rijndael-perl)
plan skip_all => "Crypt::Rijndael is not installed (the Debian package libcrypt-rijndael-perl)" unless eval {require Crypt::Rijndael; 1};
use FindBin;
use File::Temp ();
use Crypt::OpenSSL::RSA ();

require "$FindBin::Bin/../auth.pl";
no warnings 'once';

my $dir = File::Temp::tempdir("aicli_totp_XXXXXX", TMPDIR => 1, CLEANUP => 1);
local $ENV{AI_AUTH_TOTP} = "$dir/totp.json";
local $ENV{AI_AUTH_TOTP_KEY} = '0123456789abcdef' x 4; # a test key, not a secret
local $ENV{AI_AUTH_THROTTLE} = "$dir/throttle.json";
local $ENV{AI_AUTH_REVOKED} = "$dir/revoked.json";
local $ENV{AI_AUTH_STATE} = "$dir/state";

my $KEY = '12345678901234567890'; # the RFC's test secret: 20 bytes
my $rsa = Crypt::OpenSSL::RSA->generate_key(2048);

# runs CODE with STDOUT in a string: returns the string and CODE's results (a die goes on)
sub quiet {
    my ($code) = @_;
    my $out = '';
    my @r;
    {
        local *STDOUT;
        open(STDOUT, '>', \$out) or die "no buffer: $!";
        @r = $code->();
    }
    return ($out, @r);
}

# the error CODE dies with, and what it printed: (error, output); the error is '' when it does not die
sub error_of {
    my ($code) = @_;
    my $err = '';
    my $out = '';
    {
        local *STDOUT;
        open(STDOUT, '>', \$out) or die "no buffer: $!";
        eval { $code->(); 1 } or $err = $@;
    }
    return ($err, $out);
}

# a six-digit code that is not one of the steps around $step
sub wrong_code {
    my ($step) = @_;
    my %right = map { hotp($KEY, $_, 6) => 1 } ($step - 1 .. $step + 1);
    my $c = '000000';
    $c = '000001' while $right{$c};
    return $c;
}

# --- the codes -------------------------------------------------------------------------------------------

# RFC 4226, appendix D: HOTP with six digits
is(join(' ', map { hotp($KEY, $_, 6) } 0 .. 9),
   '755224 287082 359152 969429 338314 254676 287922 162583 399871 520489', "the RFC 4226 HOTP values");

# RFC 6238, appendix B, SHA-1: eight digits at these times (steps of 30 s)
my @times = (59, 1111111109, 1111111111, 1234567890, 2000000000, 20000000000);
my @want  = qw(94287082 07081804 14050471 89005924 69279037 65353130);
for my $i (0 .. $#times) {
    is(hotp($KEY, int($times[$i] / 30), 8), $want[$i], "the RFC 6238 TOTP at $times[$i]");
}

# --- base32 ----------------------------------------------------------------------------------------------

is(base32_encode("f"), "MY", "base32: f");
is(base32_encode("fo"), "MZXQ", "base32: fo");
is(base32_encode("foo"), "MZXW6", "base32: foo");
is(base32_encode("foobar"), "MZXW6YTBOI", "base32: foobar (no padding is written)");
is(base32_decode("MZXW6YTBOI======"), "foobar", "base32 decodes the RFC's padded form");
is(base32_decode("mzxw 6ytb oi"), "foobar", "and lower case with spaces, as a key is typed in an app");
ok(!defined base32_decode("MZ1"), "a character that is not base32 is refused");
ok(!defined base32_decode(''), "an empty secret is refused");
my $random = random_bytes(20);
is(base32_decode(base32_encode($random)), $random, "twenty random bytes come back as they went in");

# --- the steps -------------------------------------------------------------------------------------------

my $now = 1_800_000_000;
my $step = int($now / 30);
my $code = hotp($KEY, $step, 6);

is(totp_step_of($KEY, $code, $now, undef), $step, "the code of this step");
is(totp_step_of($KEY, hotp($KEY, $step - 1, 6), $now, undef), $step - 1, "the step before is accepted (the clocks may differ)");
is(totp_step_of($KEY, hotp($KEY, $step + 1, 6), $now, undef), $step + 1, "and the step after");
is(totp_step_of($KEY, hotp($KEY, $step + 2, 6), $now, undef), undef, "two steps ahead is refused");
is(totp_step_of($KEY, hotp($KEY, $step - 2, 6), $now, undef), undef, "two steps back is refused");
is(totp_step_of($KEY, $code, $now, $step), undef, "a step already used is not accepted again");
is(totp_step_of($KEY, $code, $now, $step - 1), $step, "a step after the last one used is");
is(totp_step_of($KEY, '12345', $now, undef), undef, "a code of five digits is refused");
is(totp_step_of($KEY, 'abcdef', $now, undef), undef, "a code that is not digits is refused");
is(totp_step_of($KEY, undef, $now, undef), undef, "no code is refused");

# --- the stored secret ----------------------------------------------------------------------------------

my $who = 'tot-carol';
ok(!totp_enrolled($who), "an account without a secret is not enrolled");
totp_store($who, $KEY, 0);
ok(totp_enrolled($who), "a stored secret enrolls the account");
is((stat $ENV{AI_AUTH_TOTP})[2] & 0777, 0600, "the secrets file has mode 0600");
is(totp_check($who, hotp($KEY, $step + 5, 6), $now), 0, "a code of another step is refused");
is(totp_check($who, $code, $now), 1, "the right code is accepted");
is(totp_check($who, $code, $now), 0, "and the same code is not accepted twice");
is(totp_check($who, hotp($KEY, $step + 1, 6), $now + 30), 1, "the code of the next step is accepted");
is(totp_check('tot-nobody', $code, $now), 0, "an account with no secret is refused");

# --- the enrollment on the terminal --------------------------------------------------------------------

my ($me) = getpwuid($<); # this process's account: it exists, and the command only keeps a secret
my $uri_secret = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ'; # the base32 of $KEY
{
    local $main::NEW_TOTP_SECRET = sub { $KEY };
    local $main::READ_LINE = sub {
        my $s = int(time() / 30);
        return wrong_code($s);
    };
    my ($err, $out) = error_of(sub { user_command('totp', $me) });
    like($err, qr/not the app's code: two-step login is not turned on for \Q$me\E/, "a wrong code turns nothing on");
    ok(!totp_enrolled($me), "and nothing is kept");
    like($out, qr{otpauth://totp/aicli:\Q$me\E\?secret=\Q$uri_secret\E&issuer=aicli}, "the app's address is shown, with the secret");
    like($out, qr/secret: \Q$uri_secret\E/, "and the secret itself");
}
{
    my $sn; # the step the code is for, made when it is asked
    local $main::NEW_TOTP_SECRET = sub { $KEY };
    local $main::READ_LINE = sub { $sn = int(time() / 30); return hotp($KEY, $sn, 6) };
    my ($out) = quiet(sub { user_command('totp', $me); 1 });
    ok(totp_enrolled($me), "the right code turns the two-step login on");
    like($out, qr/two-step login is on for \Q$me\E/, "and says so");
    is(totp_check($me, hotp($KEY, $sn, 6), $sn * 30), 0, "the code used to turn it on is not accepted again at once");
    my ($again) = error_of(sub { user_command('totp', $me) });
    like($again, qr/has a two-step login already/, "a second enrollment is refused");
}
{
    my ($out) = quiet(sub { user_command('totp', 'off', $me); 1 });
    ok(!totp_enrolled($me), "totp off takes the second step away");
    like($out, qr/two-step login is off for \Q$me\E/, "and says so");
    my ($again) = error_of(sub { user_command('totp', 'off', $me) });
    like($again, qr/has no two-step login/, "a second off is said");
}
{
    # `user del` takes the second step away with the account: a new account of the same name must not
    # inherit the old secret. The system's userdel is a stub here (nothing is deleted).
    totp_store($me, $KEY, 0);
    local $main::RUN = sub { 1 };
    # the account files are copies in the test's directory (the real shadow file is not readable here)
    mkdir "$dir/etc";
    for my $f (qw(passwd group shadow gshadow)) {
        open(my $fh, '>', "$dir/etc/$f") or die "no $f: $!";
        print {$fh} "";
        close $fh;
    }
    local $ENV{AI_AUTH_ETC} = "$dir/etc";
    my ($err) = error_of(sub { user_command('del', $me) });
    is($err, '', "user del of this account runs (with the stub)");
    ok(!totp_enrolled($me), "and takes its second step away");
}

# --- the login -------------------------------------------------------------------------------------------

my $asked = 0;
{
    no warnings 'redefine';
    *main::pam_ok = sub { $asked++; return $_[1] eq 'right-password' ? 1 : 0 };
}

sub login {
    my (%o) = @_; # user, password, code, src, now
    my $body = "user=$o{user}&password=$o{password}";
    $body .= "&code=$o{code}" if defined $o{code};
    my $raw = "POST /auth/login HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: $o{src}\r\n"
            . "Content-Length: ".length($body)."\r\n\r\n$body";
    return handle($rsa, parse_request($raw), $o{now});
}

my $login_now = 1_800_000_000;
my $login_step = int($login_now / 30);
totp_store('tot-erin', $KEY, 0);
totp_store('tot-gina', $KEY, 0);

is(login(user => 'tot-erin', password => 'right-password', src => '10.1.0.1', now => $login_now)->[0], 401,
   "a second step is asked: the password alone is refused");
is(login(user => 'tot-erin', password => 'right-password', code => '000000', src => '10.1.0.1', now => $login_now)->[0], 401,
   "a wrong code is refused");
is(login(user => 'tot-erin', password => 'wrong-password', code => hotp($KEY, $login_step, 6), src => '10.1.0.1', now => $login_now)->[0], 401,
   "the right code does not help a wrong password");
my $r = login(user => 'tot-erin', password => 'right-password', code => hotp($KEY, $login_step, 6), src => '10.1.0.1', now => $login_now);
is($r->[0], 200, "the password and the right code log in");
like(join('', map { $_->[1] } grep { $_->[0] eq 'Set-Cookie' } @{ $r->[1] }), qr/^__Host-aicli_jwt=/, "and the cookie is set");
is(login(user => 'tot-erin', password => 'right-password', code => hotp($KEY, $login_step, 6), src => '10.1.0.1', now => $login_now)->[0], 401,
   "the same code is not accepted again");

is(login(user => 'tot-frank', password => 'right-password', code => 'not-a-code', src => '10.1.0.2', now => $login_now)->[0], 200,
   "an account with no second step logs in with the password; a code is not looked at");

# the second step counts toward the throttle, as a wrong password does
for my $i (1 .. 5) {
    is(login(user => 'tot-gina', password => 'right-password', code => '000000', src => '10.1.0.3', now => $login_now)->[0], 401,
       "a wrong code $i: refused");
}
is(login(user => 'tot-gina', password => 'right-password', code => hotp($KEY, $login_step, 6), src => '10.1.0.3', now => $login_now)->[0], 429,
   "after five wrong codes the account waits, even with the right code");

# --- the state -------------------------------------------------------------------------------------------

{
    open(my $fh, '<', $ENV{AI_AUTH_TOTP}) or die "no secrets file: $!";
    local $/;
    my $raw = <$fh>;
    close $fh;
    like($raw, qr/\Av1\n/, "the secrets file is encrypted (its version line)");
    unlike($raw, qr/tot-erin|right-password|wrong-password/, "and names no account and holds no password in clear");
    like(totp_open($raw), qr/"tot-erin"/, "with the key, the file names the account");
}

# --- a secrets file that is not the state refuses the logins: the password alone does not log in ---
{
    my $file = $ENV{AI_AUTH_TOTP};
    open(my $r, '<', $file) or die "no $file: $!";
    local $/;
    my $saved = <$r>;
    close $r;
    open(my $w, '>', $file) or die "no $file: $!";
    print {$w} "[]";
    close $w;
    my $ok = eval { login(user => 'tot-erin', password => 'right-password', src => '10.1.0.9', now => $login_now); 1 };
    ok(!$ok, "a secrets file that is not the state refuses the login");
    open(my $back, '>', $file) or die "no $file: $!";
    print {$back} $saved;
    close $back;
}

done_testing();
