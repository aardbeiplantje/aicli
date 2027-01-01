#!/usr/bin/perl
# The auth service: the logins of the web interface, and the check of their JWT for nginx
# (auth_request). It runs in a container of its own, with the local accounts of that
# container (PAM, service aicli-auth). Its endpoints:
#   POST /auth/login             user=...&password=...[&code=NNNNNN] -> 200 and the cookie __Host-aicli_jwt,
#                                401 when refused, 429 (Retry-After: seconds) while the account or
#                                the source address waits after failed tries (see "brute force")
#   POST /auth/logout            the cookie cleared
#   GET  /auth/google/start      the sign-in with Google: a redirect to Google (503 when not set up)
#   GET  /auth/google/callback   Google's answer: the cookie and a redirect to / for the account whose
#                                stored address is the one Google verified (403 when none is, 401 for a
#                                token that does not check out, 502 when Google does not answer)
#   GET  /auth/github/start      the sign-in with GitHub: a redirect to GitHub (503 when not set up)
#   GET  /auth/github/callback   GitHub's answer: as the Google one, for the account whose stored address
#                                is one of the verified addresses of the GitHub login (403 when none is)
#   GET  /auth/providers         JSON: which sign-ins are set up here ({"github":false,"google":true}); the
#                                login page shows a button only for those
#   GET  /auth/me                the page's session: 200 {user, totp, fresh} (401 without a login); totp says
#                                whether the account has a second step, fresh whether its sign-in is recent
#   POST /auth/totp/setup        a two-step login for the signed-in account: 200 with its secret and QR code
#                                (409 when it has one, 403 when the sign-in is not recent: AI_AUTH_FRESH)
#   POST /auth/totp/confirm      {"code":"NNNNNN"}: the secret is kept once the app's code is right (401 when not)
#   GET  /auth/verify[?role=R,S] nginx's check: 200 with X-User and X-Roles (the claims of the
#                                JWT in the cookie __Host-aicli_jwt or a Bearer token), 401 when there
#                                is no valid JWT, 403 when the user has none of the roles R, S
# The login page is a static file (ai/ui/login.html, served by nginx). The JWT is RS256, signed with the RSA key of AI_AUTH_KEY (made at the first start, kept in
# the volume). Its claims: sub (the user), roles (the groups of the user that start with
# aicli-), iat, exp, iss. Passwords are never logged, nor the tokens.
#
# The service is one select() loop with timeouts, one request at a time per connection, and
# it does no work for a chat: the pieces that check a request (handle()) are plain functions.
#
# Environment:
#   AI_AUTH_LISTEN    host:port to listen on (default 0.0.0.0:9000)
#   AI_AUTH_KEY       the RSA key file (default /var/lib/aicli-auth/jwt-rsa.pem)
#   AI_AUTH_LIFETIME     seconds a token lasts; renewed in its second half (default 604800: seven days idle)
#   AI_AUTH_API_LIFETIME seconds an API token lasts (POST /auth/api/token, for /api/flm/; default 604800: a week)
#   AI_AUTH_SESSION_MAX  seconds from a login to the end of its session (default 2592000: a month)
#   AI_AUTH_REVOKED      the revocation list (default /var/lib/aicli-auth/revoked.json)
#   AI_AUTH_PAM_SERVICE  the PAM service (default aicli-auth, /etc/pam.d/aicli-auth)
#   AI_AUTH_THROTTLE     the failed-login state (default /var/lib/aicli-auth/throttle.json)
#   AI_AUTH_FAIL_LIMIT   failures of an account before it waits (default 5)
#   AI_AUTH_LOCK_BASE    seconds of the first wait, doubled for each further failure (default 60)
#   AI_AUTH_LOCK_MAX     the longest wait, seconds (default 1800)
#   AI_AUTH_FAIL_RESET   seconds without a failure that start an account's count again (default 86400)
#   AI_AUTH_SOURCE_LIMIT failures from one address within AI_AUTH_SOURCE_WINDOW before it waits (default 20)
#   AI_AUTH_SOURCE_WINDOW the window of that count, seconds (default 900)
#   AI_AUTH_TOTP         the two-step login secrets (default /var/lib/aicli-auth/totp.json, mode 0600, encrypted)
#   AI_AUTH_TOTP_KEY     the key of that file: 64 hex digits (deploy.sh makes it once). Without it, or a wrong one,
#                        the file cannot be opened: TOTP set-up is refused and the logins are refused while it exists
#   AI_AUTH_EMAILS       the addresses of the Google and GitHub sign-ins, per account (default /var/lib/aicli-auth/emails.json, 0600)
#   AI_AUTH_GOOGLE_CLIENT_ID, AI_AUTH_GOOGLE_SECRET  the OAuth client of Google sign-in (unset: it is off)
#   AI_AUTH_GOOGLE_REDIRECT   the callback's address as registered at Google (https://DOMAIN/auth/google/callback)
#   AI_AUTH_GITHUB_CLIENT_ID, AI_AUTH_GITHUB_SECRET  the OAuth app of GitHub sign-in (unset: it is off)
#   AI_AUTH_FRESH        seconds after a sign-in in which the two-step login can be set up on the page (default 300)
#   AI_AUTH_GITHUB_REDIRECT   the callback's address as registered at GitHub (https://DOMAIN/auth/github/callback)
#
# Brute force: an account and a source address are throttled (see "brute force" below); a second
# step (TOTP, RFC 6238) is kept per account, made with `user totp NAME`.
#
# Usage: auth.pl            serve (the accounts of the state are made again first)
#        auth.pl --check   check that the key and PAM are usable, then exit
#        auth.pl user add NAME [ROLE...] | passwd NAME | del NAME | list
#        auth.pl user role add|remove NAME ROLE
#        auth.pl user totp NAME        the two-step login: its secret is shown, and kept when the app's
#                                      code is right (a QR code on a terminal with qrencode)
#        auth.pl user totp off NAME    the two-step login is off again
#        auth.pl user unlock NAME      forget the failed tries of an account (an admin's way out of a wait)
#        auth.pl user email NAME ADDRESS  the account signs in with Google or GitHub too, as this address
#        auth.pl user email off NAME   the sign-in of the account with Google and GitHub is off again
#   (in the container: docker compose exec -it auth perl /usr/local/lib/aicli/auth.pl user add NAME aicli-user)

use strict; use warnings;
use IO::Socket::IP ();
use IO::Select ();
use JSON::XS ();
use MIME::Base64 ();
use Digest::SHA ();
use Crypt::OpenSSL::RSA ();
use Crypt::OpenSSL::Bignum ();
use Authen::PAM ();
use Fcntl ();

our $JSON = JSON::XS->new->canonical->allow_nonref;
our $ISSUER = 'aicli-auth';
our $ROLE_PREFIX = 'aicli-';
# the cookie of a login. A browser takes a __Host- cookie only over https, for this host and for the whole
# site, so another name under the same domain cannot set it
our $COOKIE = '__Host-aicli_jwt';
# its name before 2027-01-01: still read, and the check (/auth/verify) gives the browser the new one. To be
# removed in February 2027: a session ends after a month (AI_AUTH_SESSION_MAX)
our $OLD_COOKIE = 'aicli_jwt';
our $MAX_REQUEST = 8192;

# --- accounts ---------------------------------------------------------------------------------

# a login name, also the name of the Linux account and of the user's directory: lowercase
# letters, digits, and . _ @ + - (an e-mail address is one); it starts with a letter or digit
# (so no "..", no leading dash); never a slash, a colon or a comma (the account files' separators)
sub valid_user {
    my ($name) = @_;
    return defined $name && $name =~ m/\A[a-z0-9][a-z0-9._\@+-]{0,63}\z/ && $name ne 'root';
}

# the roles of a user: the groups that start with aicli- and have the user as a member
sub roles_of {
    my ($user) = @_;
    my %roles;
    my (undef, undef, undef, $pgid) = getpwnam($user);
    if (defined $pgid) {
        my $pname = getgrgid($pgid);
        $roles{$pname} = 1 if defined $pname and index($pname, $ROLE_PREFIX) == 0;
    }
    setgrent();
    while (my ($gname, undef, undef, $members) = getgrent()) {
        next unless index($gname, $ROLE_PREFIX) == 0;
        my %m = map { $_ => 1 } grep { length } split /[ ,]+/, $members // '';
        $roles{$gname} = 1 if $m{$user};
    }
    endgrent();
    return sort keys %roles;
}

# PAM: the password of the user, checked by the account's PAM service. The conversation
# answers the user name and the password, nothing else.
sub pam_ok {
    my ($user, $password) = @_;
    return 0 unless valid_user($user) and defined $password and length $password;
    my $service = $ENV{AI_AUTH_PAM_SERVICE} // 'aicli-auth';
    my $conv = sub {
        my @stack = @_;
        my @resp;
        while (@stack) {
            my $code = shift @stack;
            shift @stack;
            my $answer;
            $answer = $user if $code == Authen::PAM::PAM_PROMPT_ECHO_ON();
            $answer = $password if $code == Authen::PAM::PAM_PROMPT_ECHO_OFF();
            push @resp, Authen::PAM::PAM_SUCCESS(), $answer;
        }
        return @resp, Authen::PAM::PAM_SUCCESS();
    };
    my $pamh;
    my $rc = Authen::PAM::pam_start($service, $user, $conv, $pamh);
    return 0 unless $rc == Authen::PAM::PAM_SUCCESS();
    my $ok = Authen::PAM::pam_authenticate($pamh, Authen::PAM::PAM_SILENT() | Authen::PAM::PAM_DISALLOW_NULL_AUTHTOK()) == Authen::PAM::PAM_SUCCESS()
        && Authen::PAM::pam_acct_mgmt($pamh, Authen::PAM::PAM_SILENT()) == Authen::PAM::PAM_SUCCESS();
    Authen::PAM::pam_end($pamh, 0);
    return $ok ? 1 : 0;
}

# --- the accounts, kept in the volume ----------------------------------------------------------
# PAM reads /etc/passwd and /etc/shadow, which a container rebuild throws away. A bind mount
# over those files does not work: useradd and passwd replace them by a rename, which a mount
# point refuses. So the files themselves are kept: a copy of the four account files is in
# AI_AUTH_STATE (the volume), copied in at every start and copied out after every admin change.
# The copy is the whole file: a system account that a newer image adds is missing from the copy
# until the copy is removed (then the image's files are taken again, and the accounts of the
# admin are gone too: they are kept only in the copy).

our $ETC_DEFAULT = '/etc';
our $STATE_DEFAULT = '/var/lib/aicli-auth/etc';
our @ACCOUNT_FILES = (
    [ 'passwd', 0644 ], [ 'group', 0644 ], [ 'shadow', 0640 ], [ 'gshadow', 0640 ],
);

# the commands that change the system; a test replaces it
our $RUN = sub {
    my @cmd = @_;
    system { $cmd[0] } @cmd;
    return $? == 0;
};

# a command that reads its input from standard input (the hash for chpasswd): no shell, the
# input is written to it
our $RUN_IN = sub {
    my ($input, @cmd) = @_;
    open(my $pipe, '|-', @cmd) or return 0;
    print {$pipe} $input;
    close($pipe);
    return $? == 0;
};

sub valid_role {
    my ($name) = @_;
    return defined $name && $name =~ m/\Aaicli-[a-z0-9_-]{1,27}\z/;
}

sub etc_dir { return $ENV{AI_AUTH_ETC} // $ETC_DEFAULT }
sub state_dir { return $ENV{AI_AUTH_STATE} // $STATE_DEFAULT }

# the bytes of a file, or undef
sub _slurp {
    my ($file) = @_;
    open(my $fh, '<', $file) or return undef;
    binmode $fh;
    local $/;
    my $data = <$fh>;
    close $fh;
    return $data;
}

# write FILE with DATA and MODE, through a temp name in the same directory (so it is one rename)
sub _replace {
    my ($file, $data, $mode, $owner_group) = @_;
    my $tmp = "$file.new";
    unlink $tmp;
    sysopen(my $fh, $tmp, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), $mode)
        or die "auth: cannot write $tmp: $!\n";
    binmode $fh;
    print {$fh} $data;
    close $fh or die "auth: cannot write $tmp: $!\n";
    if (defined $owner_group and $> == 0) { # the group of shadow: root only
        chown(0, $owner_group, $tmp) or die "auth: cannot chown $tmp: $!\n";
    }
    chmod($mode, $tmp);
    rename($tmp, $file) or die "auth: cannot replace $file: $!\n";
    return;
}

# copy the account files of /etc to the state
sub save_accounts {
    my $dir = state_dir();
    if (!-d $dir) {
        require File::Path;
        File::Path::make_path($dir, { mode => 0700 });
    }
    for my $f (@ACCOUNT_FILES) {
        my $data = _slurp(etc_dir()."/$f->[0]");
        die "auth: cannot read ".etc_dir()."/$f->[0]\n" unless defined $data;
        _replace("$dir/$f->[0]", $data, 0600);
    }
    return;
}

# copy the state back to /etc at a start, when the state has the files
sub restore_accounts {
    my $dir = state_dir();
    my @have = grep { -f "$dir/$_->[0]" } @ACCOUNT_FILES;
    return 0 unless @have == @ACCOUNT_FILES;
    my $shadow_gid = (getgrnam('shadow'))[2];
    for my $f (@ACCOUNT_FILES) {
        my $data = _slurp("$dir/$f->[0]");
        die "auth: cannot read $dir/$f->[0]\n" unless defined $data;
        my $owner = $f->[0] =~ m/shadow/ ? $shadow_gid : undef;
        _replace(etc_dir()."/$f->[0]", $data, $f->[1], $owner);
    }
    print STDERR "auth: accounts restored from $dir\n";
    return 1;
}

# the admin commands: user add|passwd|del|list, role add|remove
# --- passwords: the rules of this app and the hash are here, not in the system's passwd (which
# has rules of its own). The password is read here, checked here, hashed here (SHA-512 crypt,
# AI_AUTH_ROUNDS rounds, the length AI_AUTH_MINLEN); chpasswd -e only stores the hash.
our $PW_ALPHABET = join '', ('.', '/', 0 .. 9, 'A' .. 'Z', 'a' .. 'z');
sub min_password { return $ENV{AI_AUTH_MINLEN} // 10 }
sub hash_rounds  { return $ENV{AI_AUTH_ROUNDS} // 100000 }

# the reason a password is no good for an account, or undef
sub password_problem {
    my ($name, $pw) = @_;
    return 'a password is wanted' unless defined $pw and length $pw;
    return 'the password is shorter than '.min_password().' characters' if length($pw) < min_password();
    return 'the password is printable ASCII (no control characters)' unless $pw =~ m/\A[\x20-\x7e]+\z/;
    return 'the password is the account name' if lc($pw) eq lc($name // '');
    return undef;
}

# a SHA-512 crypt hash ($6$) of the password, with a random salt
sub hash_password {
    my ($pw) = @_;
    open(my $fh, '<:raw', '/dev/urandom') or die "auth: no /dev/urandom: $!\n";
    my $got = read($fh, my $bytes, 16);
    close $fh;
    die "auth: no random bytes\n" unless defined $got and $got == 16;
    my $salt = join '', map { substr($PW_ALPHABET, ord(substr($bytes, $_, 1)) % 64, 1) } 0 .. 15;
    my $hash = crypt($pw, sprintf('$6$rounds=%d$%s', hash_rounds(), $salt));
    die "auth: this system cannot make a SHA-512 hash\n" unless defined $hash and $hash =~ m/\A\$6\$/;
    return $hash;
}

# one line from the terminal with the echo off, or from the input when there is no terminal
sub read_password {
    my ($prompt) = @_;
    print STDERR $prompt;
    my $tty = -t STDIN;
    my ($termios, $lflag);
    if ($tty) {
        require POSIX;
        $termios = POSIX::Termios->new;
        $termios->getattr(0);
        $lflag = $termios->getlflag;
        $termios->setlflag($lflag & ~POSIX::ECHO());
        $termios->setattr(0, POSIX::TCSANOW());
    }
    my $line = <STDIN>;
    if ($tty) {
        $termios->setlflag($lflag);
        $termios->setattr(0, POSIX::TCSANOW());
        print STDERR "\n";
    }
    return undef unless defined $line;
    $line =~ s/\r?\n\z//;
    return $line;
}

# the password of an account: asked twice, kept to the rules, stored as its hash
sub set_password {
    my ($name) = @_;
    my $first = read_password("new password for $name: ");
    my $again = read_password("again: ");
    die "auth: the two passwords differ\n" unless defined $first and defined $again and $first eq $again;
    if (defined(my $why = password_problem($name, $first))) { die "auth: $why\n" }
    $RUN_IN->("$name:".hash_password($first)."\n", 'chpasswd', '-e')
        or die "auth: could not store the password of $name\n";
    return 1;
}

sub user_command {
    my (@args) = @_;
    my $cmd = shift(@args) // '';
    if ($cmd eq 'add') {
        my ($name, @roles) = @args;
        die "auth: a user name: lowercase letters, digits and . _ @ + - (an e-mail address is one), up to 64\n" unless valid_user($name);
        die "auth: $name exists\n" if getpwnam($name);
        for my $r (@roles) { die "auth: $r is no role (aicli-...)\n" unless valid_role($r) }
        $RUN->('useradd', '-M', '-s', '/usr/sbin/nologin', '-U', $name) or die "auth: useradd failed\n";
        my $acct = ensure_account_id($name);
        for my $r (@roles) {
            $RUN->('groupadd', '-f', $r) or die "auth: groupadd $r failed\n";
            $RUN->('gpasswd', '-a', $name, $r) or die "auth: gpasswd failed\n";
        }
        set_password($name);
        save_accounts();
        print "auth: $name added (roles: @roles), account $acct\n";
    } elsif ($cmd eq 'passwd') {
        my ($name) = @args;
        die "auth: no account ".($name // '')."\n" unless $name and getpwnam($name);
        set_password($name);
        save_accounts();
        revoke_user($name, time());
    } elsif ($cmd eq 'role') {
        my ($op, $name, $r) = @args;
        die "auth: no account ".($name // '')."\n" unless $name and getpwnam($name);
        die "auth: ".($r // '')." is no role (aicli-...)\n" unless valid_role($r);
        if (($op // '') eq 'add') {
            $RUN->('groupadd', '-f', $r) or die "auth: groupadd $r failed\n";
            $RUN->('gpasswd', '-a', $name, $r) or die "auth: gpasswd failed\n";
        } elsif (($op // '') eq 'remove') {
            $RUN->('gpasswd', '-d', $name, $r) or die "auth: gpasswd failed\n";
        } else {
            die "auth: role add|remove NAME ROLE\n";
        }
        save_accounts();
    } elsif ($cmd eq 'del') {
        my ($name) = @args;
        die "auth: no account ".($name // '')."\n" unless $name and getpwnam($name);
        $RUN->('userdel', $name) or die "auth: userdel failed\n";
        save_accounts();
        revoke_user($name, time());
        totp_remove($name);
        email_remove($name);
        print "auth: $name deleted\n";
    } elsif ($cmd eq 'unlock') {
        # the failed tries of an account are forgotten (an admin's way out of a wait; not a password)
        my ($name) = @args;
        die "auth: user unlock NAME\n" unless valid_user($name);
        my $t = load_throttle();
        my $was = delete $t->{accounts}{$name};
        save_throttle($t, time());
        print $was ? "auth: $name may try again\n" : "auth: $name had no failed tries\n";
    } elsif ($cmd eq 'email') {
        my ($op, @rest) = @args;
        if (($op // '') eq 'off') {
            my ($name) = @rest;
            die "auth: user email off NAME\n" unless defined $name;
            email_remove($name) or die "auth: $name has no sign-in address\n";
            print "auth: $name has no sign-in address now\n";
        } else {
            die "auth: user email NAME ADDRESS | user email off NAME\n" unless defined $op and defined $rest[0];
            my $clean = email_set($op, $rest[0]);
            print "auth: $op signs in with Google or GitHub as $clean\n";
        }
    } elsif ($cmd eq 'totp') {
        my ($op, $name) = @args;
        if (($op // '') eq 'off') {
            die "auth: user totp off NAME\n" unless defined $name;
            totp_remove($name) or die "auth: $name has no two-step login\n";
            print "auth: two-step login is off for $name\n";
        } else {
            totp_enroll_command($op);
        }
    } elsif ($cmd eq 'list') {
        setpwent();
        while (my ($name) = getpwent()) {
            my @roles = roles_of($name);
            print "$name  roles: @roles\n" if @roles;
        }
        endpwent();
    } else {
        die "auth: user add NAME [ROLE...] | passwd NAME | del NAME | list\n        role add|remove NAME ROLE\n        totp NAME (the two-step login: its code is shown and asked) | totp off NAME\n        unlock NAME (forget an account's failed tries)\n        email NAME ADDRESS | email off NAME (the address of the Google and GitHub sign-ins)\n";
    }
    return 0;
}

# --- the key and the JWT -----------------------------------------------------------------------

# the RSA key of the tokens: read from the file, or made (2048 bits) and written with mode 0600
sub load_key {
    my ($file) = @_;
    if (-e $file) {
        open(my $fh, '<', $file) or die "auth: cannot read $file: $!\n";
        local $/;
        my $pem = <$fh>;
        close $fh;
        my $rsa = Crypt::OpenSSL::RSA->new_private_key($pem)
            or die "auth: $file is not an RSA private key\n";
        return $rsa;
    }
    my $rsa = Crypt::OpenSSL::RSA->generate_key(2048);
    sysopen(my $fh, $file, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0600)
        or die "auth: cannot write $file: $!\n";
    print {$fh} $rsa->get_private_key_string();
    close $fh;
    return $rsa;
}

sub _sign_rs256 {
    my ($rsa, $data) = @_;
    $rsa->use_sha256_hash();
    $rsa->use_pkcs1_padding() if $rsa->can('use_pkcs1_padding');
    return $rsa->sign($data);
}

# a token for the user; the claims are the given ones, plus iss, iat and exp
# a token: sid is the login (kept by every renewal, revoked by logout), ses the time of the
# login (the session ends session_max seconds after it), iat and exp the token's own life
# The account ID of a login: a UUID in the passwd comment (GECOS), in its "other" subfield (the
# fifth, after full name, room, work phone and home phone), as aicli=<uuid>. Several key=value
# entries of that subfield are separated by ';'. The account of the projects is the UUID without
# its dashes (32 hex digits), see the broker's names.
sub gecos_of { my ($name) = @_; my @pw = getpwnam($name); return @pw ? ($pw[6] // '') : undef }

sub account_id {
    my ($name) = @_;
    my $g = gecos_of($name) // return undef;
    my ($other) = (split /,/, $g, -1)[4] // '';
    my ($uuid) = $other =~ m/(?:\A|;)aicli=([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})(?:;|\z)/;
    return undef unless defined $uuid;
    (my $id = $uuid) =~ tr/-//d;
    return $id;
}

# a new UUID (version 4, from the system's random source)
sub new_uuid {
    open(my $r, '<:raw', '/dev/urandom') or die "auth: no random source: $!\n";
    read($r, my $raw, 16) == 16 or die "auth: no random source\n";
    close($r);
    my @b = unpack('C16', $raw);
    $b[6] = ($b[6] & 0x0f) | 0x40;   # version 4
    $b[8] = ($b[8] & 0x3f) | 0x80;   # RFC 4122 variant
    my $h = join('', map {sprintf('%02x', $_)} @b);
    return join('-', substr($h, 0, 8), substr($h, 8, 4), substr($h, 12, 4), substr($h, 16, 4), substr($h, 20, 12));
}

# the account ID of a login, made (and kept in the passwd comment) when it has none yet
sub ensure_account_id {
    my ($name) = @_;
    my $id = account_id($name);
    return $id if defined $id;
    my $g = gecos_of($name) // die "auth: no account $name\n";
    my @f = split /,/, $g, -1;
    push @f, '' while @f < 5;
    my $other = $f[4] // '';
    $f[4] = length($other) ? "$other;aicli=".new_uuid() : 'aicli='.new_uuid();
    my $new = join(',', @f);
    $RUN->('usermod', '-c', $new, $name) or die "auth: usermod -c for $name failed\n";
    save_accounts();
    return account_id($name) // die "auth: the account ID of $name is not kept\n";
}

sub jwt_create {
    my ($rsa, $user, $roles, $lifetime, $now, $ses, $sid, $aud) = @_;
    my $acct_of = account_id($user); # undef for a login that is not in the passwd (tests)
    $now //= time();
    $ses //= $now;
    $sid //= new_sid();
    my $header = MIME::Base64::encode_base64url($JSON->encode({ alg => 'RS256', typ => 'JWT' }));
    my $payload = MIME::Base64::encode_base64url($JSON->encode({
        iss => $ISSUER, sub => $user, roles => [ @$roles ], sid => $sid, ses => $ses,
        iat => $now, exp => $now + $lifetime,
        ($acct_of ? (acct => $acct_of) : ()),
        ($aud ? (aud => $aud) : ()), # a token for one service (an API token), not a login
    }));
    my $signed = "$header.$payload";
    my $sig = _sign_rs256($rsa, $signed);
    return "$signed." . MIME::Base64::encode_base64url($sig);
}

# the claims of a valid token, or undef (the reason goes to the log by the caller)
sub jwt_verify {
    my ($rsa, $token, $now) = @_;
    $now //= time();
    return (undef, 'no token') unless defined $token and length $token;
    my ($h, $p, $s, @rest) = split /\./, $token, -1;
    return (undef, 'not a compact JWS') if @rest or !defined $s or !length $s;
    my $head = eval { $JSON->decode(MIME::Base64::decode_base64url($h)) };
    return (undef, 'bad header') unless ref $head eq 'HASH';
    return (undef, 'algorithm not RS256') unless ($head->{alg} // '') eq 'RS256';
    my $sig = MIME::Base64::decode_base64url($s);
    $rsa->use_sha256_hash();
    $rsa->use_pkcs1_padding() if $rsa->can('use_pkcs1_padding');
    return (undef, 'bad signature') unless $rsa->verify("$h.$p", $sig);
    my $claims = eval { $JSON->decode(MIME::Base64::decode_base64url($p)) };
    return (undef, 'bad payload') unless ref $claims eq 'HASH';
    return (undef, 'wrong issuer') unless ($claims->{iss} // '') eq $ISSUER;
    return (undef, 'no user') unless valid_user($claims->{sub});
    return (undef, 'expired') unless defined $claims->{exp} and $claims->{exp} > $now;
    return (undef, 'issued in the future') if ($claims->{iat} // 0) > $now + 60;
    return ($claims, undef);
}

# --- sessions: renewal and the revocation list --------------------------------------------------
# A login lasts token_lifetime() seconds; a request in the second half of that gets a new token
# (the roles read again, the account must still exist), so the user stays logged in while in use.
# The session as a whole ends session_max() seconds after the login: then a login is needed.
# Revoked: a session (logout), or every session of a user before a time (user del, passwd).
# The list is a JSON file in the volume, entries are dropped when their session has ended.

our $REVOKED_DEFAULT = '/var/lib/aicli-auth/revoked.json';

sub token_lifetime { return $ENV{AI_AUTH_LIFETIME} // 604800 }
sub session_max    { return $ENV{AI_AUTH_SESSION_MAX} // 2592000 }
sub api_lifetime   { return $ENV{AI_AUTH_API_LIFETIME} // 604800 }

# the services that take an API token (its aud claim), see /auth/api/token
our %API_AUDIENCE = map {($_ => 1)} qw(flm);
sub revoked_file   { return $ENV{AI_AUTH_REVOKED} // $REVOKED_DEFAULT }

# a random id of 16 bytes, base64url
sub new_sid {
    open(my $fh, '<:raw', '/dev/urandom') or die "auth: no /dev/urandom: $!\n";
    my $n = read($fh, my $bytes, 16);
    close $fh;
    die "auth: no random bytes\n" unless defined $n and $n == 16;
    return MIME::Base64::encode_base64url($bytes);
}

sub load_revoked {
    my $file = revoked_file();
    return { sessions => {}, users => {} } unless -e $file;
    my $data = _slurp($file);
    my $r = defined $data ? eval { $JSON->decode($data) } : undef;
    return { sessions => {}, users => {} } unless ref $r eq 'HASH';
    $r->{sessions} //= {};
    $r->{users} //= {};
    return $r;
}

sub save_revoked {
    my ($r, $now) = @_;
    # the sessions that have ended are not needed any more
    for my $sid (keys %{ $r->{sessions} }) {
        delete $r->{sessions}{$sid} if $r->{sessions}{$sid} < $now;
    }
    my $file = revoked_file();
    my ($dir) = $file =~ m{\A(.*)/[^/]*\z};
    if (defined $dir and length $dir and !-d $dir) {
        require File::Path;
        File::Path::make_path($dir, { mode => 0700 });
    }
    _replace($file, $JSON->encode($r), 0600);
    return;
}

# the session of the claims is over for good (logout)
sub revoke_session {
    my ($claims, $now) = @_;
    my $r = load_revoked();
    $r->{sessions}{$claims->{sid}} = ($claims->{ses} // $claims->{iat}) + session_max();
    save_revoked($r, $now);
    return;
}

# every session of the user that began before now is over (the account was deleted or its
# password changed)
sub revoke_user {
    my ($name, $now) = @_;
    my $r = load_revoked();
    $r->{users}{$name} = $now;
    save_revoked($r, $now);
    return;
}

sub is_revoked {
    my ($claims, $r) = @_;
    return 1 if defined $claims->{sid} and exists $r->{sessions}{$claims->{sid}};
    my $since = $r->{users}{$claims->{sub}};
    return 1 if defined $since and ($claims->{ses} // $claims->{iat}) <= $since;
    return 0;
}

# --- brute force: the throttle of the logins ----------------------------------------------------
# A login that fails is counted twice: for its account (the user name, also a name that is no
# account, so guesses sprayed over many names count) and for its source address (X-Forwarded-For,
# which nginx sets to its $remote_addr). An account that has failed AI_AUTH_FAIL_LIMIT times since
# its last success waits: AI_AUTH_LOCK_BASE seconds after that failure, doubled for each further
# failure, at most AI_AUTH_LOCK_MAX. AI_AUTH_FAIL_RESET seconds without a failure start its count
# again. A source that has failed AI_AUTH_SOURCE_LIMIT times within AI_AUTH_SOURCE_WINDOW seconds
# waits until that window is over. A try that has to wait is refused with 429 and Retry-After,
# before PAM or the second step is asked, and it is not a failure: a waiting account does not wait
# longer for it. The state is a JSON file in the volume (AI_AUTH_THROTTLE), so a restart keeps it.

our $THROTTLE_DEFAULT = '/var/lib/aicli-auth/throttle.json';

sub throttle_file { return $ENV{AI_AUTH_THROTTLE} // $THROTTLE_DEFAULT }
sub fail_limit    { return $ENV{AI_AUTH_FAIL_LIMIT} // 5 }
sub lock_base     { return $ENV{AI_AUTH_LOCK_BASE} // 60 }
sub lock_max      { return $ENV{AI_AUTH_LOCK_MAX} // 1800 }
sub fail_reset    { return $ENV{AI_AUTH_FAIL_RESET} // 86400 }
sub source_limit  { return $ENV{AI_AUTH_SOURCE_LIMIT} // 20 }
sub source_window { return $ENV{AI_AUTH_SOURCE_WINDOW} // 900 }

# the state, written as a whole (a temp name in the same directory, then a rename)
sub _write_state {
    my ($file, $data) = @_;
    my ($dir) = $file =~ m{\A(.*)/[^/]*\z};
    if (defined $dir and length $dir and !-d $dir) {
        require File::Path;
        File::Path::make_path($dir, { mode => 0700 });
    }
    _replace($file, $data, 0600);
    return;
}

# the state of the throttle. A file that is there and cannot be read or parsed is an error (the login
# is refused): taking it for empty would drop every wait.
sub load_throttle {
    my $file = throttle_file();
    return { accounts => {}, sources => {} } unless -e $file;
    my $data = _slurp($file);
    die "auth: cannot read $file\n" unless defined $data;
    my $t = eval { $JSON->decode($data) };
    die "auth: $file is not the throttle's state\n" unless ref $t eq 'HASH';
    $t->{accounts} = {} unless ref $t->{accounts} eq 'HASH';
    $t->{sources}  = {} unless ref $t->{sources} eq 'HASH';
    return $t;
}

# the entries that no longer count are dropped, then the state is written
sub save_throttle {
    my ($t, $now) = @_;
    for my $u (keys %{ $t->{accounts} }) {
        delete $t->{accounts}{$u} if $now - ($t->{accounts}{$u}{last} // 0) >= fail_reset();
    }
    for my $s (keys %{ $t->{sources} }) {
        delete $t->{sources}{$s} if $now - ($t->{sources}{$s}{since} // 0) >= source_window();
    }
    _write_state(throttle_file(), $JSON->encode($t));
    return;
}

# the seconds an account must still wait before its next try (0: it may try now)
sub account_wait {
    my ($t, $user, $now) = @_;
    my $e = $t->{accounts}{$user} or return 0;
    my $fails = $e->{fails} // 0;
    my $last = $e->{last} // 0;
    return 0 if $fails < fail_limit() or $now - $last >= fail_reset();
    my $steps = $fails - fail_limit();
    $steps = 30 if $steps > 30; # no overflow: the lock is capped below anyway
    my $lock = lock_base() * 2 ** $steps;
    $lock = lock_max() if $lock > lock_max();
    my $wait = $last + $lock - $now;
    return $wait > 0 ? $wait : 0;
}

# the seconds a source must still wait (0: it may try now)
sub source_wait {
    my ($t, $src, $now) = @_;
    my $e = $t->{sources}{$src} or return 0;
    my $since = $e->{since} // 0;
    return 0 if $now - $since >= source_window() or ($e->{fails} // 0) < source_limit();
    my $wait = $since + source_window() - $now;
    return $wait > 0 ? $wait : 0;
}

# the seconds to wait before this try: the longer of the account's and the source's wait
sub throttle_wait {
    my ($t, $user, $src, $now) = @_;
    my $a = defined $user ? account_wait($t, $user, $now) : 0;
    my $s = source_wait($t, $src, $now);
    return $a > $s ? $a : $s;
}

# a failed login: counted for the account (when it has a name that can be one) and the source
sub record_failure {
    my ($t, $user, $src, $now) = @_;
    if (defined $user) {
        my $e = $t->{accounts}{$user} //= { fails => 0, last => $now };
        $e->{fails} = 0 if $now - ($e->{last} // 0) >= fail_reset();
        $e->{fails}++;
        $e->{last} = $now;
    }
    my $s = $t->{sources}{$src} //= { fails => 0, since => $now };
    if ($now - ($s->{since} // 0) >= source_window()) {
        $s->{fails} = 0;
        $s->{since} = $now;
    }
    $s->{fails}++;
    return;
}

# the address a login comes from: nginx's $remote_addr in X-Forwarded-For (it replaces any value
# the client sent), else 'unknown' (one bucket for those)
sub source_of {
    my ($req) = @_;
    my $x = $req->{headers}{'x-forwarded-for'} // '';
    $x =~ s/\A\s+|\s+\z//g;
    return length($x) ? substr($x, 0, 64) : 'unknown';
}

# --- two-step login: TOTP (RFC 6238: the codes of Google Authenticator and the like) ---------------
# An account can have a secret (base32, 160 bits, made by `auth.pl user totp NAME`). Its login then
# needs the password and the code of the app: 6 digits from HMAC-SHA1 of the time in 30 s steps.
# A code is for the step it was made in, or the one before or after (clocks may differ), and each
# step is accepted once: the last one used is kept. Secrets are in AI_AUTH_TOTP, a file in the volume with
# mode 0600, as the RSA key is, and it is encrypted with AI_AUTH_TOTP_KEY (see totp_seal). The HMAC is
# Digest::SHA, core Perl; the AES is Crypt::Rijndael, the Debian package libcrypt-rijndael-perl.

our $TOTP_DEFAULT = '/var/lib/aicli-auth/totp.json';
our $TOTP_STEP    = 30;
our $TOTP_DIGITS  = 6;
our $TOTP_WINDOW  = 1;   # the steps either side of the current one
our $B32 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

sub totp_file { return $ENV{AI_AUTH_TOTP} // $TOTP_DEFAULT }

# --- the encryption of that file -------------------------------------------------------------------
# The file is ciphertext: AES-256 in CTR mode with a random IV (Crypt::Rijndael, loaded when it is used),
# and an HMAC-SHA256 over the version, the IV and the ciphertext (encrypt then MAC). The two keys are the
# HMAC-SHA256 of the master key with the labels 'enc' and 'mac'. The master key is AI_AUTH_TOTP_KEY, 64 hex
# digits. Without it, or with a wrong one, nothing in the file can be read, and nothing can be written.
our $TOTP_MAGIC = "v1\n";

# the master key's bytes, or undef when AI_AUTH_TOTP_KEY is not 64 hex digits
sub totp_key_bytes {
    my $hex = $ENV{AI_AUTH_TOTP_KEY};
    return undef unless defined $hex and $hex =~ m/\A[0-9a-fA-F]{64}\z/;
    return pack('H*', $hex);
}

# the encryption key and the MAC key, or an empty list without a master key
sub _totp_keys {
    my $master = totp_key_bytes();
    return () unless defined $master;
    return (Digest::SHA::hmac_sha256('enc', $master), Digest::SHA::hmac_sha256('mac', $master));
}

# the text of the file for PLAIN (the JSON of the secrets). Dies without the key: a secret is not kept in clear.
sub totp_seal {
    my ($plain) = @_;
    my ($enc, $mac) = _totp_keys();
    die "auth: AI_AUTH_TOTP_KEY is not set (64 hex digits): the two-step secrets cannot be kept\n" unless defined $mac;
    require Crypt::Rijndael;
    my $iv  = random_bytes(16);
    my $ctr = Crypt::Rijndael->new($enc, Crypt::Rijndael::MODE_CTR());
    $ctr->set_iv($iv);
    my $ct  = $ctr->encrypt($plain);
    my $tag = Digest::SHA::hmac_sha256($TOTP_MAGIC . $iv . $ct, $mac);
    return $TOTP_MAGIC . MIME::Base64::encode_base64($iv . $ct . $tag, '') . "\n";
}

# the JSON text in the file's DATA, or undef when it cannot be opened (no key, a wrong key, a changed file)
sub totp_open {
    my ($data) = @_;
    my ($enc, $mac) = _totp_keys();
    return undef unless defined $mac;
    return undef unless defined $data and index($data, $TOTP_MAGIC) == 0;
    my $raw = MIME::Base64::decode_base64(substr($data, length $TOTP_MAGIC));
    return undef if length($raw) < 16 + 32;
    my $iv  = substr($raw, 0, 16);
    my $tag = substr($raw, -32);
    my $ct  = substr($raw, 16, length($raw) - 48);
    return undef unless _same($tag, Digest::SHA::hmac_sha256($TOTP_MAGIC . $iv . $ct, $mac));
    require Crypt::Rijndael;
    my $ctr = Crypt::Rijndael->new($enc, Crypt::Rijndael::MODE_CTR());
    $ctr->set_iv($iv);
    return $ctr->decrypt($ct);
}

sub base32_encode {
    my ($bytes) = @_;
    my ($bits, $n, $out) = (0, 0, '');
    for my $c (split //, $bytes) {
        $bits = (($bits << 8) | ord($c)) & 0xffff;
        $n += 8;
        while ($n >= 5) {
            $n -= 5;
            $out .= substr($B32, ($bits >> $n) & 31, 1);
        }
    }
    $out .= substr($B32, ($bits << (5 - $n)) & 31, 1) if $n > 0;
    return $out;
}

# the bytes of a base32 text (RFC 4648; case, spaces and '=' are not looked at), or undef
sub base32_decode {
    my ($text) = @_;
    return undef unless defined $text;
    (my $s = uc $text) =~ s/[\s=]//g;
    return undef unless length $s and $s =~ m/\A[A-Z2-7]+\z/;
    my ($bits, $n, $out) = (0, 0, '');
    for my $c (split //, $s) {
        $bits = (($bits << 5) | index($B32, $c)) & 0xffff;
        $n += 5;
        if ($n >= 8) {
            $n -= 8;
            $out .= chr(($bits >> $n) & 0xff);
        }
    }
    return $out;
}

# the code of a counter (RFC 4226): HMAC-SHA1, the dynamic truncation, DIGITS decimal digits
sub hotp {
    my ($key, $counter, $digits) = @_;
    my $h = Digest::SHA::hmac_sha1(pack('NN', int($counter / 4294967296), $counter % 4294967296), $key);
    my $off = ord(substr($h, -1)) & 0x0f;
    my $bin = unpack('N', substr($h, $off, 4)) & 0x7fffffff;
    return sprintf('%0*d', $digits, $bin % 10 ** $digits);
}

# equal strings, in the time of their length (a code is compared without an early exit)
sub _same {
    my ($x, $y) = @_;
    return 0 unless length($x) == length($y);
    my $d = 0;
    $d |= ord(substr($x, $_, 1)) ^ ord(substr($y, $_, 1)) for 0 .. length($x) - 1;
    return $d == 0 ? 1 : 0;
}

# the secrets of the two-step logins. No file: nobody has one. A file that is there and cannot be read,
# opened or parsed is an error: taking it for empty would let every password log in without its second
# step. A file in clear (the old format) is an error too, until the service has encrypted it (totp_migrate).
sub load_totp {
    my $file = totp_file();
    return {} unless -e $file;
    my $data = _slurp($file);
    die "auth: cannot read $file\n" unless defined $data;
    die "auth: $file is in clear: set AI_AUTH_TOTP_KEY and start the service, it is encrypted then\n"
        unless index($data, $TOTP_MAGIC) == 0;
    my $plain = totp_open($data);
    die "auth: $file cannot be opened: AI_AUTH_TOTP_KEY is missing or wrong\n" unless defined $plain;
    my $r = eval { $JSON->decode($plain) };
    die "auth: $file is not the two-step logins' state\n" unless ref $r eq 'HASH';
    return $r;
}

# all the secrets, written to the file (encrypted)
sub save_totp {
    my ($all) = @_;
    _write_state(totp_file(), totp_seal($JSON->encode($all)));
    return;
}

# at the start: a file in clear (the old format) is encrypted with AI_AUTH_TOTP_KEY. Without the key it is
# left as it is, and the logins are refused while it is there (load_totp). A file that cannot be parsed is
# said, not fatal: the service starts, and the logins are refused.
sub totp_migrate {
    my $file = totp_file();
    return 0 unless -e $file;
    my $data = _slurp($file);
    unless (defined $data) {
        print STDERR "auth: cannot read $file\n";
        return 0;
    }
    return 0 if index($data, $TOTP_MAGIC) == 0;
    my $all = eval { $JSON->decode($data) };
    unless (ref $all eq 'HASH') {
        print STDERR "auth: $file is not the two-step logins' state: its logins are refused\n";
        return 0;
    }
    unless (defined totp_key_bytes()) {
        print STDERR "auth: $file is in clear and AI_AUTH_TOTP_KEY is not set: its logins are refused until it is\n";
        return 0;
    }
    save_totp($all);
    print STDERR "auth: $file encrypted (AI_AUTH_TOTP_KEY)\n";
    return 1;
}

sub totp_enrolled {
    my ($user) = @_;
    return 0 unless defined $user;
    return ref(load_totp()->{$user}) eq 'HASH' ? 1 : 0;
}

# the step a code is for, among the steps around $now and after $last (the last step used), or undef
sub totp_step_of {
    my ($key, $code, $now, $last) = @_;
    return undef unless defined $code and length($code) == $TOTP_DIGITS and $code =~ m/\A[0-9]+\z/;
    my $current = int($now / $TOTP_STEP);
    for my $step ($current - $TOTP_WINDOW .. $current + $TOTP_WINDOW) {
        next if $step <= ($last // 0);
        return $step if _same(hotp($key, $step, $TOTP_DIGITS), $code);
    }
    return undef;
}

# the second step of a login: the code is right for the account, and this step is now used
sub totp_check {
    my ($user, $code, $now) = @_;
    my $all = load_totp();
    my $e = $all->{$user};
    return 0 unless ref $e eq 'HASH';
    my $key = base32_decode($e->{secret}) // return 0;
    my $step = totp_step_of($key, $code, $now // time(), $e->{last}) // return 0;
    $e->{last} = $step;
    save_totp($all);
    return 1;
}

# a login's two checks: the password (PAM), then the second step when the account has one. A code
# given for an account with no second step is not looked at.
sub login_ok {
    my ($user, $password, $code, $now) = @_;
    return 0 unless pam_ok($user, $password);
    return 1 unless totp_enrolled($user);
    return totp_check($user, $code, $now) ? 1 : 0;
}

sub totp_store {
    my ($user, $secret, $last) = @_;
    my $all = load_totp();
    $all->{$user} = { secret => base32_encode($secret), last => $last };
    save_totp($all);
    return;
}

sub totp_remove {
    my ($user) = @_;
    my $all = load_totp();
    return 0 unless delete $all->{$user};
    save_totp($all);
    return 1;
}

# --- the two-step login set up on the page -----------------------------------------------------------
# A signed-in user whose account has no second step sets one up on the page, with no terminal and no
# e-mail: the page gets a secret (its QR code and the secret to type) and keeps it only when the code the
# app shows is right (totp_confirm). Any sign-in does it (password, Google, GitHub). The set-up needs a
# sign-in of the last AI_AUTH_FRESH seconds, so a stolen session, which is an old sign-in, cannot add the
# second step for a phone of its own.
our $FRESH_LOGIN_DEFAULT = 300;
our $TOTP_SETUP_TTL      = 600;
our %TOTP_PENDING;   # account => { secret (raw), exp }: a set-up under way, kept in memory

sub fresh_login_seconds { return $ENV{AI_AUTH_FRESH} // $FRESH_LOGIN_DEFAULT }

# a session's sign-in is recent enough for a change of the account's second step
sub login_is_fresh {
    my ($c, $now) = @_;
    return ($now - ($c->{ses} // $c->{iat} // 0)) <= fresh_login_seconds() ? 1 : 0;
}

# GET /auth/me: the page's session: its account, whether the account has a second step (the page greys
# out the other-device login without one), and whether the sign-in is recent (a set-up needs it)
sub me_response {
    my ($rsa, $req, $now) = @_;
    my $c = current_claims($rsa, $req, $now) or return _response(401, 'unauthorized');
    return _response(200, '', headers => [['Content-Type', 'application/json']],
        body => $JSON->encode({
            user  => $c->{sub},
            totp  => totp_enrolled($c->{sub}) ? JSON::XS::true() : JSON::XS::false(),
            fresh => login_is_fresh($c, $now) ? JSON::XS::true() : JSON::XS::false(),
        })."\n");
}

# POST /auth/totp/setup: a new secret for the signed-in account, with its QR code; kept only by the confirm
sub totp_setup_response {
    my ($rsa, $req, $now) = @_;
    my $c = current_claims($rsa, $req, $now) or return _response(401, 'unauthorized');
    my $user = $c->{sub};
    return _response(503, "two-step login is not set up on this server (AI_AUTH_TOTP_KEY)\n") unless totp_key_bytes();
    return _response(409, "two-step login is on already for this account\n") if totp_enrolled($user);
    return _response(403, "sign in again first: a two-step login is set up with a sign-in of the last "
        .fresh_login_seconds()." seconds\n") unless login_is_fresh($c, $now);
    my $secret = random_bytes(20);
    my $b32 = base32_encode($secret);
    my $uri = "otpauth://totp/aicli:$user?secret=$b32&issuer=aicli";
    my $svg = qr_svg($uri) or return _response(500, "no QR code here (qrencode)\n");
    $TOTP_PENDING{$user} = { secret => $secret, exp => $now + $TOTP_SETUP_TTL };
    print STDERR "auth: two-step login set-up started for $user\n";
    return _response(200, '', headers => [['Content-Type', 'application/json'], ['Cache-Control', 'no-store']],
        body => $JSON->encode({ secret => $b32, url => $uri, svg => $svg, ttl => $TOTP_SETUP_TTL })."\n");
}

# POST /auth/totp/confirm {"code": "NNNNNN"}: the app's code is right, so the secret is kept for the account
sub totp_confirm_response {
    my ($rsa, $req, $now) = @_;
    my $c = current_claims($rsa, $req, $now) or return _response(401, 'unauthorized');
    my $user = $c->{sub};
    return _response(409, "two-step login is on already for this account\n") if totp_enrolled($user);
    return _response(403, "sign in again first: a two-step login is set up with a sign-in of the last "
        .fresh_login_seconds()." seconds\n") unless login_is_fresh($c, $now);
    return _response(503, "two-step login is not set up on this server (AI_AUTH_TOTP_KEY)\n") unless totp_key_bytes();
    my $p = $TOTP_PENDING{$user};
    delete $TOTP_PENDING{$user} if $p and $p->{exp} <= $now;
    return _response(400, "no set-up is under way: start it again\n") unless $p and $p->{exp} > $now;
    my $d = eval { $JSON->decode($req->{body} // '') };
    my $code = ref $d eq 'HASH' ? $d->{code} : undef;
    my $step = totp_step_of($p->{secret}, (defined $code && !ref $code ? $code : ''), $now, undef)
        or return _response(401, "that is not the code the app shows now: try the next one\n");
    totp_store($user, $p->{secret}, $step);
    delete $TOTP_PENDING{$user};
    print STDERR "auth: two-step login set up for $user (from the page)\n";
    return _response(200, '', headers => [['Content-Type', 'application/json']],
        body => $JSON->encode({ totp => JSON::XS::true() })."\n");
}

# the QR code of a text, for the terminal (qrencode; undef without it)
sub qr_terminal {
    my ($text) = @_;
    open(my $fh, '-|', 'qrencode', '-t', 'ANSIUTF8', $text) or return undef;
    local $/;
    my $out = <$fh>;
    close $fh;
    return ($? == 0 and defined $out and length $out) ? $out : undef;
}

# the secret of a new account's two-step login (a test replaces it, to know the codes)
our $NEW_TOTP_SECRET = sub { return random_bytes(20) };
# the line typed at the terminal (a test replaces it)
our $READ_LINE = sub {
    my ($prompt) = @_;
    print STDERR $prompt;
    my $line = <STDIN>;
    return undef unless defined $line;
    $line =~ s/\s+\z//;
    return $line;
};

# `user totp NAME`: a secret is made and shown (a QR code and the secret, for the app); it is kept
# when the code the app shows now is right, so a secret that was not typed in is never kept.
# Returns the base32 secret.
sub totp_enroll_command {
    my ($name) = @_;
    die "auth: no account ".($name // '')."\n" unless $name and getpwnam($name);
    die "auth: $name has a two-step login already: user totp off $name first\n" if totp_enrolled($name);
    my $secret = $NEW_TOTP_SECRET->();
    my $b32 = base32_encode($secret);
    my $uri = "otpauth://totp/aicli:$name?secret=$b32&issuer=aicli";
    print "two-step login for $name: add this in the authenticator app (scan the code, or type the secret)\n";
    if (defined(my $qr = qr_terminal($uri))) { print $qr }
    print "secret: $b32\n";
    print "link:   $uri\n";
    my $code = $READ_LINE->("the code the app shows now (6 digits): ");
    my $step = totp_step_of($secret, $code // '', time(), undef)
        or die "auth: that is not the app's code: two-step login is not turned on for $name\n";
    totp_store($name, $secret, $step);
    print "auth: two-step login is on for $name\n";
    return $b32;
}

# --- the login from another device (a QR code)---------------------------------------------------
# A logged-in user asks for a ticket: a random 256-bit value, valid for QR_TTL seconds, once, at
# most QR_MAX open per user. It is shown as a QR code of the URL .../login.html#qr=TICKET (the
# fragment is not sent to a server, nor logged). The phone opens the page, which asks the
# service about the ticket (peek: the user, nothing used) and, when the user confirms, redeems it
# (the ticket is used, the phone gets its own session). Only a hash of a ticket is kept, in memory:
# a restart of the service ends the open tickets.
# The second step is needed here as well: a stolen session can make a ticket, not the code of the
# account's app. Only an account with a second step gets a ticket (qr/new), and the redeem asks the
# code (see the route): a stolen session is then not a way to a login on another device.

our $QR_TTL = 120;
our $QR_MAX = 3;
our %QR; # sha256 hex of a ticket => { sub, exp }

sub random_bytes {
    my ($n) = @_;
    open(my $fh, '<:raw', '/dev/urandom') or die "auth: no /dev/urandom: $!\n";
    my $got = read($fh, my $bytes, $n);
    close $fh;
    die "auth: no random bytes\n" unless defined $got and $got == $n;
    return $bytes;
}

sub random_b64 {
    my ($n) = @_;
    return MIME::Base64::encode_base64url(random_bytes($n));
}

sub _ticket_key { return Digest::SHA::sha256_hex($_[0] // '') }

sub qr_issue {
    my ($user, $now) = @_;
    for my $k (keys %QR) { delete $QR{$k} if $QR{$k}{exp} < $now }
    my $open = grep { $QR{$_}{sub} eq $user } keys %QR;
    return undef if $open >= $QR_MAX;
    my $t = random_b64(32);
    $QR{_ticket_key($t)} = { sub => $user, exp => $now + $QR_TTL };
    return $t;
}

# the user of a ticket that is valid now (nothing is used), or undef
sub qr_peek {
    my ($t, $now) = @_;
    my $e = $QR{_ticket_key($t)} or return undef;
    return $e->{exp} >= $now ? $e->{sub} : undef;
}

# the user of a valid ticket, and the ticket is used: it is not valid again
sub qr_redeem {
    my ($t, $now) = @_;
    my $user = qr_peek($t, $now);
    delete $QR{_ticket_key($t)} if defined $t;
    return $user;
}

# the QR code of a text, as SVG (qrencode, a list: no shell)
sub qr_svg {
    my ($text) = @_;
    open(my $fh, '-|', 'qrencode', '-t', 'SVG', '-m', '2', '-o', '-', $text) or return undef;
    local $/;
    my $svg = <$fh>;
    close $fh;
    return ($? == 0 and defined $svg and $svg =~ m/<svg/) ? $svg : undef;
}

# the claims of the request's token when it is a live session (not revoked, not too old), or undef
sub current_claims {
    my ($rsa, $req, $now) = @_;
    my ($c) = jwt_verify($rsa, token_of($req), $now);
    return undef unless $c;
    return undef if defined $c->{aud}; # an API token is not a login: it makes no session or token
    return undef if is_revoked($c, load_revoked());
    return undef if $now - ($c->{ses} // $c->{iat}) > session_max();
    return $c;
}

# the JSON object of a request body with a ticket, or undef
sub _ticket_body {
    my ($req) = @_;
    my $d = eval { $JSON->decode($req->{body} // '') };
    return undef unless ref $d eq 'HASH' and defined $d->{ticket} and !ref $d->{ticket};
    return $d->{ticket};
}

# the ticket and the code of a redeem's JSON body: (ticket, code); the ticket is undef when it is not there
sub _redeem_body {
    my ($req) = @_;
    my $d = eval { $JSON->decode($req->{body} // '') };
    return (undef, undef) unless ref $d eq 'HASH' and defined $d->{ticket} and !ref $d->{ticket};
    my $code = $d->{code};
    return ($d->{ticket}, (defined $code and !ref $code) ? $code : undef);
}

# --- HTTP ---------------------------------------------------------------------------------------

sub url_decode {
    my ($s) = @_;
    $s =~ tr/+/ /;
    $s =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
    return $s;
}

sub parse_form {
    my ($s) = @_;
    my %f;
    for my $pair (split /&/, $s // '') {
        my ($k, $v) = split /=/, $pair, 2;
        next unless defined $k and length $k;
        $f{url_decode($k)} = url_decode($v // '');
    }
    return \%f;
}

# a request out of the bytes read so far: undef while it is not all there
sub parse_request {
    my ($buf) = @_;
    my $end = index($buf, "\r\n\r\n");
    return undef if $end < 0;
    my $head = substr($buf, 0, $end);
    my @lines = split /\r\n/, $head;
    my ($method, $target) = split / /, shift(@lines) // '';
    return undef unless defined $target;
    my %h;
    for my $l (@lines) {
        my ($k, $v) = split /:\s*/, $l, 2;
        $h{lc $k} = $v // '' if defined $k;
    }
    my $len = $h{'content-length'} // 0;
    return undef if length($buf) < $end + 4 + $len;
    my ($path, $query) = split /\?/, $target, 2;
    return {
        method => $method, path => $path, query => parse_form($query), qraw => $query // '',
        headers => \%h, body => substr($buf, $end + 4, $len),
    };
}

sub cookie_of {
    my ($req, $name) = @_;
    for my $c (split /;\s*/, $req->{headers}{cookie} // '') {
        my ($k, $v) = split /=/, $c, 2;
        return $v if defined $k and $k eq $name;
    }
    return undef;
}

sub token_of {
    my ($req) = @_;
    my $auth = $req->{headers}{authorization} // '';
    return $1 if $auth =~ m/\ABearer\s+(\S+)\z/;
    return cookie_of($req, $COOKIE) // cookie_of($req, $OLD_COOKIE);
}

sub _response {
    my ($status, $text, %o) = @_;
    return [$status, [ @{ $o{headers} // [] } ], $o{body} // "$text\n"];
}

sub _cookie {
    my ($value, $max_age, $name) = @_;
    return join('; ', ($name // $COOKIE)."=$value", 'Path=/', 'HttpOnly', 'Secure', 'SameSite=Lax', "Max-Age=$max_age");
}


# --- Sign-in with Google and GitHub -------------------------------------------------------------
# Two more ways in, next to the password: an account has the address it signs in with (`user email
# NAME ADDRESS`), and a login from Google or GitHub is for that account when the address it verified
# is that one (case does not matter). The provider's own two-step verification is the second step of
# that login, so no TOTP code is asked for it; a password login still asks one. Google is OpenID
# Connect: /auth/google/start redirects to Google with a state and a nonce; /auth/google/callback takes
# the code back, exchanges it at Google's token endpoint over https, and checks the ID token: Google's
# signature (its published keys), the issuer, the client ID, the nonce, the expiry and the verified
# address. GitHub is OAuth 2.0 (no ID token): its callback exchanges the code for an access token, and
# the verified addresses of the user come from GitHub's API with that token. The https calls run curl
# as a child; its input (with the client secret and any token) is on its standard input, not on its
# command line.
our $GOOGLE_AUTH      = 'https://accounts.google.com/o/oauth2/v2/auth';
our $GOOGLE_TOKEN     = 'https://oauth2.googleapis.com/token';
our $GOOGLE_KEYS      = 'https://www.googleapis.com/oauth2/v3/certs';
our $GITHUB_AUTH      = 'https://github.com/login/oauth/authorize';
our $GITHUB_TOKEN     = 'https://github.com/login/oauth/access_token';
our $GITHUB_EMAILS    = 'https://api.github.com/user/emails';
our $OAUTH_STATE_TTL  = 600;
our %OAUTH_STATE;    # sha256 hex of a state => { provider, nonce, exp }
our $EMAILS_DEFAULT   = '/var/lib/aicli-auth/emails.json';
our $HTTPS;           # tests: sub ($method, $url, $form, $headers) => ($status, $body); unset, curl runs

sub emails_file      { return $ENV{AI_AUTH_EMAILS} // $EMAILS_DEFAULT }
sub google_client_id { return $ENV{AI_AUTH_GOOGLE_CLIENT_ID} // '' }
sub google_secret    { return $ENV{AI_AUTH_GOOGLE_SECRET} // '' }
sub google_redirect  { return $ENV{AI_AUTH_GOOGLE_REDIRECT} // '' }
sub github_client_id { return $ENV{AI_AUTH_GITHUB_CLIENT_ID} // '' }
sub github_secret    { return $ENV{AI_AUTH_GITHUB_SECRET} // '' }
sub github_redirect  { return $ENV{AI_AUTH_GITHUB_REDIRECT} // '' }
sub github_configured {
    return length(github_client_id()) && length(github_secret()) && length(github_redirect()) ? 1 : 0;
}
sub google_configured {
    return length(google_client_id()) && length(google_secret()) && length(google_redirect()) ? 1 : 0;
}

# the stored addresses: { account => address }. A file that is there and cannot be parsed is an error
# (the sign-in is refused): taking it for empty would link no account to any address.
sub load_emails {
    my $file = emails_file();
    return {} unless -e $file;
    my $data = _slurp($file);
    die "auth: cannot read $file\n" unless defined $data;
    my $r = eval { $JSON->decode($data) };
    die "auth: $file is not the addresses' state\n" unless ref $r eq 'HASH';
    return $r;
}

sub save_emails {
    my ($e) = @_;
    _write_state(emails_file(), $JSON->encode($e));
    return;
}

# an address in lower case, or undef: one @, the local part and the domain plain, a dot and a top
# domain of letters, 254 characters at most
sub email_clean {
    my ($addr) = @_;
    return undef unless defined $addr and !ref $addr;
    my $clean = lc $addr;
    return undef if length($clean) > 254;
    return undef unless $clean =~ m/\A[a-z0-9._%+-]+\@[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,}\z/;
    return $clean;
}

sub email_set {
    my ($name, $addr) = @_;
    die "auth: user email NAME ADDRESS\n" unless valid_user($name) and defined $addr;
    die "auth: no account $name\n" unless getpwnam($name);
    my $clean = email_clean($addr) or die "auth: $addr is not an e-mail address\n";
    my $e = load_emails();
    for my $other (sort keys %$e) {
        die "auth: $clean is the address of $other already\n" if $other ne $name and $e->{$other} eq $clean;
    }
    $e->{$name} = $clean;
    save_emails($e);
    return $clean;
}

sub email_remove {
    my ($name) = @_;
    my $e = load_emails();
    return 0 unless exists $e->{$name};
    delete $e->{$name};
    save_emails($e);
    return 1;
}

# the account whose stored address is the given one, or undef
sub account_of_address {
    my ($addr) = @_;
    my $want = email_clean($addr) // return undef;
    my $e = load_emails();
    for my $name (sort keys %$e) {
        return $name if $e->{$name} eq $want and getpwnam($name);
    }
    return undef;
}

sub uri_escape {
    my ($s) = @_;
    $s =~ s/([^A-Za-z0-9_.~-])/sprintf('%%%02X', ord $1)/ge;
    return $s;
}

# a value of curl's configuration: in double quotes, \ and " escaped, no line break
sub _curl_quote {
    my ($v) = @_;
    die "auth: a line break in a value\n" if $v =~ m/[\r\n]/;
    (my $q = $v) =~ s/(["\\])/\\$1/g;
    return qq{"$q"};
}

# the configuration curl reads from its standard input: the URL, the method, the headers and the form.
# The form holds the client secret and a header a token, so they are not on a command line (where a
# process list shows them).
sub curl_config {
    my ($method, $url, $form, $headers) = @_;
    my @lines = ('url = '._curl_quote($url), 'silent', 'show-error', 'proto = "=https"', 'max-time = 15',
                 'max-filesize = 262144', 'write-out = "%{http_code}"', 'user-agent = "aicli-auth"');
    push @lines, 'request = "POST"' if $method eq 'POST';
    push @lines, 'header = '._curl_quote($_) for @{ $headers // [] };
    for my $k (sort keys %{ $form // {} }) {
        push @lines, 'data-urlencode = '._curl_quote("$k=$form->{$k}");
    }
    return join("\n", @lines)."\n";
}

# one request over https: ($status, $body). $headers is an array ref of "Name: value" lines. Status 0
# when curl did not answer (its message is logged).
sub https_request {
    my ($method, $url, $form, $headers) = @_;
    return $HTTPS->($method, $url, $form, $headers) if $HTTPS;
    require IPC::Open3;
    require Symbol;
    local $SIG{PIPE} = 'IGNORE'; # a curl that ends early must not end the service
    my $err = Symbol::gensym();
    my $pid = IPC::Open3::open3(my $in, my $out, $err, 'curl', '-K', '-');
    print {$in} curl_config($method, $url, $form, $headers);
    close $in;
    my $raw = do { local $/; <$out> };
    my $msg = do { local $/; <$err> };
    waitpid($pid, 0);
    if ($? != 0 or !defined $raw) {
        print STDERR "auth: https $method failed (exit ".($? >> 8).")".(length($msg // '') ? ": $msg" : '')."\n";
        return (0, '');
    }
    my ($code) = $raw =~ m/(\d{3})\z/;
    return (0, '') unless defined $code;
    return ($code + 0, substr($raw, 0, length($raw) - 3));
}

sub _int_from_b64url {
    my ($s) = @_;
    return undef unless defined $s and length $s;
    my $bytes = MIME::Base64::decode_base64url($s);
    return undef unless length $bytes;
    return Crypt::OpenSSL::Bignum->new_from_hex(unpack('H*', $bytes));
}

# the RSA key Google publishes under the token's kid, or undef (the keys are fetched for each sign-in)
sub google_key {
    my ($kid) = @_;
    return undef unless defined $kid and length $kid;
    my ($status, $body) = https_request('GET', $GOOGLE_KEYS, undef);
    return undef unless $status == 200;
    my $jwks = eval { $JSON->decode($body) };
    return undef unless ref $jwks eq 'HASH' and ref $jwks->{keys} eq 'ARRAY';
    for my $k (@{ $jwks->{keys} }) {
        next unless ref $k eq 'HASH' and ($k->{kid} // '') eq $kid and ($k->{kty} // '') eq 'RSA';
        my $n = _int_from_b64url($k->{n}) // next;
        my $e = _int_from_b64url($k->{e}) // next;
        return eval { Crypt::OpenSSL::RSA->new_key_from_parameters($n, $e) };
    }
    return undef;
}

# the claims of a Google ID token that checks out, or undef and the reason
sub google_verify {
    my ($token, $nonce, $now) = @_;
    my ($h, $p, $s, @rest) = split /\./, $token // '', -1;
    return (undef, 'not a compact JWS') if @rest or !defined $s or !length $s;
    my $head = eval { $JSON->decode(MIME::Base64::decode_base64url($h)) };
    return (undef, 'bad header') unless ref $head eq 'HASH';
    return (undef, 'algorithm not RS256') unless ($head->{alg} // '') eq 'RS256';
    my $key = google_key($head->{kid}) or return (undef, 'no key of Google for the token');
    $key->use_sha256_hash();
    $key->use_pkcs1_padding() if $key->can('use_pkcs1_padding');
    my $ok = eval { $key->verify("$h.$p", MIME::Base64::decode_base64url($s)) };
    return (undef, 'bad signature') unless $ok;
    my $c = eval { $JSON->decode(MIME::Base64::decode_base64url($p)) };
    return (undef, 'bad payload') unless ref $c eq 'HASH';
    return (undef, 'wrong issuer') unless grep { ($c->{iss} // '') eq $_ } qw(accounts.google.com https://accounts.google.com);
    return (undef, 'wrong client') unless defined $c->{aud} and !ref $c->{aud} and $c->{aud} eq google_client_id();
    return (undef, 'expired') unless defined $c->{exp} and $c->{exp} > $now;
    return (undef, 'issued in the future') if ($c->{iat} // 0) > $now + 60;
    return (undef, 'wrong nonce') unless defined $c->{nonce} and $c->{nonce} eq $nonce;
    my $ver = $c->{email_verified};
    return (undef, 'address not verified') unless defined $ver and ($ver eq '1' or $ver eq 'true');
    return (undef, 'no address') unless defined $c->{email} and length $c->{email};
    return ($c, undef);
}

# a sign-in's state (and nonce): made for a provider, kept for ten minutes, used once by its callback
sub oauth_state_new {
    my ($provider, $now) = @_;
    for my $k (keys %OAUTH_STATE) {
        delete $OAUTH_STATE{$k} if $OAUTH_STATE{$k}{exp} <= $now;
    }
    my $state = random_b64(24);
    my $nonce = random_b64(24);
    $OAUTH_STATE{_ticket_key($state)} = { provider => $provider, nonce => $nonce, exp => $now + $OAUTH_STATE_TTL };
    return ($state, $nonce);
}

# the entry of a state made for this provider, taken out of the kept ones (undef when it is not one,
# or it has run out). A state of another provider is left where it is.
sub oauth_state_take {
    my ($provider, $state, $now) = @_;
    my $key   = _ticket_key($state);
    my $entry = $OAUTH_STATE{$key};
    return undef unless $entry and $entry->{provider} eq $provider;
    delete $OAUTH_STATE{$key};
    return $entry->{exp} > $now ? $entry : undef;
}

# the cookie and the redirect to the page for an account that a provider signed in
sub oauth_login {
    my ($rsa, $user, $now, $provider) = @_;
    my @roles = roles_of($user);
    eval { ensure_account_id($user); 1 } or print STDERR "auth: no account ID for $user: $@";
    my $token = jwt_create($rsa, $user, \@roles, token_lifetime(), $now, $now, new_sid());
    print STDERR "auth: login $user with $provider, roles @roles\n";
    return _response(302, '', headers => [['Location', '/'], ['Set-Cookie', _cookie($token, session_max())]]);
}

# /auth/google/start: the state and the nonce are kept for ten minutes, the redirect to Google
sub google_start {
    my ($now) = @_;
    return _response(503, "Google sign-in is not set up here") unless google_configured();
    my ($state, $nonce) = oauth_state_new('google', $now);
    my %q = (
        client_id => google_client_id(), redirect_uri => google_redirect(), response_type => 'code',
        scope => 'openid email', state => $state, nonce => $nonce, prompt => 'select_account',
    );
    my $url = $GOOGLE_AUTH.'?'.join('&', map { "$_=".uri_escape($q{$_}) } sort keys %q);
    return _response(302, '', headers => [['Location', $url]]);
}

# /auth/google/callback: the code of Google's answer, exchanged and checked; then the cookie of the
# account, and a redirect to the page
sub google_callback {
    my ($rsa, $req, $now) = @_;
    return _response(503, "Google sign-in is not set up here") unless google_configured();
    my $q = $req->{query} // {};
    return _response(403, "Google did not sign you in") if defined $q->{error};
    my ($code, $state) = ($q->{code}, $q->{state});
    return _response(400, "Google's answer has no code or state")
        unless defined $code and length $code and defined $state and length $state;
    my $entry = oauth_state_take('google', $state, $now);
    return _response(400, "this sign-in has expired or was used already: start again")
        unless $entry;
    my ($status, $body) = https_request('POST', $GOOGLE_TOKEN, {
        code => $code, client_id => google_client_id(), client_secret => google_secret(),
        redirect_uri => google_redirect(), grant_type => 'authorization_code',
    });
    my $answer = $status == 200 ? eval { $JSON->decode($body) } : undef;
    unless (ref $answer eq 'HASH' and defined $answer->{id_token}) {
        print STDERR "auth: Google gave no token (status $status)\n";
        return _response(502, "Google did not answer the sign-in");
    }
    my ($claims, $why) = google_verify($answer->{id_token}, $entry->{nonce}, $now);
    unless ($claims) {
        print STDERR "auth: Google sign-in refused: $why\n";
        return _response(401, 'unauthorized');
    }
    my $user = account_of_address($claims->{email});
    unless (defined $user) {
        print STDERR "auth: Google sign-in refused: no account has the verified address\n";
        return _response(403, "no login is linked to this Google account");
    }
    return oauth_login($rsa, $user, $now, 'Google');
}

# /auth/github/start: the state is kept for ten minutes, the redirect to GitHub. Only the e-mail
# addresses are asked for (user:email); the sign-up on GitHub is not offered from the sign-in.
sub github_start {
    my ($now) = @_;
    return _response(503, "GitHub sign-in is not set up here") unless github_configured();
    my ($state) = oauth_state_new('github', $now);
    my %q = (
        client_id => github_client_id(), redirect_uri => github_redirect(), scope => 'user:email',
        state => $state, allow_signup => 'false',
    );
    my $url = $GITHUB_AUTH.'?'.join('&', map { "$_=".uri_escape($q{$_}) } sort keys %q);
    return _response(302, '', headers => [['Location', $url]]);
}

# /auth/github/callback: the code of GitHub's answer is exchanged for an access token, the verified
# e-mail addresses of the user are read with it, and the first one an account has is that account's
# login. The token is used for that one request and not kept.
sub github_callback {
    my ($rsa, $req, $now) = @_;
    return _response(503, "GitHub sign-in is not set up here") unless github_configured();
    my $q = $req->{query} // {};
    return _response(403, "GitHub did not sign you in") if defined $q->{error};
    my ($code, $state) = ($q->{code}, $q->{state});
    return _response(400, "GitHub's answer has no code or state")
        unless defined $code and length $code and defined $state and length $state;
    my $entry = oauth_state_take('github', $state, $now);
    return _response(400, "this sign-in has expired or was used already: start again")
        unless $entry;
    my ($status, $body) = https_request('POST', $GITHUB_TOKEN, {
        code => $code, client_id => github_client_id(), client_secret => github_secret(),
        redirect_uri => github_redirect(),
    }, ['Accept: application/json']);
    my $answer = $status == 200 ? eval { $JSON->decode($body) } : undef;
    unless (ref $answer eq 'HASH') {
        print STDERR "auth: GitHub gave no answer (status $status)\n";
        return _response(502, "GitHub did not answer the sign-in");
    }
    my $token = $answer->{access_token};
    unless (defined $token and length $token) {
        # GitHub answers a code it does not take (used, or wrong) with 200 and an error: a refusal
        print STDERR "auth: GitHub gave no token (".($answer->{error} // "status $status").")\n";
        return defined $answer->{error}
            ? _response(401, 'unauthorized')
            : _response(502, "GitHub did not answer the sign-in");
    }
    my ($es, $ebody) = https_request('GET', $GITHUB_EMAILS, undef, [
        "Authorization: Bearer $token", 'Accept: application/vnd.github+json', 'X-GitHub-Api-Version: 2022-11-28',
    ]);
    my $list = $es == 200 ? eval { $JSON->decode($ebody) } : undef;
    unless (ref $list eq 'ARRAY') {
        print STDERR "auth: GitHub gave no addresses (status $es)\n";
        return _response(502, "GitHub did not answer the sign-in");
    }
    my $user;
    for my $e (@$list) {
        next unless ref $e eq 'HASH' and $e->{verified} and defined $e->{email} and !ref $e->{email};
        $user = account_of_address($e->{email});
        last if defined $user;
    }
    unless (defined $user) {
        print STDERR "auth: GitHub sign-in refused: no account has a verified address of the GitHub login\n";
        return _response(403, "no login is linked to this GitHub account");
    }
    return oauth_login($rsa, $user, $now, 'GitHub');
}

# the answer to a request: [status, [headers], body]. $rsa is the key of the tokens; $now the time.
sub handle {
    my ($rsa, $req, $now) = @_;
    $now //= time();
    my $path = $req->{path} // '';
    my $m = $req->{method} // '';

    if ($path eq '/auth/login' and $m eq 'POST') {
        my $f = parse_form($req->{body});
        my ($user, $password, $code) = ($f->{user} // '', $f->{password} // '', $f->{code} // '');
        my $key = valid_user($user) ? $user : undef; # the account the throttle counts (a name, never a path)
        my $src = source_of($req);
        my $t = load_throttle();
        if (my $wait = throttle_wait($t, $key, $src, $now)) {
            print STDERR "auth: login refused for ".($key // '(not a user name)')." from $src: too many tries, wait $wait s\n";
            return _response(429, "too many failed logins: wait $wait s\n", headers => [['Retry-After', $wait]]);
        }
        if (defined $key and login_ok($key, $password, $code, $now)) {
            delete $t->{accounts}{$key};
            save_throttle($t, $now);
            my @roles = roles_of($user);
            eval { ensure_account_id($user); 1 } or print STDERR "auth: no account ID for $user: $@";
            my $token = jwt_create($rsa, $user, \@roles, token_lifetime(), $now, $now, new_sid());
            print STDERR "auth: login $user, roles @roles\n";
            return _response(200, '', headers => [
                ['Content-Type', 'application/json'], ['Set-Cookie', _cookie($token, session_max())],
            ], body => $JSON->encode({ user => $user, roles => \@roles })."\n");
        }
        record_failure($t, $key, $src, $now);
        save_throttle($t, $now);
        print STDERR "auth: login refused for ".($key // '(not a user name)')." from $src\n";
        return _response(401, 'unauthorized');
    }
    if ($path eq '/auth/me' and $m eq 'GET') {
        return me_response($rsa, $req, $now);
    }
    if ($path eq '/auth/totp/setup' and $m eq 'POST') {
        return totp_setup_response($rsa, $req, $now);
    }
    if ($path eq '/auth/totp/confirm' and $m eq 'POST') {
        return totp_confirm_response($rsa, $req, $now);
    }
    if ($path eq '/auth/qr/new' and $m eq 'POST') {
        my $c = current_claims($rsa, $req, $now)
            or return _response(401, 'unauthorized');
        # a login from another device needs the second step: without one there is no ticket to make
        return _response(403, "another device needs the two-step login, which is not on for this account\n")
            unless totp_enrolled($c->{sub});
        my $host = $req->{headers}{host} // '';
        return _response(400, 'no host') unless $host =~ m/\A[A-Za-z0-9.:\[\]-]{1,255}\z/;
        my $proto = ($req->{headers}{'x-forwarded-proto'} // '') eq 'http' ? 'http' : 'https';
        my $t = qr_issue($c->{sub}, $now)
            or return _response(429, 'too many open tickets: use one of them, or wait');
        my $url = "$proto://$host/login.html#qr=$t";
        my $svg = qr_svg($url)
            or do { delete $QR{_ticket_key($t)}; return _response(500, 'no QR code (qrencode)') }; # no code: no ticket left open
        print STDERR "auth: qr ticket for $c->{sub} (valid $QR_TTL s)\n";
        return _response(200, '', headers => [['Content-Type', 'application/json']],
            body => $JSON->encode({ svg => $svg, url => $url, ttl => $QR_TTL })."\n");
    }
    if ($path eq '/auth/qr/peek' and $m eq 'POST') {
        my $t = _ticket_body($req) or return _response(400, 'a ticket is wanted');
        my $user = qr_peek($t, $now) or return _response(401, 'unauthorized');
        return _response(200, '', headers => [['Content-Type', 'application/json']],
            body => $JSON->encode({ user => $user })."\n");
    }
    if ($path eq '/auth/qr/redeem' and $m eq 'POST') {
        # a login from another device: the ticket and the code of the account's app. The ticket is used
        # once, and a wrong code uses it up (a new one needs a live session); a wait keeps it. The tries
        # count in the throttle, as a password's do, and a login clears the account's.
        my ($t, $code) = _redeem_body($req);
        return _response(400, 'a ticket is wanted') unless defined $t;
        my $user = qr_peek($t, $now);
        return _response(401, 'unauthorized') unless defined $user and getpwnam($user);
        return _response(403, "another device needs the two-step login, which is not on for this account\n")
            unless totp_enrolled($user);
        my $src = source_of($req);
        my $th = load_throttle();
        if (my $wait = throttle_wait($th, $user, $src, $now)) {
            print STDERR "auth: login of $user from another device, from $src: too many tries, wait $wait s\n";
            return _response(429, "too many failed logins: wait $wait s\n", headers => [['Retry-After', $wait]]);
        }
        qr_redeem($t, $now); # used: not valid again, whatever the code is
        if (!totp_check($user, $code, $now)) {
            record_failure($th, $user, $src, $now);
            save_throttle($th, $now);
            print STDERR "auth: login of $user from another device, from $src refused: the code\n";
            return _response(401, 'unauthorized');
        }
        delete $th->{accounts}{$user};
        save_throttle($th, $now);
        my @roles = roles_of($user);
        eval { ensure_account_id($user); 1 } or print STDERR "auth: no account ID for $user: $@";
        my $token = jwt_create($rsa, $user, \@roles, token_lifetime(), $now, $now, new_sid());
        print STDERR "auth: login of $user from another device, roles @roles\n";
        return _response(200, '', headers => [
            ['Content-Type', 'application/json'], ['Set-Cookie', _cookie($token, session_max())],
        ], body => $JSON->encode({ user => $user, roles => \@roles })."\n");
    }
    if ($path eq '/auth/api/token' and $m eq 'POST') {
        # an API token for a service behind nginx (/api/<service>/): a JWT with the service as its
        # aud, the session's sid and ses, so logging out or a revoked session ends it too
        my $c = current_claims($rsa, $req, $now)
            or return _response(401, 'unauthorized');
        my $aud = $req->{query}{aud} // 'flm';
        return _response(400, 'no such service') unless $API_AUDIENCE{$aud};
        return _response(401, 'unauthorized') unless getpwnam($c->{sub});
        my @roles = roles_of($c->{sub});
        my $token = jwt_create($rsa, $c->{sub}, \@roles, api_lifetime(), $now, $c->{ses} // $c->{iat}, $c->{sid}, $aud);
        print STDERR "auth: api token for $c->{sub}, service $aud, valid ".api_lifetime()." s\n";
        return _response(200, '', headers => [['Content-Type', 'application/json']],
            body => $JSON->encode({ token => $token, aud => $aud, expires_in => api_lifetime() })."\n");
    }
    if ($path eq '/auth/providers' and $m eq 'GET') {
        # the login page's buttons: which sign-ins are set up here (no secret, no address)
        my %set = (google => google_configured(), github => github_configured());
        return _response(200, '', headers => [['Content-Type', 'application/json']],
            body => $JSON->encode({ map { $_ => ($set{$_} ? JSON::XS::true() : JSON::XS::false()) } sort keys %set })."\n");
    }
    if ($path eq '/auth/google/start' and $m eq 'GET') {
        return google_start($now);
    }
    if ($path eq '/auth/google/callback' and $m eq 'GET') {
        return google_callback($rsa, $req, $now);
    }
    if ($path eq '/auth/github/start' and $m eq 'GET') {
        return github_start($now);
    }
    if ($path eq '/auth/github/callback' and $m eq 'GET') {
        return github_callback($rsa, $req, $now);
    }
    if ($path eq '/auth/logout' and $m eq 'POST') {
        my ($claims) = jwt_verify($rsa, token_of($req), $now);
        revoke_session($claims, $now) if $claims;
        return _response(200, 'logged out', headers => [['Set-Cookie', _cookie('', 0)], ['Set-Cookie', _cookie('', 0, $OLD_COOKIE)]]);
    }
    if ($path eq '/auth/verify') { # nginx's subrequest may use any method
        my ($claims, $why) = jwt_verify($rsa, token_of($req), $now);
        if (!$claims) {
            print STDERR "auth: verify refused: $why\n";
            return _response(401, 'unauthorized');
        }
        if (is_revoked($claims, load_revoked())) {
            print STDERR "auth: verify refused: session revoked ($claims->{sub})\n";
            return _response(401, 'unauthorized');
        }
        my $ses = $claims->{ses} // $claims->{iat};
        if ($now - $ses > session_max()) {
            print STDERR "auth: verify refused: session of $claims->{sub} is too old\n";
            return _response(401, 'unauthorized');
        }
        # the aud of the request (nginx's /api/<service>/): only a token made for that service, and
        # no renewal (an API token has no cookie); a login is not one of these
        my $aud = $req->{query}{aud};
        if (defined $aud and length $aud) {
            if (($claims->{aud} // '') ne $aud) {
                print STDERR "auth: verify refused: not a token for $aud\n";
                return _response(401, 'unauthorized');
            }
            if (!getpwnam($claims->{sub})) {
                print STDERR "auth: verify refused: no account $claims->{sub}\n";
                return _response(401, 'unauthorized');
            }
            return _response(200, 'ok', headers => [
                ['X-User', $claims->{sub}], ['X-Roles', join(',', @{ $claims->{roles} // [] })],
                ['X-Account', $claims->{acct} // ''],
            ]);
        }
        if (defined $claims->{aud}) {
            print STDERR "auth: verify refused: a token for $claims->{aud} is not a login\n";
            return _response(401, 'unauthorized');
        }
        # the roles that pass (one of them is enough): a token without one is refused, unless the account was
        # given the role since the login
        my @need = grep { length } split /,/, $req->{query}{role} // '';
        my $may = sub { my %have = map { $_ => 1 } @_; return !@need || grep { $have{$_} } @need };
        my $late = !$may->(@{ $claims->{roles} // [] }) && $may->(roles_of($claims->{sub}));
        # the second half of the token's life, or a role given since: a new token, the roles read again
        # (nginx passes one Set-Cookie on, so there is never more than one here)
        my @set_cookie;
        if ($late or $now - $claims->{iat} >= token_lifetime() / 2) {
            my $name = $claims->{sub};
            if (!getpwnam($name)) {
                print STDERR "auth: verify refused: no account $name\n";
                return _response(401, 'unauthorized');
            }
            my @roles = roles_of($name);
            eval { ensure_account_id($name); 1 };
            my $token = jwt_create($rsa, $name, \@roles, token_lifetime(), $now, $ses, $claims->{sid});
            @set_cookie = (['Set-Cookie', _cookie($token, session_max())]);
            $claims = { sub => $name, roles => \@roles, acct => account_id($name) };
        }
        elsif (!defined cookie_of($req, $COOKIE) and defined(my $old = cookie_of($req, $OLD_COOKIE))) {
            # a login of before the new name: the same token, under that name
            @set_cookie = (['Set-Cookie', _cookie($old, session_max())])
                if ($req->{headers}{authorization} // '') !~ m/\ABearer\s/;
        }
        if (!$may->(@{ $claims->{roles} // [] })) {
            print STDERR "auth: $claims->{sub} has none of the roles ", join(', ', @need), "\n";
            return _response(403, 'forbidden');
        }
        return _response(200, 'ok', headers => [
            ['X-User', $claims->{sub}], ['X-Roles', join(',', @{ $claims->{roles} // [] })],
            ['X-Account', $claims->{acct} // ''], @set_cookie,
        ]);
    }
    return _response(404, 'not found');
}

sub _send {
    my ($fh, $resp, $method) = @_;
    my ($status, $headers, $body) = @$resp;
    my %reason = (200 => 'OK', 302 => 'Found', 400 => 'Bad Request', 401 => 'Unauthorized', 403 => 'Forbidden',
                  404 => 'Not Found', 429 => 'Too Many Requests', 500 => 'Internal Server Error',
                  502 => 'Bad Gateway', 503 => 'Service Unavailable');
    my $out = "HTTP/1.1 $status ".($reason{$status} // 'Status')."\r\n";
    $out .= "$_->[0]: $_->[1]\r\n" for @$headers;
    $out .= "Content-Length: ".length($body)."\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n";
    $out .= $body unless ($method // '') eq 'HEAD';
    syswrite($fh, $out);
    return;
}

# one select() loop: the listener and the connections; a request is answered when it is
# all there, a connection that sends nothing for ten seconds is dropped
sub serve {
    my ($rsa, $listen_addr) = @_;
    my $listen = IO::Socket::IP->new(
        LocalAddr => $listen_addr, Listen => 16, ReuseAddr => 1, Proto => 'tcp',
    ) or die "auth: cannot listen on $listen_addr: $!\n";
    $listen->blocking(0);
    my $sel = IO::Select->new($listen);
    my %conn; # client => { buf, since }
    my $drop = sub {
        my ($fh) = @_;
        $sel->remove($fh);
        delete $conn{$fh};
        close($fh);
    };
    print STDERR "auth: listening on $listen_addr\n";
    while (1) {
        for my $fh ($sel->can_read(0.5)) {
            if ($fh == $listen) {
                my $c = $listen->accept or next;
                $c->blocking(0);
                $sel->add($c);
                $conn{$c} = { buf => '', since => time() };
                next;
            }
            my $st = $conn{$fh} or next;
            my $n = sysread($fh, my $chunk, 4096);
            if (!$n) { $drop->($fh); next; }
            $st->{buf} .= $chunk;
            if (length($st->{buf}) > $MAX_REQUEST) {
                _send($fh, _response(400, 'bad request'));
                $drop->($fh);
                next;
            }
            my $req = parse_request($st->{buf});
            next unless $req; # not all there yet
            my $resp = eval { handle($rsa, $req) } // _response(500, 'error');
            _send($fh, $resp, $req->{method});
            $drop->($fh);
        }
        for my $fh (keys %conn) {
            $drop->($fh) if time() - $conn{$fh}{since} > 10;
        }
    }
}

sub main {
    my ($arg) = @ARGV;
    totp_migrate();
    if (defined $arg and $arg eq 'user') {
        shift @ARGV;
        return user_command(@ARGV);
    }
    my $key_file = $ENV{AI_AUTH_KEY} // '/var/lib/aicli-auth/jwt-rsa.pem';
    my $rsa = load_key($key_file);
    if (defined $arg and $arg eq '--check') {
        my $t = jwt_create($rsa, 'check', [], 60);
        my ($claims) = jwt_verify($rsa, $t);
        die "auth: the key does not round-trip\n" unless $claims;
        print "auth: key ok ($key_file), PAM service ".($ENV{AI_AUTH_PAM_SERVICE} // 'aicli-auth')."\n";
        return 0;
    }
    restore_accounts();
    serve($rsa, $ENV{AI_AUTH_LISTEN} // '0.0.0.0:9000');
    return 0;
}

exit(main()) unless caller;
1;
