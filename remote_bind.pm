package remote_bind;
# The web master's side of the remote projects (see remote_chat.pm; README.md "Remote agents"):
#   - which agent runs a project: the bindings, one JSON file in the master's state directory
#     ($BASE_DIR/remote_projects.json, {"account/project": "agent"}). A project with no entry runs on this
#     server. It is never kept in the project itself: the model can write there.
#   - the mirror of a session's files: a chat runs on a device, but the conversation the page shows is read
#     from the master's session directory. The device sends copies of the session's "chat" and "meta" files
#     (the event "mirror"), the master writes them there; a device that opens a session without them gets the
#     master's copy first (the open's first message, "mirror_in"), and keeps its own when it has one.
# Only these fixed file names are ever written, atomically (a temporary file, then rename).
use strict; use warnings;
use JSON::XS ();
use MIME::Base64 ();

my $JSON = JSON::XS->new->canonical(1)->utf8;

our $MIRROR_MAX = 6 * 1024 * 1024;   # bytes of one file of a session's mirror
our @MIRROR_FILES = qw(chat meta);   # the only file names a mirror has

# the bindings file of a master's state directory
sub bindings_file { my ($base) = @_; return "$base/remote_projects.json" }

sub _read_bindings {
    my ($file) = @_;
    return {} unless -f $file;
    open(my $fh, '<', $file) or die "remote projects: cannot read $file: $!\n";
    my $text = do { local $/; <$fh> };
    close($fh) or die "remote projects: cannot close $file: $!\n";
    my $h = eval {$JSON->decode($text)};
    return ref($h) eq 'HASH' ? $h : {};
}

# the agent a project runs on, or undef: this server
sub agent_of {
    my ($base, $rel) = @_;
    return undef unless defined $base and defined $rel;
    my $h = _read_bindings(bindings_file($base));
    return $h->{$rel};
}

# bind a project to an agent (the name), or to this server (an empty name). Atomic, with the errors returned.
sub set_agent {
    my ($base, $rel, $agent) = @_;
    my $file = bindings_file($base);
    my $h = eval {_read_bindings($file)};
    return "the bindings cannot be read: ".($@ =~ s/\s+\z//r) unless ref $h eq 'HASH';
    if (length($agent // '')) { $h->{$rel} = $agent } else { delete $h->{$rel} }
    return "the bindings cannot be written" unless eval {write_atomic($file, $JSON->encode($h)); 1};
    return undef;
}

# the rename or the delete of a project: its binding follows it (or goes). Errors are returned.
sub move_project {
    my ($base, $from, $to) = @_;
    my $file = bindings_file($base);
    my $h = _read_bindings($file);
    return undef unless exists $h->{$from};
    my $agent = delete $h->{$from};
    $h->{$to} = $agent if defined $to;
    return eval {write_atomic($file, $JSON->encode($h)); 1} ? undef : "the bindings cannot be written";
}

# a file made whole: a temporary file next to it, then rename. Dies with the reason (the callers check it).
sub write_atomic {
    my ($path, $bytes) = @_;
    my $tmp = "$path.tmp$$";
    open(my $fh, '>:raw', $tmp) or die "cannot write $tmp: $!\n";
    my $ok = print {$fh} $bytes;
    $ok = close($fh) && $ok;
    if (!$ok) {
        my $why = $!;
        unlink($tmp);
        die "cannot write $tmp: $why\n";
    }
    if (!rename($tmp, $path)) {
        my $why = $!;
        unlink($tmp);
        die "cannot rename $tmp to $path: $why\n";
    }
    return;
}

# the accounts with a project on an agent (the account of each binding), as a hash of them
sub accounts_bound {
    my ($base) = @_;
    my $h = _read_bindings(bindings_file($base));
    my %accounts;
    for my $rel (grep {defined $h->{$_} and length $h->{$_}} keys %$h) {
        my ($account) = $rel =~ m{\A([^/]+)/} or next;
        $accounts{$account} = 1;
    }
    return \%accounts;
}

# the mirror of a session directory: {chat => base64, meta => base64} for the files it has, and no more than
# $MIRROR_MAX bytes of each (a bigger one is left out; the caller logs it)
sub files_of {
    my ($dir) = @_;
    my %out;
    for my $name (@MIRROR_FILES) {
        my $path = "$dir/$name";
        next unless -f $path;
        my $size = -s $path;
        if (!defined $size or $size > $MIRROR_MAX) {
            log::audit("remote session mirror: $name of ".(split m{/}, $dir)[-1]." is left out (".($size // 0)." bytes, the limit is $MIRROR_MAX)");
            next;
        }
        open(my $fh, '<:raw', $path) or die "cannot read $path: $!\n";
        my $raw = do { local $/; <$fh> };
        close($fh) or die "cannot close $path: $!\n";
        $out{$name} = MIME::Base64::encode_base64($raw // '', '');
    }
    return \%out;
}

# the mirror's files into a session directory: each one that is given is written. $only_missing: a file the
# directory already has, and that is not empty, is kept (the device's copy wins). Returns the names written.
# A file that is too big, or that is not base64, is refused: the reason is returned as an error.
sub store_files {
    my ($dir, $data, %o) = @_;
    return (undef, 'the mirror is an object') unless ref $data eq 'HASH';
    my @written;
    for my $name (@MIRROR_FILES) {
        next unless defined $data->{$name};
        return (undef, "the mirror's $name is not text") if ref $data->{$name};
        my $b64 = $data->{$name};
        return (undef, "the mirror's $name is too big")
            if length($b64) > int($MIRROR_MAX * 4 / 3) + 8;
        return (undef, "the mirror's $name is not base64") unless $b64 =~ m{\A[A-Za-z0-9+/]*=*\z};
        my $raw = MIME::Base64::decode_base64($b64);
        return (undef, "the mirror's $name is too big") if length($raw) > $MIRROR_MAX;
        my $path = "$dir/$name";
        if ($o{only_missing} and -s $path) { next }
        return (undef, "no session directory") unless -d $dir;
        eval {write_atomic($path, $raw); 1} or return (undef, ($@ // 'write failed') =~ s/\s+\z//r);
        push @written, $name;
    }
    return (\@written, undef);
}

1;
