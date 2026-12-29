#!/usr/bin/perl
# the files between a helper and its chat (helper_files.pm, PLAN.md "Plan: helpers", stage 3): the worker's side (file_read,
# file_write) with the real code on temporary project directories, the master's copy between two workers (queued messages,
# each answered by the real worker code in its own project), and the hostile cases: a wrong xid, a piece too big, a worker
# that never answers, a file that grows meanwhile, a link out of the project, .git, a directory, uploads as a link.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..";
use File::Temp ();
use MIME::Base64 ();
use Digest::SHA ();
use utils ();
use ai ();
use helper_files ();

my $TMP = File::Temp::tempdir(CLEANUP => 1, DIR => ($ENV{TMPDIR} // '/tmp'));
my %ROOT = (chat => "$TMP/chat", helper => "$TMP/helper");
for my $r (values %ROOT) { mkdir($r) or die "cannot make $r: $!\n"; mkdir("$r/docs") or die "cannot make $r/docs: $!\n" }

sub spew { my ($path, $bytes) = @_; open(my $fh, '>', $path) or die "cannot write $path: $!\n"; binmode $fh; print {$fh} $bytes or die "cannot write $path: $!\n"; close($fh) or die "cannot close $path: $!\n"; return }
sub slurp { my ($path) = @_; open(my $fh, '<', $path) or return undef; binmode $fh; local $/; my $t = <$fh>; close($fh); return $t }
sub bytes_of { my ($n, $seed) = @_; return join '', map {chr(($_ * 7 + $seed) % 256)} 0 .. $n - 1 }
sub sha_of { return Digest::SHA::sha256_hex($_[0]) }
sub tmp_files { my ($dir) = @_; opendir(my $dh, $dir) or return (); my @t = grep {/\A\.in-/} readdir($dh); closedir($dh); return @t }

# --- the queue: messages to a worker are answered by the real worker code, in that worker's project ---------------------
our (@TO, @EV);
our %ALIVE = (chat => 1, helper => 1);
our %DROP;          # worker => 1: its messages are not answered (a worker that never answers)
our $MUTATE;        # sub (type, data) -> data: changes an event of a worker before the master sees it
our $HOOK;          # sub: run once, before the first piece asked after offset 0
no warnings 'redefine';
*ui::_send_to = sub { my ($name, $msg) = @_; push @TO, [$name, $msg]; return $ALIVE{$name} ? 1 : 0 };

sub pump {
    my $n = 0;
    while (@TO) {
        die "the queue does not end\n" if ++$n > 100000;
        my ($to, $msg) = @{shift @TO};
        if ($HOOK and exists $msg->{file_read} and ($msg->{file_read}{offset} // 0) > 0) {
            my $h = $HOOK;
            undef $HOOK;
            $h->();
        }
        next if $DROP{$to} or !$ALIVE{$to};
        if (exists $msg->{file_read} or exists $msg->{file_write}) {
            local $ai::WORKSPACE = $ROOT{$to};
            helper_files::worker_message($msg, sub { my ($type, $data) = @_; push @EV, [$to, $type, $data] });
        }
        while (@EV) {
            my ($w, $type, $data) = @{shift @EV};
            $data = $MUTATE->($type, $data) if $MUTATE and ref $data eq 'HASH';
            helper_files::on_event($type, $w, $data);
        }
    }
    return;
}

# a copy of paths from src to dst, run to its end: the result list
sub copy {
    my (%a) = @_;
    my $res;
    helper_files::copy_files(src => $a{src}, dst => $a{dst}, paths => $a{paths}, verb => 'sending',
        progress => $a{progress}, done => sub { $res = shift });
    pump();
    return $res;
}

# --- the worker's side, alone: a read of a file in pieces, the pieces' bytes and checksum -------------------------------
sub read_file {
    my ($root, $path) = @_;
    my ($xid) = map {sprintf '%x', $_} (int(rand(2**40)) + 2**40);
    my (@ev, $off, $bytes, $sha);
    $bytes = '';
    $off = 0;
    for (1 .. 10000) {
        local $ai::WORKSPACE = $root;
        helper_files::worker_message({file_read => {xid => $xid, path => $path, offset => $off}},
            sub { push @ev, [@_] });
        my ($type, $d) = @{pop @ev};
        return ($d) if defined $d->{error};
        $bytes .= MIME::Base64::decode_base64($d->{data});
        $off += $d->{size};
        if ($d->{last}) { $sha = $d->{sha256}; last }
    }
    return ($bytes, $sha);
}

# --- 1. the worker's side: reading -------------------------------------------------------------------------------------
my $data = bytes_of(1000, 3);
spew("$ROOT{chat}/docs/a.bin", $data);
my ($got, $sha) = read_file($ROOT{chat}, 'docs/a.bin');
is($got, $data, 'a read gives the bytes of the file');
is($sha, sha_of($data), 'and the checksum of the whole file on the last piece');

my ($z) = read_file($ROOT{chat}, 'docs/a.bin');
spew("$ROOT{chat}/docs/empty.bin", '');
{
    local $ai::WORKSPACE = $ROOT{chat};
    my @ev;
    helper_files::worker_message({file_read => {xid => 'a1b2c3d4e5f6', path => 'docs/empty.bin', offset => 0}}, sub { push @ev, [@_] });
    is(scalar @ev, 1, 'an empty file is one piece');
    is($ev[0][1]{size}, 0, 'of no bytes');
    ok($ev[0][1]{last}, 'and it is the last');
    is($ev[0][1]{sha256}, sha_of(''), 'with the checksum of nothing');
}

spew("$ROOT{chat}/docs/one.bin", bytes_of(256 * 1024, 5));
{
    my ($b, $s) = read_file($ROOT{chat}, 'docs/one.bin');
    is(length $b, 256 * 1024, 'a file of exactly one piece is read whole');
    is($s, sha_of($b), 'with its checksum');
}
my $big = bytes_of(1024 * 1024 + 1, 9);
spew("$ROOT{chat}/docs/big.bin", $big);
{
    my ($b, $s) = read_file($ROOT{chat}, 'docs/big.bin');
    is($b, $big, '1 MB + 1 byte: read in pieces, the same bytes');
    is($s, sha_of($big), 'and the same checksum');
}

for my $bad ('/etc/hostname', '../x', 'docs/../../x', '.git/config', 'docs', 'docs/missing.bin') {
    local $ai::WORKSPACE = $ROOT{chat};
    my @ev;
    helper_files::worker_message({file_read => {xid => 'bad0000000000001', path => $bad, offset => 0}}, sub { push @ev, [@_] });
    ok(defined $ev[0][1]{error}, "a read of '$bad' is refused: ".($ev[0][1]{error} // ''));
}
symlink("$TMP/outside.txt", "$ROOT{chat}/docs/out.txt") or die "cannot link: $!\n";
spew("$TMP/outside.txt", 'outside');
{
    local $ai::WORKSPACE = $ROOT{chat};
    my @ev;
    helper_files::worker_message({file_read => {xid => 'bad0000000000002', path => 'docs/out.txt', offset => 0}}, sub { push @ev, [@_] });
    like($ev[0][1]{error} // '', qr/outside of the project/, 'a link out of the project is refused');
}
mkdir("$ROOT{chat}/.git") or die "cannot make .git: $!\n";
spew("$ROOT{chat}/.git/config", 'x');
{
    local $ai::WORKSPACE = $ROOT{chat};
    my @ev;
    helper_files::worker_message({file_read => {xid => 'bad0000000000003', path => '.git/config', offset => 0}}, sub { push @ev, [@_] });
    like($ev[0][1]{error} // '', qr/git's files/, 'git files are refused');
}
{
    local $ai::WORKSPACE = undef;
    my @ev;
    helper_files::worker_message({file_read => {xid => 'bad0000000000004', path => 'docs/a.bin', offset => 0}}, sub { push @ev, [@_] });
    like($ev[0][1]{error} // '', qr/no project directory/, 'a session with no project refuses');
}

# a file that grows between two pieces is an error
spew("$ROOT{chat}/docs/grow.bin", bytes_of(300 * 1024, 1));
{
    local $ai::WORKSPACE = $ROOT{chat};
    my @ev;
    my $x = 'c0ffee00c0ffee00';
    helper_files::worker_message({file_read => {xid => $x, path => 'docs/grow.bin', offset => 0}}, sub { push @ev, [@_] });
    spew("$ROOT{chat}/docs/grow.bin", bytes_of(300 * 1024 + 10, 1));
    helper_files::worker_message({file_read => {xid => $x, path => 'docs/grow.bin', offset => 256 * 1024}}, sub { push @ev, [@_] });
    like($ev[1][1]{error} // '', qr/changed while it was sent/, 'a file that grows meanwhile is an error');
}
{
    my @ev;
    local $ai::WORKSPACE = $ROOT{chat};
    helper_files::worker_message({file_read => {xid => 'c0ffee00c0ffee01', path => 'docs/a.bin', offset => 5}}, sub { push @ev, [@_] });
    like($ev[0][1]{error} // '', qr/no transfer/, 'a piece with no transfer under way is refused');
}

# --- 2. the worker's side: writing ------------------------------------------------------------------------------------
sub write_file {
    my ($root, $xid, $name, $bytes, %o) = @_;
    my @ev;
    my $off = 0;
    my @pieces = (length($bytes) ? () : (''));
    for (my $o = 0; $o < length $bytes; $o += 256 * 1024) { push @pieces, substr($bytes, $o, 256 * 1024) }
    my $i = 0;
    for my $p (@pieces) {
        local $ai::WORKSPACE = $root;
        my $last = $i == $#pieces ? 1 : 0;
        my $sha = $o{badsha} ? '0' x 64 : sha_of($bytes);
        helper_files::worker_message({file_write => {xid => $xid, name => $name, offset => $off, size => length $p,
            data => MIME::Base64::encode_base64($p, ''), last => $last, ($last ? (sha256 => $sha) : ())}},
            sub { push @ev, [@_] });
        $off += length $p;
        $i++;
        last if $ev[-1][1]{error} // '';
        last if $ev[-1][0] eq 'file_ack' and defined $ev[-1][1]{path};
    }
    return @ev ? $ev[-1][1] : {};
}

my $r = write_file($ROOT{helper}, 'e0000000000000001', 'a.bin', $data);
is($r->{path}, 'uploads/a.bin', 'a written file is kept in uploads/ under its name');
is(slurp("$ROOT{helper}/uploads/a.bin"), $data, 'with its bytes');
is(scalar(tmp_files("$ROOT{helper}/uploads")), 0, 'and no temporary file is left');

$r = write_file($ROOT{helper}, 'e0000000000000002', 'a.bin', bytes_of(10, 2));
is($r->{path}, 'uploads/a-2.bin', 'the next free name when the name is taken: a-2.bin');
is(slurp("$ROOT{helper}/uploads/a.bin"), $data, 'and the file that was there is not overwritten');

$r = write_file($ROOT{helper}, 'e0000000000000003', '../../evil.txt', 'x');
is($r->{path}, 'uploads/evil.txt', 'a name with directories keeps its last part only');
$r = write_file($ROOT{helper}, 'e0000000000000004', 'my file (1).pdf', 'x');
is($r->{path}, 'uploads/my file _1_.pdf', 'the name is cleaned as the uploads are');
ok(!-e "$ROOT{helper}/../evil.txt", 'and nothing is written outside uploads/');

$r = write_file($ROOT{helper}, 'e0000000000000005', '..', 'x');
ok(defined $r->{error}, 'a name that is only dots is refused: '.($r->{error} // ''));

$r = write_file($ROOT{helper}, 'e0000000000000006', 'empty.bin', '');
is($r->{path}, 'uploads/empty.bin', 'an empty file is kept');
is(-s "$ROOT{helper}/uploads/empty.bin", 0, 'and it is empty');

$r = write_file($ROOT{helper}, 'e0000000000000007', 'bad.bin', bytes_of(300, 4), badsha => 1);
like($r->{error} // '', qr/checksum/, 'a wrong checksum is refused');
ok(!-e "$ROOT{helper}/uploads/bad.bin", 'and the file is not kept');
is(scalar(tmp_files("$ROOT{helper}/uploads")), 0, 'the temporary file of a refused file is removed');

{
    local $ai::WORKSPACE = $ROOT{helper};
    my @ev;
    helper_files::worker_message({file_write => {xid => 'e0000000000000008', name => 'x.bin', offset => 7, size => 1,
        data => MIME::Base64::encode_base64('x', ''), last => 0}}, sub { push @ev, [@_] });
    like($ev[0][1]{error} // '', qr/no transfer/, 'a piece with no transfer under way is refused');

    helper_files::worker_message({file_write => {xid => 'e0000000000000009', name => 'x.bin', offset => 0, size => 1,
        data => MIME::Base64::encode_base64('x', ''), last => 0}}, sub { push @ev, [@_] });
    helper_files::worker_message({file_write => {xid => 'e0000000000000009', name => 'x.bin', offset => 5, size => 1,
        data => MIME::Base64::encode_base64('x', ''), last => 0}}, sub { push @ev, [@_] });
    like($ev[-1][1]{error} // '', qr/the offset 5 is not 1/, 'a wrong offset is refused');
    is(scalar(tmp_files("$ROOT{helper}/uploads")), 0, 'and the temporary file of that transfer is removed');

    my $big_piece = 'y' x (256 * 1024 + 1);
    helper_files::worker_message({file_write => {xid => 'e000000000000000a', name => 'x.bin', offset => 0,
        size => length($big_piece), data => MIME::Base64::encode_base64($big_piece, ''), last => 0}}, sub { push @ev, [@_] });
    like($ev[-1][1]{error} // '', qr/bigger than 256 KB/, 'a piece bigger than 256 KB is refused');
    is(scalar(tmp_files("$ROOT{helper}/uploads")), 0, 'and its temporary file is removed');

    helper_files::worker_message({file_write => {xid => 'e000000000000000b', name => 'x.bin', offset => 0, size => 1,
        data => MIME::Base64::encode_base64('x', ''), last => 0}}, sub { push @ev, [@_] });
    ok(scalar(tmp_files("$ROOT{helper}/uploads")) == 1, 'a transfer under way has its temporary file');
    helper_files::worker_message({file_write => {xid => 'e000000000000000b', abort => 1}}, sub { push @ev, [@_] });
    is(scalar(tmp_files("$ROOT{helper}/uploads")), 0, 'an abort removes it');
}

# a transfer nobody renews is ended by expire(): its temporary file goes
{
    local $ai::WORKSPACE = $ROOT{helper};
    helper_files::worker_message({file_write => {xid => 'e000000000000000c', name => 'y.bin', offset => 0, size => 1,
        data => MIME::Base64::encode_base64('y', ''), last => 0}}, sub {});
    is(scalar(tmp_files("$ROOT{helper}/uploads")), 1, 'an open transfer has its temporary file');
    helper_files::expire(time() + $helper_files::GAP + 1);
    is(scalar(tmp_files("$ROOT{helper}/uploads")), 0, 'an abandoned one is removed after GAP seconds');
}

# uploads/ as a link: refused, nothing written through it
{
    my $real = "$TMP/elsewhere";
    mkdir($real) or die "cannot make $real: $!\n";
    my $root = "$TMP/linked";
    mkdir($root) or die "cannot make $root: $!\n";
    symlink($real, "$root/uploads") or die "cannot link uploads: $!\n";
    my $rr = write_file($root, 'e000000000000000d', 'z.bin', 'z');
    like($rr->{error} // '', qr/uploads is a link/, 'uploads as a link is refused');
    is(scalar(() = glob("$real/*")), 0, 'and nothing is written through it');
}

# --- 3. the master's copy, both ways ----------------------------------------------------------------------------------
my $res = copy(src => 'chat', dst => 'helper', paths => ['docs/big.bin']);
is($res->[0]{dst_path}, 'uploads/big.bin', 'a copy from the chat to the helper: the path in the helper\'s uploads');
is($res->[0]{size}, 1024 * 1024 + 1, 'its size, counted from the bytes received');
is(slurp("$ROOT{helper}/uploads/big.bin"), $big, 'and its bytes are the file\'s');

$res = copy(src => 'helper', dst => 'chat', paths => ['uploads/big.bin']);
is($res->[0]{dst_path}, 'uploads/big.bin', 'a copy back to the chat keeps the name when it is free');
is(slurp("$ROOT{chat}/uploads/big.bin"), $big, 'with the same bytes');

$res = copy(src => 'chat', dst => 'helper', paths => ['docs/empty.bin']);
is($res->[0]{size}, 0, 'a file of 0 bytes is copied');
is(slurp("$ROOT{helper}/uploads/empty.bin") // 'missing', '', 'as an empty file');

$res = copy(src => 'chat', dst => 'helper', paths => ['docs/big.bin', 'docs/none.bin', 'docs/a.bin']);
is(scalar @$res, 3, 'three files, each with its result');
ok(defined $res->[0]{dst_path} && $res->[0]{dst_path} eq 'uploads/big-2.bin', 'the name taken: the next free name');
ok(defined $res->[1]{error}, 'a file that is not there: its reason');
ok(defined $res->[2]{dst_path}, 'and the next file goes on');

{
    local $helper_files::TASK_FILES = 2;
    $res = copy(src => 'chat', dst => 'helper', paths => ['docs/a.bin', 'docs/empty.bin', 'docs/one.bin']);
    ok(defined $res->[2]{error} && $res->[2]{error} =~ m/2 files at most/, 'a third file of a task of two is refused');
}
{
    local $helper_files::TASK_BYTES = 1000;
    $res = copy(src => 'chat', dst => 'helper', paths => ['docs/a.bin', 'docs/one.bin']);
    ok(defined $res->[0]{dst_path}, 'the first file of the bytes budget goes');
    ok(defined $res->[1]{error}, 'a file past the 200 MB budget (here 1000 bytes) is refused');
}
{
    local $helper_files::FILE_MAX = 1000;
    $res = copy(src => 'chat', dst => 'helper', paths => ['docs/big.bin']);
    like($res->[0]{error} // '', qr/larger than 64 MB/, 'a file over the limit is refused by the reader');
}

# the pieces as the master sees them: a worker that sends more bytes than a piece may hold
{
    local $MUTATE = sub {
        my ($type, $d) = @_;
        return $d unless $type eq 'file_data' and defined $d->{data};
        return {%$d, data => MIME::Base64::encode_base64('q' x (256 * 1024 + 1), '')};
    };
    $res = copy(src => 'chat', dst => 'helper', paths => ['docs/a.bin']);
    like($res->[0]{error} // '', qr/bigger than 256 KB/, 'a hostile worker: a piece bigger than 256 KB ends the file');
    is(scalar(tmp_files("$ROOT{helper}/uploads")), 0, 'and the destination removes its temporary file');
}

# an event for another worker or an unknown xid is dropped
{
    my $seen = 0;
    local $MUTATE = sub {
        my ($type, $d) = @_;
        if ($type eq 'file_data') {
            helper_files::on_event('file_data', 'helper', {%$d});            # not the source
            helper_files::on_event('file_data', 'chat', {%$d, xid => 'ffffffffffffffff'});  # no such transfer
            $seen++;
        }
        return $d;
    };
    $res = copy(src => 'chat', dst => 'helper', paths => ['docs/a.bin']);
    like($res->[0]{dst_path} // '', qr{\Auploads/a-\d+\.bin\z}, 'the copy goes on with the events of the other workers dropped');
    ok($seen > 0, 'and the dropped events came');
}

# a file that changes size during the copy: an error, and the destination keeps nothing
{
    spew("$ROOT{chat}/docs/moving.bin", bytes_of(300 * 1024, 7));
    local $HOOK = sub { spew("$ROOT{chat}/docs/moving.bin", bytes_of(300 * 1024 + 5, 7)) };
    $res = copy(src => 'chat', dst => 'helper', paths => ['docs/moving.bin']);
    like($res->[0]{error} // '', qr/changed while it was sent/, 'a file that grows during the copy ends it');
    ok(!-e "$ROOT{helper}/uploads/moving.bin", 'the destination keeps no file of it');
    is(scalar(tmp_files("$ROOT{helper}/uploads")), 0, 'and no temporary file is left');
}

# a source that is not connected: the file fails with its reason
{
    local $ALIVE{chat} = 0;
    $res = copy(src => 'chat', dst => 'helper', paths => ['docs/a.bin']);
    like($res->[0]{error} // '', qr/not connected/, 'a source that is not connected: the file fails with the reason');
}

# a worker that never answers: the transfer ends after GAP seconds (the timer, not the pump)
{
    local $helper_files::GAP = 0.3;
    local $DROP{chat} = 1;
    my $done;
    helper_files::copy_files(src => 'chat', dst => 'helper', paths => ['docs/a.bin'], verb => 'sending',
        done => sub { $done = shift });
    pump();
    my $t0 = time;
    loop::run(sub { defined $done or time - $t0 > 10 });
    like($done->[0]{error} // '', qr/no piece for 0\.3 seconds/, 'a worker that never answers ends the file after the limit');
    $DROP{chat} = 0;
}

# --- 4. the names and the Files line -------------------------------------------------------------------------------
is(helper_files::upload_name('../../etc/passwd'), 'passwd', 'upload_name: the last part');
is(helper_files::upload_name('my file (1).pdf'), 'my file _1_.pdf', 'upload_name: characters outside the normal set');
is(helper_files::upload_name('..'), undef, 'upload_name: dots only is nothing');
is(helper_files::upload_name('.hidden'), 'hidden', 'upload_name: no leading dot');
is(helper_files::upload_name(undef), undef, 'upload_name: undef is nothing');

is_deeply([helper_files::files_arg('a.txt, b.csv')], ['a.txt', 'b.csv'], 'files: comma separated');
is_deeply([helper_files::files_arg(['x.bin', 'none'])], ['x.bin'], 'files: a list, none taken out');
is_deeply([helper_files::files_arg('')], [], 'files: empty');
is_deeply([helper_files::files_arg('none')], [], 'files: none');
is_deeply([helper_files::files_arg('/')], [], 'files: a slash is empty');
is_deeply([helper_files::files_arg('-')], [], 'files: a dash is empty');
is_deeply([helper_files::files_arg(undef)], [], 'files: undef is empty');
is_deeply([helper_files::files_arg('`docs/a.bin`, "b c.pdf"')], ['docs/a.bin', 'b c.pdf'], 'files: backticks and quotes taken off');

is_deeply([helper_files::parse_files("done\nFiles: a.png, `b c.pdf`\n")], ['a.png', 'b c.pdf'], 'a Files line: its paths');
is_deeply([helper_files::parse_files("Files: old.txt\nmore\nFiles: new.txt, new.txt\n")], ['new.txt'], 'the last Files line, each once');
is_deeply([helper_files::parse_files("Files:\n- `x.txt`\n- \"y z.csv\"\n\nafter\n")], ['x.txt', 'y z.csv'], 'a list under Files:');
is_deeply([helper_files::parse_files("no files here\n")], [], 'a report with no Files line names none');
is_deeply([helper_files::parse_files(undef)], [], 'no report: none');
is_deeply([helper_files::parse_files("done\nFiles: $_\n")], [], "Files: $_ names none") for 'none', 'None.', '(none)', 'n/a', '-';

# a check of a path of the project: the size, or the reason
is(helper_files::check_local($ROOT{chat}, 'docs/a.bin'), 1000, 'check_local: the size of a file of the project');
ok(!eval {helper_files::check_local($ROOT{chat}, 'docs/none.bin'); 1}, 'check_local: a missing file is refused');
ok(!eval {helper_files::check_local($ROOT{chat}, '.git/config'); 1}, 'check_local: git files are refused');
ok(!eval {helper_files::check_local($ROOT{chat}, 'docs/out.txt'); 1}, 'check_local: a link out of the project is refused');

done_testing();
