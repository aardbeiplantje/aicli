#!/usr/bin/perl
# auth.pl's brute-force throttle: an account waits after its failed logins (the wait doubles, at
# most AI_AUTH_LOCK_MAX; a success or AI_AUTH_FAIL_RESET quiet seconds start it again), a source
# address waits after AI_AUTH_SOURCE_LIMIT failures in its window, a try that waits is refused
# with 429 and Retry-After before PAM is asked and is no failure, and the state is a 0600 file of
# the volume with no password in it. PAM is replaced by a stub: only the password 'right-password'.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use Crypt::OpenSSL::RSA ();

require "$FindBin::Bin/../auth.pl";
no warnings 'once';

my $dir = File::Temp::tempdir("aicli_throttle_XXXXXX", TMPDIR => 1, CLEANUP => 1);
local $ENV{AI_AUTH_THROTTLE} = "$dir/throttle.json";
local $ENV{AI_AUTH_REVOKED} = "$dir/revoked.json";
local $ENV{AI_AUTH_STATE} = "$dir/state";
delete $ENV{AI_AUTH_FAIL_LIMIT}; delete $ENV{AI_AUTH_LOCK_BASE}; delete $ENV{AI_AUTH_LOCK_MAX};
delete $ENV{AI_AUTH_FAIL_RESET}; delete $ENV{AI_AUTH_SOURCE_LIMIT}; delete $ENV{AI_AUTH_SOURCE_WINDOW};

my $rsa = Crypt::OpenSSL::RSA->generate_key(2048);
my $asked = 0; # how many times PAM was asked
{
    no warnings 'redefine';
    *main::pam_ok = sub { $asked++; return $_[1] eq 'right-password' ? 1 : 0 };
}

my $BASE = 1_800_000_000;

sub login {
    my (%o) = @_; # user, password, src, now
    my $body = "user=$o{user}&password=$o{password}";
    my $raw = "POST /auth/login HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: $o{src}\r\n"
            . "Content-Length: ".length($body)."\r\n\r\n$body";
    return handle($rsa, parse_request($raw), $o{now});
}

sub header {
    my ($resp, $name) = @_;
    for my $h (@{ $resp->[1] }) { return $h->[1] if lc($h->[0]) eq lc($name) }
    return undef;
}

sub wrong { my (%o) = @_; return login(%o, password => 'wrong-password') }

# --- the account ------------------------------------------------------------------------------------

for my $i (1 .. 5) {
    is(wrong(user => 'dana', src => '10.0.0.1', now => $BASE)->[0], 401, "wrong password $i: refused");
}
is($asked, 5, "PAM was asked for each of the five");

my $r = login(user => 'dana', password => 'right-password', src => '10.0.0.1', now => $BASE);
is($r->[0], 429, "the sixth try waits, even with the right password");
is(header($r, 'Retry-After'), 60, "for the first wait: 60 s");
like($r->[2], qr/too many failed logins: wait 60 s/, "and the answer says so");
is($asked, 5, "PAM was not asked for the refused try");

$r = login(user => 'dana', password => 'right-password', src => '10.0.0.1', now => $BASE + 59);
is($r->[0], 429, "one second before the wait is over: still refused");
is(header($r, 'Retry-After'), 1, "with one second left");
is(load_throttle()->{accounts}{dana}{fails}, 5, "a refused try is not counted as a failure");

$r = login(user => 'dana', password => 'right-password', src => '10.0.0.1', now => $BASE + 60);
is($r->[0], 200, "when the wait is over the right password logs in");
ok(!exists load_throttle()->{accounts}{dana}, "and a success clears the account");

# --- the wait doubles ----------------------------------------------------------------------------------

for my $i (1 .. 5) { wrong(user => 'erin', src => '10.0.0.2', now => $BASE) }
is(wrong(user => 'erin', src => '10.0.0.2', now => $BASE + 60)->[0], 401, "the try after the first wait is PAM's again");
$r = login(user => 'erin', password => 'right-password', src => '10.0.0.2', now => $BASE + 60 + 119);
is($r->[0], 429, "after a sixth failure the wait is 120 s: refused at 119 s");
is(header($r, 'Retry-After'), 1, "with one second left");
$r = login(user => 'erin', password => 'right-password', src => '10.0.0.2', now => $BASE + 60 + 120);
is($r->[0], 200, "and allowed at 120 s");

# --- the cap and the quiet time (the arithmetic, on a state) -------------------------------------------

my $t = { accounts => { cap => { fails => 10, last => $BASE } }, sources => {} };
is(account_wait($t, 'cap', $BASE), 1800, "the wait is capped at AI_AUTH_LOCK_MAX (1800 s, not 60 * 2**5)");
$t->{accounts}{cap}{fails} = 5;
is(account_wait($t, 'cap', $BASE), 60, "five failures: 60 s");
$t->{accounts}{cap}{fails} = 4;
is(account_wait($t, 'cap', $BASE), 0, "four failures: no wait yet");
$t->{accounts}{cap}{fails} = 6;
is(account_wait($t, 'cap', $BASE + 120), 0, "six failures: 120 s, and none left after it");
$t->{accounts}{cap}{fails} = 5;
is(account_wait($t, 'cap', $BASE + 86400), 0, "a day without a failure starts the count again");

{
    local $ENV{AI_AUTH_LOCK_MAX} = 100;
    $t->{accounts}{cap}{fails} = 9;
    is(account_wait($t, 'cap', $BASE), 100, "AI_AUTH_LOCK_MAX names the cap");
    local $ENV{AI_AUTH_LOCK_BASE} = 10;
    $t->{accounts}{cap}{fails} = 6;
    is(account_wait($t, 'cap', $BASE), 20, "and AI_AUTH_LOCK_BASE the first wait");
}

# a quiet day after five failures: the next try is PAM's, and it can log in
for my $i (1 .. 5) { wrong(user => 'fay', src => '10.0.0.3', now => $BASE) }
$r = login(user => 'fay', password => 'right-password', src => '10.0.0.3', now => $BASE + 86400);
is($r->[0], 200, "after a quiet day the account is free again");

# --- the source address --------------------------------------------------------------------------------

my $asked_before_spray = $asked;
for my $i (1 .. 20) {
    wrong(user => "spray$i", src => '10.0.0.9', now => $BASE);
}
$r = login(user => 'spray21', password => 'right-password', src => '10.0.0.9', now => $BASE);
is($r->[0], 429, "a source with twenty failures in its window waits, for a name that has none");
is(header($r, 'Retry-After'), 900, "the wait is the rest of the window (900 s)");
is($asked - $asked_before_spray, 20, "PAM was asked for the twenty failures, and not for the refused try");

$r = login(user => 'spray21', password => 'right-password', src => '10.0.0.10', now => $BASE);
is($r->[0], 200, "another address is not held back by it");

$r = login(user => 'spray22', password => 'right-password', src => '10.0.0.9', now => $BASE + 899);
is($r->[0], 429, "the source waits until its window is over");
$r = login(user => 'spray22', password => 'right-password', src => '10.0.0.9', now => $BASE + 900);
is($r->[0], 200, "and then it may try again");

# --- names that are no account --------------------------------------------------------------------------

for my $i (1 .. 3) {
    is(wrong(user => 'Not A Name', src => '10.0.0.20', now => $BASE)->[0], 401, "a name that is no account: refused");
}
ok(!exists load_throttle()->{accounts}{'Not A Name'}, "and it has no account entry (the source is counted)");

# --- the state -----------------------------------------------------------------------------------------

is((stat $ENV{AI_AUTH_THROTTLE})[2] & 0777, 0600, "the state file has mode 0600");
{
    open(my $fh, '<', $ENV{AI_AUTH_THROTTLE}) or die "no state: $!";
    local $/;
    my $raw = <$fh>;
    close $fh;
    unlike($raw, qr/wrong-password|right-password/, "and it holds no password");
}

# entries that no longer count are dropped when the state is written
login(user => 'zed', password => 'wrong-password', src => '10.0.0.30', now => $BASE + 200_000);
ok(!exists load_throttle()->{sources}{'10.0.0.9'}, "a source whose window is over is dropped from the state");
ok(exists load_throttle()->{accounts}{zed}, "and the new failure is kept");

# --- the answer and its status line ----------------------------------------------------------------------

{
    my $file = "$dir/answer.out";
    open(my $out, '>', $file) or die "no $file: $!";
    _send($out, [429, [['Retry-After', 60]], "too many failed logins: wait 60 s\n"]);
    close $out;
    open(my $in, '<', $file) or die "no $file: $!";
    local $/;
    my $raw = <$in>;
    close $in;
    like($raw, qr{\AHTTP/1\.1 429 Too Many Requests\r\nRetry-After: 60\r\n}, "a 429 is sent with its reason and Retry-After");
}

# --- the admin's unlock --------------------------------------------------------------------------------

for my $i (1 .. 5) { wrong(user => 'una', src => '10.0.0.40', now => $BASE) }
is(login(user => 'una', password => 'right-password', src => '10.0.0.40', now => $BASE)->[0], 429,
   "an account that failed five times waits");
{
    my $out = '';
    {
        local *STDOUT;
        open(STDOUT, '>', \$out) or die "no buffer: $!";
        user_command('unlock', 'una');
        user_command('unlock', 'una');
    }
    like($out, qr/auth: una may try again\n.*auth: una had no failed tries/s, "the admin's unlock forgets the tries (once)");
}
is(login(user => 'una', password => 'right-password', src => '10.0.0.40', now => $BASE)->[0], 200,
   "and the account may log in again at once");

# --- a state file that is there and is not the state refuses the logins (it is not taken for empty) ---
{
    my $file = $ENV{AI_AUTH_THROTTLE};
    open(my $w, '>', $file) or die "no $file: $!";
    print {$w} "not json";
    close $w;
    my $ok = eval { login(user => 'dana', password => 'right-password', src => '10.0.0.50', now => $BASE); 1 };
    ok(!$ok, "a throttle file that is not its state refuses the login");
    unlink $file;
}

done_testing();
