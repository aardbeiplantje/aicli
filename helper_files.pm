package helper_files;
# Files between a helper and its chat (PLAN.md, "Plan: helpers", stage 3). The master (helpers.pm) copies one file at a
# time from one worker to another, piece by piece, over the workers' sockets: file_read asks the source for a piece, the
# source answers with a file_data event (base64), file_write gives the piece to the destination, which answers with a
# file_ack (the last one with the path it kept). One piece is in flight at a time. A worker answers only these two requests
# and never starts a transfer; the master drops an event whose xid it did not make for that worker.
# Limits: 256 KB a piece, 64 MB a file, 10 files and 200 MB a task each way, and a transfer with no piece for 60 s ends.
# Sizes are counted from the bytes received, never from what the other side says. A file is read through the handle that
# was opened (its size is checked at each piece); a file is written into the project's uploads/ under a temporary name
# (O_EXCL|O_NOFOLLOW) and kept under the next free name with link(), so an existing file is never overwritten.
use strict; use warnings;
use Digest::SHA ();
use MIME::Base64 ();
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL O_NOFOLLOW);
use utils ();
use Time::HiRes ();

our $PIECE = 256 * 1024;
our $FILE_MAX = 64 * 1024 * 1024;
our $TASK_FILES = 10;
our $TASK_BYTES = 200 * 1024 * 1024;
our $GAP = 60;            # seconds without a piece: the transfer ends (master) or its temporary file goes (worker)
our $PROGRESS_GAP = 2;    # seconds between two progress lines of one copy
our $XID_RX = qr/\A[0-9a-f]{8,64}\z/;

# --- names and paths -----------------------------------------------------------------------------------------------------

# the name of a file as it is kept in uploads/: its last part, with the characters of a normal name (any extension goes);
# undef when nothing is left. This is the rule of /upload too (ui.pm _upload_name calls it).
sub upload_name {
    my ($n) = @_;
    return undef unless defined $n and !ref $n;
    $n =~ s{\A.*[/\\]}{}s;
    $n =~ s/[^A-Za-z0-9._ -]/_/g;
    $n =~ s/\A[. ]+//;
    $n =~ s/\s+\z//;
    $n = substr($n, 0, 200) if length($n) > 200;
    return length($n) ? $n : undef;
}

# the text of an error, for the log and the report: one line, no control characters, 300 characters at most
sub _clean {
    my ($t) = @_;
    $t = '' unless defined $t and !ref $t;
    $t =~ s/[\x00-\x1f\x7f]+/ /g;
    $t =~ s/\s+\z//;
    return length($t) > 300 ? substr($t, 0, 297).'...' : $t;
}

sub _why { my $e = $@ // ''; $e =~ s/\n.*//s; return _clean($e) }

# A path of the project as the master names it: relative, no .., no .git, and where it really leads (links followed, as
# the file tools do) still inside the project. Returns the real path, or dies with the reason.
sub _inside {
    my ($root, $rel) = @_;
    die "this session has no project directory\n" unless defined $root and length $root;
    die "the file name is not text\n" unless defined $rel and !ref $rel;
    (my $p = $rel) =~ s/\A\s+|\s+\z//g;
    die "the path is empty\n" unless length $p;
    die "the path has a control character\n" if $p =~ m/[\x00-\x1f\x7f]/;
    die "an absolute path is not sent: name the file in the project ($p)\n" if $p =~ m{\A/};
    my @parts = split m{/+}, $p;
    die "the path has .. in it: $p\n" if grep {$_ eq '..'} @parts;
    die "git's files are not sent: $p\n" if grep {lc($_) eq '.git'} @parts;
    my $base = tools::_resolve($root);
    my $real = tools::_resolve("$base/$p");
    die "$p is outside of the project\n" unless index($real, "$base/") == 0;
    my $inner = substr($real, length($base) + 1);
    die "git's files are not sent: $p\n" if grep {lc($_) eq '.git'} split m{/}, $inner;
    return $real;
}

# the size of a file of the project for a copy without a transfer (both sides on this server): dies with the reason
sub check_local {
    my ($root, $rel) = @_;
    my $real = _inside($root, $rel);
    die "$rel is not a file of the project\n" unless -f $real;
    my $size = (stat $real)[7];
    die "cannot read the size of $rel: $!\n" unless defined $size;
    return $size;
}

# the files of a helper tool's argument: a comma-separated text or a list; none, "/", "-" and "auto" are empty
sub files_arg {
    my ($v) = @_;
    my @items = ref $v eq 'ARRAY' ? @$v : split /,/, (defined $v && !ref $v ? $v : '');
    my @out;
    for my $i (@items) {
        next if !defined $i or ref $i;
        (my $p = $i) =~ s/\A\s+|\s+\z//g;
        $p =~ s/\A[`"']+|[`"']+\z//g;
        next if $p eq '' or $p =~ m{\A(?:none|/|-|auto)\z}i;
        push @out, $p;
    }
    return @out;
}

# the files a report names: the last line "Files: a, b" (or the "- a" list under a "Files:" line), backticks and quotes
# taken off, each once. A report without the line names none.
sub parse_files {
    my ($text) = @_;
    return () unless defined $text and !ref $text;
    my @lines = split /\n/, $text;
    my $at;
    for my $i (reverse 0 .. $#lines) {
        next unless $lines[$i] =~ m/\A\s*Files\s*:\s*(.*?)\s*\z/i;
        $at = $i;
        last;
    }
    return () unless defined $at;
    my ($inline) = $lines[$at] =~ m/\A\s*Files\s*:\s*(.*?)\s*\z/i;
    my @items;
    if (length $inline) {
        @items = split /,/, $inline;
    } else {
        for my $j ($at + 1 .. $#lines) {
            last unless $lines[$j] =~ m/\A\s*[-*]\s+(.+?)\s*\z/;
            push @items, $1;
        }
    }
    my (%seen, @out);
    for my $i (@items) {
        (my $p = $i) =~ s/\A\s+|\s+\z//g;
        $p =~ s/\A[`"']+|[`"']+\z//g;
        next if $p eq '' or $p =~ m/[\x00-\x1f\x7f]/ or $p =~ m{\A(?:\(?none\)?\.?|n/a|/|-)\z}i;   # ("Files: none")
        next if $seen{$p}++;
        push @out, $p;
    }
    return @out;
}

# --- the master's side: a copy of files from one worker to another ------------------------------------------------------

my %XID;   # xid => the transfer: {xid, src, dst, path, name, job, cb, offset, sent, got, sha, state, last, tick}

sub _send { my ($s, $msg) = @_; return ui::_send_to($s, $msg) ? 1 : 0 }

sub _new_xid {
    while (1) {
        my $x = join '', map {sprintf '%x', int rand 16} 1 .. 16;
        return $x unless $XID{$x};
    }
}

# Copy files from the worker src to the worker dst: {src, dst, paths, verb, progress => sub {line}, done => sub {\@results}}.
# Each result is {path, ok, dst_path, size} or {path, error}. Files go one after another; a failed file does not stop the
# others. Limits: TASK_FILES files, TASK_BYTES bytes. The chat is told each file's progress through progress.
sub copy_files {
    my (%a) = @_;
    my @paths = @{$a{paths} // []};
    my @res;
    my $job = {src => $a{src}, dst => $a{dst}, verb => $a{verb} // 'sending', progress => $a{progress}, bytes => 0,
        noted => 0};
    my $i = 0;
    my $next;
    $next = sub {
        if ($i >= @paths) { return $a{done}->(\@res) }
        my $idx = $i++;
        my $path = $paths[$idx];
        return _record(\@res, $path, {error => "a task takes $TASK_FILES files at most"}, $next) if $idx >= $TASK_FILES;
        return _record(\@res, $path, {error => "the task's $TASK_BYTES bytes are used up"}, $next)
            if $job->{bytes} >= $TASK_BYTES;
        _one($job, $path, sub { _record(\@res, $path, $_[0], $next) });
    };
    $next->();
    return;
}

sub _record {
    my ($res, $path, $r, $next) = @_;
    push @$res, {path => $path, (%$r)};
    $next->();
    return;
}

sub _one {
    my ($job, $path, $cb) = @_;
    my $name = upload_name($path);
    return $cb->({error => 'the file has no name to keep it by'}) unless defined $name;
    my $xid = _new_xid();
    my $x = $XID{$xid} = {xid => $xid, src => $job->{src}, dst => $job->{dst}, path => $path, name => $name, job => $job,
        cb => $cb, offset => 0, sent => -1, got => 0, sha => Digest::SHA->new(256), state => 'read', last => 0, tick => 0};
    _touch($x);
    return _fail($xid, "the source is not connected: the file cannot be read")
        unless _send($job->{src}, {file_read => {xid => $xid, path => $path, offset => 0}});
    return;
}

# the timer of a transfer: each piece renews it; a transfer with no piece for GAP seconds ends
sub _touch {
    my ($x) = @_;
    my $t = ++$x->{tick};
    loop::timer($GAP, sub {
        my $cur = $XID{$x->{xid}};
        return unless $cur and $cur->{tick} == $t;
        _fail($x->{xid}, "no piece for $GAP seconds");
    });
    return;
}

# an event of a worker (ui.pm _worker_event): file_data from the source, file_ack from the destination
sub on_event {
    my ($type, $name, $d) = @_;
    return unless ref $d eq 'HASH' and defined $d->{xid} and !ref $d->{xid};
    my $x = $XID{$d->{xid}};
    if (!$x) {
        log::audit("helper files: a $type with no transfer of its xid from $name is dropped");
        return;
    }
    if ($type eq 'file_data') {
        unless ($name eq $x->{src} and $x->{state} eq 'read') {
            log::audit("helper files: a $type from $name for another transfer is dropped");
            return;
        }
        return _fail($x->{xid}, _clean($d->{error})) if defined $d->{error};
        my $off = $d->{offset};
        return _fail($x->{xid}, 'a piece is out of order') unless defined $off and !ref $off and $off == $x->{offset};
        my $b64 = defined $d->{data} && !ref $d->{data} ? $d->{data} : '';
        my $raw = MIME::Base64::decode_base64($b64);
        my $n = length $raw;
        return _fail($x->{xid}, "a piece is bigger than 256 KB") if $n > $PIECE;
        return _fail($x->{xid}, "the file is larger than 64 MB") if $x->{got} + $n > $FILE_MAX;
        return _fail($x->{xid}, "the task's 200 MB are used up") if $x->{job}{bytes} + $n > $TASK_BYTES;
        $x->{got} += $n;
        $x->{job}{bytes} += $n;
        $x->{offset} += $n;
        $x->{sha}->add($raw);
        my $last = $d->{last} ? 1 : 0;
        my $hex;
        if ($last) {
            $hex = $x->{sha}->hexdigest;
            return _fail($x->{xid}, "the file changed while it was read (its checksum does not match)")
                unless defined $d->{sha256} and !ref $d->{sha256} and $d->{sha256} eq $hex;
        }
        $x->{state} = 'write';
        $x->{sent} = $off;
        $x->{last} = $last;
        _touch($x);
        _progress($x, defined $d->{total} && !ref $d->{total} && $d->{total} =~ m/\A\d+\z/ ? $d->{total} : undef);
        my %w = (xid => $x->{xid}, name => $x->{name}, offset => $off, size => $n, data => $b64, last => $last);
        $w{sha256} = $hex if $last;
        return _fail($x->{xid}, "the destination is not connected: the file cannot be kept")
            unless _send($x->{dst}, {file_write => \%w});
        return;
    }
    if ($type eq 'file_ack') {
        unless ($name eq $x->{dst} and $x->{state} eq 'write') {
            log::audit("helper files: a $type from $name for another transfer is dropped");
            return;
        }
        return _fail($x->{xid}, _clean($d->{error})) if defined $d->{error};
        if (defined $d->{path}) {
            my $p = $d->{path};
            return _fail($x->{xid}, 'the destination kept the file under a name outside uploads/')
                unless !ref $p and $p =~ m{\Auploads/[^/]+\z} and $p !~ m{\.\.};
            delete $XID{$x->{xid}};
            return $x->{cb}->({ok => 1, dst_path => $p, size => $x->{got}});
        }
        return _fail($x->{xid}, 'a piece was not the one sent')
            unless defined $d->{offset} and !ref $d->{offset} and $d->{offset} == $x->{sent};
        $x->{state} = 'read';
        $x->{sent} = -1;
        _touch($x);
        return _fail($x->{xid}, 'the source is not connected: the file cannot be read')
            unless _send($x->{src}, {file_read => {xid => $x->{xid}, path => $x->{path}, offset => $x->{offset}}});
        return;
    }
    return;
}

# a transfer ends with an error: its file is given up, both workers are told to drop their state (a worker with no such
# transfer ignores it), and the file's result is the error
sub _fail {
    my ($xid, $why) = @_;
    my $x = delete $XID{$xid} or return;
    _send($x->{dst}, {file_write => {xid => $xid, abort => 1}});
    _send($x->{src}, {file_read => {xid => $xid, abort => 1}});
    log::audit("helper files: "._clean($x->{path})." from $x->{src} to $x->{dst} failed: "._clean($why));
    return $x->{cb}->({error => _clean($why)});
}

sub _progress {
    my ($x, $total) = @_;
    my $job = $x->{job};
    return unless $job->{progress};
    my $now = Time::HiRes::time();
    return if $now - $job->{noted} < $PROGRESS_GAP;
    $job->{noted} = $now;
    my $mb = $total && $total >= 1024 * 1024;
    my $unit = $mb ? 'MB' : 'KB';
    my $div = $mb ? 1024 * 1024 : 1024;
    my $line = "$job->{verb} ".(_clean($x->{name}))." ".int($x->{got} / $div)." of ".(defined $total ? int($total / $div) : '?')." $unit";
    $job->{progress}->($line);
    return;
}

# --- the worker's side: the file_read and file_write requests, answered in its loop -----------------------------------

my %READ;   # xid => {fh, size, pos, sha, touched, open}
my %WRITE;  # xid => {fh, tmp, dir, name, pos, sha, touched, open}
my $ARMED = 0;

# a request of the master, from the worker's loop: $emit->(event_type, data) sends an event to the master
sub worker_message {
    my ($m, $emit) = @_;
    my $root = $ai::WORKSPACE;
    if (exists $m->{file_read}) {
        worker_read($root, ref $m->{file_read} eq 'HASH' ? $m->{file_read} : {}, $emit);
    } elsif (exists $m->{file_write}) {
        worker_write($root, ref $m->{file_write} eq 'HASH' ? $m->{file_write} : {}, $emit);
    }
    expire(time());
    return;
}

sub _valid_xid { my ($x) = @_; return defined $x && !ref $x && $x =~ $XID_RX }

sub _arm {
    return if $ARMED;
    $ARMED = 1;
    loop::timer($GAP, sub { $ARMED = 0; expire(time()); _arm() if %READ or %WRITE });
    return;
}

# the states nobody renewed in GAP seconds: their files are closed, their temporary files removed
sub expire {
    my ($now) = @_;
    for my $x (sort keys %READ) { _close_read($x) if $now - $READ{$x}{touched} >= $GAP }
    for my $x (sort keys %WRITE) { _drop_write($x) if $now - $WRITE{$x}{touched} >= $GAP }
    return;
}

sub _close_read {
    my ($xid) = @_;
    my $st = delete $READ{$xid} or return;
    if ($st->{open}) {
        close($st->{fh}) or log::info("helper files: cannot close $st->{path}: $!");
        $st->{open} = 0;
    }
    return;
}

sub _drop_write {
    my ($xid) = @_;
    my $st = delete $WRITE{$xid} or return;
    if ($st->{open}) {
        close($st->{fh}) or log::info("helper files: cannot close the temporary file of $st->{name}: $!");
        $st->{open} = 0;
    }
    if (defined $st->{tmp} and -e $st->{tmp}) {
        unlink($st->{tmp}) or log::info("helper files: cannot remove $st->{tmp}: $!");
    }
    return;
}

# file_read: a piece of a file of the project (offset 0 opens it, the next offsets read on through the same handle)
sub worker_read {
    my ($root, $r, $emit) = @_;
    my $xid = $r->{xid};
    if (!_valid_xid($xid)) {
        log::audit("helper files: a read request with a bad xid is dropped");
        return;
    }
    return _close_read($xid) if $r->{abort};
    my $fail = sub {
        my ($why) = @_;
        _close_read($xid);
        $emit->('file_data', {xid => $xid, error => _clean($why)});
        return;
    };
    my $off = $r->{offset};
    return $fail->('the offset is not a whole number') unless defined $off and !ref $off and $off =~ m/\A\d+\z/;
    if ($off == 0) {
        _close_read($xid);
        my $real = eval {_inside($root, $r->{path})};
        return $fail->(_why()) unless defined $real;
        return $fail->("$r->{path} is not a file of the project") unless -f $real;
        sysopen(my $fh, $real, O_RDONLY | O_NOFOLLOW) or return $fail->("cannot read $r->{path}: $!");
        my $size = (stat $fh)[7];
        return $fail->("cannot read the size of $r->{path}") unless defined $size;
        if ($size > $FILE_MAX) { close($fh); return $fail->("$r->{path} is larger than 64 MB") }
        $READ{$xid} = {fh => $fh, size => $size, pos => 0, sha => Digest::SHA->new(256), touched => time, open => 1,
            path => $r->{path}};
        _arm();
    }
    my $st = $READ{$xid} or return $fail->('no transfer of that file is under way');
    return $fail->("the offset $off is not $st->{pos}") unless $off == $st->{pos};
    my $want = $st->{size} - $st->{pos};
    $want = $PIECE if $want > $PIECE;
    my $buf = '';
    while (length($buf) < $want) {
        my $chunk;
        my $got = sysread($st->{fh}, $chunk, $want - length($buf));
        return $fail->("cannot read $st->{path}: $!") unless defined $got;
        last if $got == 0;
        $buf .= $chunk;
    }
    my $now_size = (stat $st->{fh})[7];
    return $fail->("$st->{path} changed while it was sent") unless length($buf) == $want
        and defined $now_size and $now_size == $st->{size};
    $st->{pos} += length $buf;
    $st->{sha}->add($buf);
    $st->{touched} = time;
    my $last = $st->{pos} >= $st->{size} ? 1 : 0;
    my %ev = (xid => $xid, offset => $off, size => length($buf), data => MIME::Base64::encode_base64($buf, ''),
        last => $last, total => $st->{size});
    if ($last) {
        $ev{sha256} = $st->{sha}->hexdigest;
        _close_read($xid);
    }
    $emit->('file_data', \%ev);
    return;
}

# file_write: a piece into a temporary file in uploads/; the last piece checks the checksum and keeps the file under the next
# free name (link, never over an existing file)
sub worker_write {
    my ($root, $w, $emit) = @_;
    my $xid = $w->{xid};
    if (!_valid_xid($xid)) {
        log::audit("helper files: a write request with a bad xid is dropped");
        return;
    }
    return _drop_write($xid) if $w->{abort};
    my $fail = sub {
        my ($why) = @_;
        _drop_write($xid);
        $emit->('file_ack', {xid => $xid, error => _clean($why)});
        return;
    };
    my $off = $w->{offset};
    return $fail->('the offset is not a whole number') unless defined $off and !ref $off and $off =~ m/\A\d+\z/;
    if ($off == 0) {
        _drop_write($xid);
        my $name = upload_name($w->{name});
        return $fail->('a file name is wanted') unless defined $name;
        return $fail->('no project directory') unless defined $root and length $root;
        my $dir = "$root/uploads";
        return $fail->('uploads is a link, not a folder') if -l $dir;
        if (!-d $dir) {
            mkdir($dir, 0755) or return $fail->("cannot make uploads/: $!");
        }
        my $real = eval {tools::_resolve($dir)};
        my $base = eval {tools::_resolve($root)};
        return $fail->('the project has no uploads folder') unless defined $real and defined $base
            and index($real, "$base/") == 0 and -d $real;
        my $tmp = "$dir/.in-$xid.part";
        sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0644)
            or return $fail->("cannot write a temporary file: $!");
        $WRITE{$xid} = {fh => $fh, tmp => $tmp, dir => $dir, name => $name, pos => 0, sha => Digest::SHA->new(256),
            touched => time, open => 1};
        _arm();
    }
    my $st = $WRITE{$xid} or return $fail->('no transfer of that file is under way');
    return $fail->("the offset $off is not $st->{pos}") unless $off == $st->{pos};
    my $raw = MIME::Base64::decode_base64(defined $w->{data} && !ref $w->{data} ? $w->{data} : '');
    my $n = length $raw;
    return $fail->('a piece is bigger than 256 KB') if $n > $PIECE;
    return $fail->('the file is larger than 64 MB') if $st->{pos} + $n > $FILE_MAX;
    my $done = 0;
    while ($done < $n) {
        my $wrote = syswrite($st->{fh}, $raw, $n - $done, $done);
        return $fail->("cannot write $st->{name}: $!") unless defined $wrote and $wrote > 0;
        $done += $wrote;
    }
    $st->{sha}->add($raw);
    $st->{pos} += $n;
    $st->{touched} = time;
    return $emit->('file_ack', {xid => $xid, offset => $off}) unless $w->{last};
    my $hex = $st->{sha}->hexdigest;
    return $fail->('the file does not match its checksum')
        unless defined $w->{sha256} and !ref $w->{sha256} and $w->{sha256} eq $hex;
    close($st->{fh}) or return $fail->("cannot close the temporary file: $!");
    $st->{open} = 0;
    my ($leaf, $why) = _keep($st->{dir}, $st->{name}, $st->{tmp});
    return $fail->($why) unless defined $leaf;
    delete $WRITE{$xid};
    $emit->('file_ack', {xid => $xid, path => "uploads/$leaf"});
    return;
}

# the name a file is kept under: the name, else name-2.ext, name-3.ext ... (link() fails on a name that is taken)
sub _keep {
    my ($dir, $name, $tmp) = @_;
    my ($stem, $ext) = $name =~ m/\A(.+)(\.[^.]+)\z/s ? ($1, $2) : ($name, '');
    for my $n (1 .. 9999) {
        my $leaf = $n == 1 ? $name : "$stem-$n$ext";
        if (link($tmp, "$dir/$leaf")) {
            unlink($tmp) or log::info("helper files: cannot remove $tmp after keeping $leaf: $!");
            return ($leaf);
        }
        next if $!{EEXIST};
        return (undef, "cannot keep $name: $!");
    }
    return (undef, "no free name next to $name");
}

1;
