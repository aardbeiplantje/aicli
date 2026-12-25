#!/usr/bin/perl
# auth.pl's secrets file of the two-step logins is encrypted with AI_AUTH_TOTP_KEY: AES-256 in CTR mode
# (Crypt::Rijndael) with a random IV, and an HMAC-SHA256 over the whole (encrypt then MAC). Checked here:
# the seal and the open round trip, a new IV each time, a changed byte refused, a wrong or missing key
# opens nothing and seals nothing, the logins are refused while the file cannot be opened, a file in clear
# is encrypted at the start (and left alone without the key), the RFC's code still checks after that, and
# the session's default lifetime (seven days idle).
use strict; use warnings;

use Test::More;
# auth.pl keeps the two-step secrets encrypted with Crypt::Rijndael (its image has libcrypt-rijndael-perl)
plan skip_all => "Crypt::Rijndael is not installed (the Debian package libcrypt-rijndael-perl)" unless eval {require Crypt::Rijndael; 1};
use FindBin;
use File::Temp ();
use MIME::Base64 ();

require "$FindBin::Bin/../auth.pl";
no warnings 'once';

my $dir = File::Temp::tempdir("aicli_totp_crypt_XXXXXX", TMPDIR => 1, CLEANUP => 1);
local $ENV{AI_AUTH_TOTP} = "$dir/totp.json";
local $ENV{AI_AUTH_TOTP_KEY} = '0123456789abcdef' x 4; # a test key, not a secret

my $RFC   = '12345678901234567890';           # the RFC's test secret: 20 bytes
my $B32   = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ'; # its base32
my $PLAIN = '{"tot-frank":{"secret":"' . $B32 . '","last":null}}';

# runs CODE with STDERR in a string (the start's messages), and returns CODE's result
sub silent {
    my ($code) = @_;
    my $buf = '';
    my $r;
    {
        local *STDERR;
        open(STDERR, '>', \$buf) or die "no buffer: $!";
        $r = $code->();
    }
    return $r;
}

# the error CODE dies with (or '' when it does not die)
sub error_of {
    my ($code) = @_;
    my $ok = eval { silent($code); 1 };
    return $ok ? '' : $@;
}

# --- the key ----------------------------------------------------------------------------------------
is(length(totp_key_bytes()), 32, "a key of 64 hex digits is 32 bytes");
{ local $ENV{AI_AUTH_TOTP_KEY} = 'ab' x 31; ok(!defined totp_key_bytes(), "a short key is no key"); }
{ local $ENV{AI_AUTH_TOTP_KEY} = 'zz' x 32; ok(!defined totp_key_bytes(), "a key that is not hex is no key"); }
{ local $ENV{AI_AUTH_TOTP_KEY}; ok(!defined totp_key_bytes(), "no key is no key"); }

# --- seal and open ----------------------------------------------------------------------------------
my $sealed = totp_seal($PLAIN);
like($sealed, qr/\Av1\n/, "the text starts with its version line");
unlike($sealed, qr/tot-frank|\Q$B32\E/, "the account and the secret are not in clear");
is(totp_open($sealed), $PLAIN, "the key opens what it sealed");
isnt(totp_seal($PLAIN), $sealed, "a new IV each time: the same text seals differently");

my $raw = MIME::Base64::decode_base64(substr($sealed, 3));
is(length($raw), 16 + length($PLAIN) + 32, "the bytes are the IV, the ciphertext (no padding) and the 32-byte MAC");

{
    my $bad = $raw;
    substr($bad, 20, 1) ^= "\x01";   # one bit of the ciphertext
    my $changed = "v1\n" . MIME::Base64::encode_base64($bad, '');
    ok(!defined totp_open($changed), "a changed byte: nothing is opened");
}
{
    my $short = "v1\n" . MIME::Base64::encode_base64(substr($raw, 0, 40), '');
    ok(!defined totp_open($short), "a text too short for an IV and a MAC: nothing is opened");
}
{
    local $ENV{AI_AUTH_TOTP_KEY} = 'f' x 64;
    ok(!defined totp_open($sealed), "a wrong key opens nothing");
}
{
    local $ENV{AI_AUTH_TOTP_KEY};
    ok(!defined totp_open($sealed), "no key opens nothing");
    like(error_of(sub { totp_seal($PLAIN) }), qr/AI_AUTH_TOTP_KEY is not set/, "no key: nothing is sealed (an error)");
}

# --- the file: stored, read, and refused without the key ---------------------------------------------
ok(!totp_enrolled('tot-frank'), "no file: nobody has a secret");
totp_store('tot-frank', $RFC, undef);
ok(totp_enrolled('tot-frank'), "a stored secret enrolls the account");
{
    open(my $fh, '<', $ENV{AI_AUTH_TOTP}) or die "no secrets file: $!";
    local $/;
    my $on_disk = <$fh>;
    close $fh;
    like($on_disk, qr/\Av1\n/, "the file on disk is encrypted");
    unlike($on_disk, qr/tot-frank|\Q$B32\E/, "and holds neither the account nor the secret in clear");
    is((stat $ENV{AI_AUTH_TOTP})[2] & 0777, 0600, "the file has mode 0600");
}
my $now = 1_700_000_000;
ok(totp_check('tot-frank', hotp($RFC, int($now / 30), 6), $now), "the code of the stored secret is right");
{
    local $ENV{AI_AUTH_TOTP_KEY};
    like(error_of(sub { totp_enrolled('tot-frank') }), qr/cannot be opened/,
        "no key: the file cannot be opened, so the logins are refused (an error, not 'no second step')");
    like(error_of(sub { totp_store('tot-gus', $RFC, undef) }), qr/AI_AUTH_TOTP_KEY/,
        "no key: a secret is not stored (the file cannot be opened)");
    {
        local $ENV{AI_AUTH_TOTP} = "$dir/none-yet.json";
        like(error_of(sub { totp_store('tot-gus', $RFC, undef) }), qr/AI_AUTH_TOTP_KEY is not set/,
            "no key and no file yet: nothing is stored");
        ok(!-e "$dir/none-yet.json", "and no file is made");
    }
}
ok(totp_enrolled('tot-frank'), "and the file is as it was: the account is enrolled with the key");

# --- a file in clear (the old format): encrypted at the start ----------------------------------------
{
    my $file = $ENV{AI_AUTH_TOTP};
    open(my $w, '>', $file) or die "no $file: $!";
    print {$w} $PLAIN;
    close $w;

    like(error_of(sub { totp_enrolled('tot-frank') }), qr/is in clear/,
        "a file in clear is an error until it is encrypted");
    {
        local $ENV{AI_AUTH_TOTP_KEY};
        is(silent(sub { totp_migrate() }), 0, "no key: the start encrypts nothing");
        is(do { open(my $r, '<', $file); local $/; <$r> }, $PLAIN, "and the file is left as it was");
    }
    is(silent(sub { totp_migrate() }), 1, "with the key, the start encrypts the file");
    like(do { open(my $r, '<', $file); local $/; <$r> }, qr/\Av1\n/, "the file is encrypted now");
    is((stat $file)[2] & 0777, 0600, "and still mode 0600");
    ok(totp_enrolled('tot-frank'), "the account keeps its second step");
    ok(totp_check('tot-frank', hotp($RFC, int($now / 30) + 1, 6), $now), "its code still checks after the change");
    is(silent(sub { totp_migrate() }), 0, "a second start: nothing to do");
}
{
    my $file = $ENV{AI_AUTH_TOTP};
    open(my $w, '>', $file) or die "no $file: $!";
    print {$w} "[]";
    close $w;
    is(silent(sub { totp_migrate() }), 0, "a file that is not the state is not encrypted, and the start does not die");
    like(error_of(sub { totp_enrolled('tot-frank') }), qr/is in clear/, "and its logins are refused");
    unlink $file;
}

# --- the default session: seven days idle --------------------------------------------------------------
{
    local $ENV{AI_AUTH_LIFETIME};
    is(token_lifetime(), 604800, "a token lasts seven days idle by default");
}

done_testing();
