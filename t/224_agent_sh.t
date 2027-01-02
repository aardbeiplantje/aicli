#!/usr/bin/perl
# agent.sh, pods/run.sh and pods/entrypoint.sh: no docker here, so a stand-in `docker` on PATH
# records its arguments (one line per call) and answers the inspect calls from files: a volume
# exists when $STUB/volumes/NAME is there, a container when $STUB/containers/NAME holds "true"
# (running) or "false" (stopped). The entrypoint's sudo and mountpoint are stand-ins too.
# The root checks of agent.sh and the chown by root cannot be tested without root: skipped.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..";
use File::Temp ();
use File::Path ();
use Cwd ();
use POSIX ();
use Digest::SHA ();

my $root_dir = Cwd::abs_path("$FindBin::Bin/..");
my $agent_sh = "$root_dir/agent.sh";
my $run_sh   = "$root_dir/pods/run.sh";
my $entry_sh = "$root_dir/pods/entrypoint.sh";

my $tmp  = Cwd::abs_path(File::Temp::tempdir(CLEANUP => 1));
my $bin  = "$tmp/bin";
my $stub = "$tmp/stub";
my $home = "$tmp/home";
File::Path::make_path("$bin", "$stub/volumes", "$stub/containers", "$home") or die "make_path: $!";
my $home_real = Cwd::abs_path($home);
my $cfg = "$tmp/cfg";   # the host's config of agent.sh (machine.json, per-directory files)

sub write_file {
    my ($file, $text, $mode) = @_;
    open(my $fh, '>', $file) or die "cannot write $file: $!";
    print {$fh} $text or die "cannot write $file: $!";
    close($fh) or die "cannot close $file: $!";
    chmod($mode // 0644, $file) or die "chmod $file: $!";
    return;
}

# the stand-in docker: records the call, answers volume/container/image/info
write_file("$bin/docker", <<'SH', 0755);
#!/bin/bash
S="$AICLI_STUB"
{ for a in "$@"; do printf '%s\001' "$a"; done; printf '\n'; } >> "$S/calls" || exit 1
case "$1" in
    info) exit 0 ;;
    image)
        # the image ids: stub/image_id is the tag's image, stub/tags_ID the number of tags of an image
        if [ "$2" = rm ]; then [ -e "$S/rm_fail" ] && exit 1; exit 0; fi
        if [ "$2" = inspect ] && [ "$3" = -f ]; then
            case "$4" in
                '{{.Architecture}}') echo amd64; exit 0 ;;
                '{{.Id}}') [ -e "$S/image_id" ] || exit 1; cat "$S/image_id"; exit 0 ;;
                '{{len .RepoTags}}') if [ -e "$S/tags_$5" ]; then cat "$S/tags_$5"; else echo 0; fi; exit 0 ;;
            esac
        fi
        exit 0 ;;
    buildx)
        echo "$AICLI_REF" > "$S/build_ref"
        [ -e "$S/build_fail" ] && exit 1
        [ -e "$S/build_id" ] && cp "$S/build_id" "$S/image_id"
        exit 0 ;;
    volume)
        [ "$2" = inspect ] && [ -e "$S/volumes/$3" ] && exit 0
        exit 1 ;;
    container)
        if [ "$2" = inspect ] && [ -e "$S/containers/${*: -1}" ]; then cat "$S/containers/${*: -1}"; exit 0; fi
        exit 1 ;;
    stop)
        [ -e "$S/containers/$2" ] || exit 1
        echo false > "$S/containers/$2"; exit 0 ;;
    rm)
        rm -f "$S/containers/$2" || exit 1; exit 0 ;;
    run)
        # the move of an older machine file into the volume: its standard input is kept
        case "$*" in *"/machine/machine.json; cat >"*) [ -e "$S/move_fail" ] && exit 1; cat > "$S/moved"; exit 0 ;; esac
        # the enrollment step (--machine-file) fails when stub/enroll_fail is there
        case " $* " in *" --machine-file "*) [ -e "$S/enroll_fail" ] && exit 1 ;; esac
        # an agent's start (--agent) exits with the next code of stub/run_codes (0 when there is none)
        case " $* " in
            *" --agent "*)
                if [ -s "$S/run_codes" ]; then
                    code=$(head -n 1 "$S/run_codes"); tail -n +2 "$S/run_codes" > "$S/run_codes.new"; mv "$S/run_codes.new" "$S/run_codes"
                    exit "$code"
                fi ;;
        esac
        exit 0 ;;
esac
exit 0
SH
# the stand-in git: clone and fetch from stub/remote (an agent.sh and pods/ fixture), the commit is stub/commit;
# stub/clone_fail and stub/fetch_fail make them fail. The options -C DIR and -c KEY=VALUE are taken off first.
write_file("$bin/git", <<'SH', 0755);
#!/bin/bash
S="$AICLI_STUB"
# git -C DIR config user.name: from stub/user.name (not recorded)
if [ "$3" = config ]; then cat "$S/$4" 2>/dev/null; exit; fi
{ printf 'git\001'; for a in "$@"; do printf '%s\001' "$a"; done; printf '\n'; } >> "$S/calls" || exit 1
dir=""
while [ $# -gt 0 ]; do case "$1" in -C) dir=$2; shift 2 ;; -c) shift 2 ;; *) break ;; esac; done
cmd=$1; shift
args=(); for a in "$@"; do case "$a" in --quiet|--) ;; *) args+=("$a") ;; esac; done
case "$cmd" in
    clone)
        [ -e "$S/clone_fail" ] && exit 1
        target=${args[-1]}
        mkdir -p "$target/.git" && cp -a "$S/remote/." "$target/" || exit 1 ;;
    fetch)
        [ -e "$S/fetch_fail" ] && exit 1
        exit 0 ;;
    rev-parse)
        [ -e "$S/commit" ] || exit 1
        cat "$S/commit" ;;
    checkout) exit 0 ;;
esac
exit 0
SH
# the entrypoint's helpers: mountpoint answers for /work when STUB_MOUNT_WORK is set; sudo records
write_file("$bin/mountpoint", <<'SH', 0755);
#!/bin/bash
{ printf 'mountpoint\001'; for a in "$@"; do printf '%s\001' "$a"; done; printf '\n'; } >> "$AICLI_STUB/calls" || exit 1
[ "$2" = "${STUB_MOUNT:-}" ] || { [ "$2" = /work ] && [ -n "${STUB_MOUNT_WORK:-}" ]; }
SH
write_file("$bin/sudo", <<'SH', 0755);
#!/bin/bash
{ printf 'sudo\001'; for a in "$@"; do printf '%s\001' "$a"; done; printf '\n'; } >> "$AICLI_STUB/calls" || exit 1
exit "${STUB_SUDO_RC:-0}"
SH

sub calls {
    open(my $fh, '<', "$stub/calls") or return ();
    my @c;
    while (my $line = <$fh>) {
        chomp $line;
        push @c, [split /\001/, $line];
    }
    close($fh);
    return @c;
}
sub reset_calls { unlink "$stub/calls"; return }
sub last_run {
    my @run = grep { $_->[0] eq 'run' } calls();
    return @run ? [@{$run[-1]}[1 .. $#{$run[-1]}]] : undef;
}
sub has_pair {
    my ($args, $flag, $value) = @_;
    for my $i (0 .. $#$args - 1) { return 1 if $args->[$i] eq $flag and $args->[$i + 1] eq $value }
    return 0;
}
sub index_of { my ($args, $v) = @_; for my $i (0 .. $#$args) { return $i if $args->[$i] eq $v } return -1 }

# a script run in a child: its arguments, its directory, its environment; its output and status
my $count = 0;
sub run_script {
    my (%o) = @_;
    my $out = "$tmp/out." . ++$count;
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if (!$pid) {
        %ENV = %{$o{env} // {}};
        if (defined $o{cwd}) { chdir($o{cwd}) or POSIX::_exit(126) }
        open(STDOUT, '>', $out) or POSIX::_exit(125);
        open(STDERR, '>&', \*STDOUT) or POSIX::_exit(125);
        exec('/bin/bash', $o{script}, @{$o{args} // []}) or POSIX::_exit(127);
    }
    waitpid($pid, 0);
    open(my $fh, '<', $out) or die "cannot read $out: $!";
    my $text = do { local $/; <$fh> } // '';
    close($fh);
    return ($? >> 8, $text);
}

sub base_env {
    my %e = (PATH => "$bin:/usr/bin:/bin", HOME => $home_real, AICLI_STUB => $stub, TERM => 'dumb');
    return \%e;
}
sub agent {
    my ($dir, $args, %extra) = @_;
    my $env = base_env();
    $env->{AICLI_CONFIG} = $cfg;
    %$env = (%$env, %{$extra{env} // {}});
    delete $env->{$_} for @{$extra{unset} // []};
    return run_script(script => $agent_sh, args => $args, cwd => $dir, env => $env);
}
sub short_host { my $h = `hostname`; chomp $h; $h =~ s/\..*//s; return $h }
sub id_of {
    my ($dir) = @_;
    my $base = (split m{/}, $dir)[-1];
    $base =~ s/\.git\z//;
    (my $safe = $base) =~ s/[^a-zA-Z0-9_.-]/-/g;
    return $safe.'-'.substr(Digest::SHA::sha256_hex($dir), 0, 6);
}

my $BROKER = 'https://PUBLIC_DOMAIN/';
my $TOKEN  = 'enroll-token-0123456789abcdefghijk';

# the directories the agent works in: one of them is named like a git clone, one has a space
my $proj = "$tmp/work/alpha";
File::Path::make_path($proj) or die "make_path $proj: $!";
$proj = Cwd::abs_path($proj);
my $space = "$tmp/my dir/agent one";
File::Path::make_path($space) or die "make_path $space: $!";
$space = Cwd::abs_path($space);
my $gitdir = "$tmp/work/aicli.git";
File::Path::make_path($gitdir) or die "make_path $gitdir: $!";
$gitdir = Cwd::abs_path($gitdir);
my $proj2 = "$tmp/other/alpha";
File::Path::make_path($proj2) or die "make_path $proj2: $!";
$proj2 = Cwd::abs_path($proj2);

# --- help and the arguments ---
{
    my ($rc, $out) = agent($proj, ['-h']);
    is($rc, 0, "-h exits 0");
    like($out, qr/usage: agent\.sh --enroll TOKEN --broker URL/, "and prints the usage");
    ($rc, $out) = agent($proj, ['--enroll']);
    is($rc, 1, "--enroll without its token: exit 1");
    like($out, qr/--enroll needs the enrollment token/, "and says so");
}

# --- no docker: a clear error (only when there is no docker in /usr/bin) ---
SKIP: {
    skip "docker is installed in /usr/bin here", 2 if -x '/usr/bin/docker';
    my $env = {PATH => "$tmp/nobin:/usr/bin:/bin", HOME => $home_real, AICLI_STUB => $stub};
    File::Path::make_path("$tmp/nobin");
    my ($rc, $out) = run_script(script => $agent_sh, args => [], cwd => $proj, env => $env);
    is($rc, 1, "no docker: exit 1");
    like($out, qr/docker is not installed or not on PATH/, "and says so");
}

# the two steps of the last start: the enrollment step (--machine-file) and the agent (--agent)
sub steps {
    my @run = map {[@{$_}[1 .. $#$_]]} grep {$_->[0] eq 'run'} calls();
    my @s1 = grep {index_of($_, '--machine-file') >= 0} @run;
    my @s2 = grep {index_of($_, '--machine-file') < 0 && index_of($_, '--agent') >= 0} @run;
    return (\@s1, \@s2);
}
sub mode_of { return (stat($_[0]))[2] & 07777 }
sub read_line_of { my ($f) = @_; open(my $fh, '<', $f) or return undef; my $l = <$fh>; close($fh); chomp $l if defined $l; return $l }
my $VOL = 'aicli-agent-bash';

# --- not enrolled yet: refused before anything starts ---
reset_calls();
{
    my ($rc, $out) = agent($proj, []);
    is($rc, 1, "no machine file and no --enroll: exit 1");
    like($out, qr/this machine is not enrolled: agent\.sh --enroll TOKEN --broker URL once/, "and says what to do");
    ok(!scalar(grep { $_->[0] eq 'run' } calls()), "no container started");
    ($rc, $out) = agent($proj, ['--enroll', $TOKEN]);
    is($rc, 1, "--enroll without a broker (and no machine file): exit 1");
    like($out, qr/--enroll needs --broker URL \(or AICLI_BROKER\)/, "and says so");
}
{
    my ($rc, $out) = agent($home_real, ['--enroll', $TOKEN, '--broker', $BROKER]);
    is($rc, 1, "the home directory is refused");
    like($out, qr/your home .*cd into a directory for the agent/, "and says so");
    ($rc, $out) = agent('/', ['--enroll', $TOKEN, '--broker', $BROKER]);
    is($rc, 1, "/ is refused");
    like($out, qr/the agent's directory is \/: cd into/, "and says so");
    ($rc, $out) = agent($proj, ['--project', 'a/b']);
    is($rc, 1, "a project name with a slash is refused");
}

# --- the first start: the machine is enrolled, the directory's agent with it, in two steps ---
reset_calls();
my $id = id_of($proj);
my $agent_dir = "/home/agent/.aicli/agents/$id";
{
    my ($rc, $out) = agent($proj, ['--enroll', $TOKEN, '--broker', $BROKER, '--tags', 'arduino,gfx1151', '--name', 'strix']);
    is($rc, 0, "the first start with --enroll: exit 0");
    like($out, qr/^agent directory \Q$proj\E, volume $VOL, container aicli-agent-\Q$id\E, name strix, project alpha$/m,
        "one line: the directory, the volume, the container and the name");
    my ($s1, $s2) = steps();
    is(scalar(@$s1), 1, "step 1: one short container, the enrollment");
    is(scalar(@$s2), 1, "step 2: one container, the agent");
    my $e = $s1->[0];
    ok(has_pair($e, '-v', "aicli-agent-machine:/machine"), "step 1 has the machine's volume at /machine");
    ok(!scalar(grep {$_ eq "$proj:/machine" or m{\A\Q$cfg\E}} @$e), "and nothing of the host's config directory");
    ok(has_pair($e, '-w', '/machine'), "and works there");
    ok(has_pair($e, '-v', "$VOL:/home/agent"), "in the home volume of the image");
    ok(has_pair($e, '-e', "AI_DIR=$agent_dir"), "with the directory's state (AI_DIR)");
    ok(has_pair($e, '--enroll', $TOKEN) && has_pair($e, '--broker', $BROKER), "with the enrollment and the broker (once)");
    ok(has_pair($e, '--machine-file', '/machine/machine.json'), "the machine file of the enrollment");
    (my $hn = `hostname`) =~ s/[.\n].*//s;
    ok(has_pair($e, '--machine', $hn), "the machine is named after the host, not after the container");
    ok(has_pair($e, '--name', 'strix') && has_pair($e, '--tags', 'arduino,gfx1151'), "the agent's name and tags");
    my $a = $s2->[0];
    ok(has_pair($a, '-v', "$proj:/work") && has_pair($a, '-w', '/work'), "step 2 mounts the directory at /work");
    ok(has_pair($a, '-v', "$VOL:/home/agent"), "in the same home volume");
    ok(has_pair($a, '-e', 'AI_AGENT_WORK=/work'), "with AI_AGENT_WORK=/work");
    ok(has_pair($a, '-e', "AI_DIR=$agent_dir"), "and its own AI_DIR");
    ok(!scalar(grep {m{/machine}} @$a), "step 2 has no machine file");
    ok(!scalar(grep {$_ eq $TOKEN} @$a) && index_of($a, '--enroll') < 0, "and no enrollment token");
    is($a->[-1], '--agent', "the command is --agent");
    ok(index_of($a, '--rm') >= 0 && index_of($a, '-d') < 0, "a foreground run: --rm");
    ok(index_of($a, '--network') < 0 && index_of($e, '--network') < 0, "no bluetooth by default, in either step");
    ok(index_of($a, '/run/ssh-agent.sock') < 0, "no ssh-agent by default");
    ok(-d $cfg && mode_of($cfg) == 0700, "the config directory is made 0700");
    is(read_line_of("$cfg/dirs/$id/name"), 'strix', "the directory's agent name is kept");
}

# --- a later start: the machine file of an older version is on the host: it is moved into the volume first ---
write_file("$stub/volumes/aicli-agent-machine", '');
open(my $mfh, '>', "$cfg/machine.json") or die "machine.json: $!";
print {$mfh} '{"url":"https://PUBLIC_DOMAIN/","machine":"box","token":"machine-token-0123456789abcdef"}';
close($mfh);
chmod 0600, "$cfg/machine.json";
write_file("$stub/move_fail", '');
{
    my ($rc, $out) = agent($proj, []);
    is($rc, 1, "the move fails: exit 1");
    like($out, qr/cannot move .*machine\.json into the volume/, "and says so");
    ok(-f "$cfg/machine.json", "the host's file is still there");
}
unlink "$stub/move_fail";
reset_calls();
{
    my ($rc, $out) = agent($proj, []);
    is($rc, 0, "a later start: exit 0");
    like($out, qr/^moved .*machine\.json into the docker volume aicli-agent-machine$/m, "the older machine file is moved");
    like(slurp_file("$stub/moved"), qr/machine-token-0123456789abcdef/, "its text went in over stdin");
    ok(!-e "$cfg/machine.json", "and the host has it no more");
    ok(!scalar(grep {grep {m/machine-token/} @$_} calls()), "it is in no argument");
    my ($mv) = grep {$_->[0] eq 'run'} calls();
    ok(has_pair($mv, '-v', 'aicli-agent-machine:/machine') && index_of($mv, "$proj:/machine") < 0, "the move mounts the volume only");
    my ($s1, $s2) = steps();
    ok(has_pair($s1->[0], '--machine-file', '/machine/machine.json') && index_of($s1->[0], '--enroll') < 0,
        "step 1 reads the machine file, with no enrollment");
    ok(has_pair($s1->[0], '--name', 'strix'), "with the directory's name");
    is($s2->[0][-1], '--agent', "step 2 is the agent alone");
    ok(!scalar(grep {m{/machine}} @{$s2->[0]}), "and has no machine file");
}
reset_calls();
{
    my ($rc) = agent($proj, []);
    is($rc, 0, "the start after that: the volume is there, exit 0");
    is(scalar(grep {$_->[0] eq 'run'} calls()), 2, "in two steps again, nothing to move");
}

# a start whose enrollment step fails: stopped with its exit code, no agent started
open(my $efh, '>', "$stub/enroll_fail") or die "enroll_fail: $!";
close($efh);
reset_calls();
{
    my ($rc, $out) = agent($proj, []);
    is($rc, 1, "a failing enrollment step: agent.sh exits with an error");
    like($out, qr/the enrollment step failed .*the agent did not start/, "and says so");
    my ($s1, $s2) = steps();
    is(scalar(@$s2), 0, "no agent container is started");
}
unlink "$stub/enroll_fail";

# a directory of another path with the same name: the longer name (with the hash of its path)
my $one = "$tmp/one/proj";
my $two = "$tmp/two/proj";
File::Path::make_path($one, $two) or die "make_path: $!";
$one = Cwd::abs_path($one);
$two = Cwd::abs_path($two);
reset_calls();
{
    my ($rc1) = agent($one, []);
    my ($rc2) = agent($two, []);
    is($rc1 + $rc2, 0, "both same-named directories start");
    my $n1 = read_line_of("$cfg/dirs/".id_of($one)."/name");
    my $n2 = read_line_of("$cfg/dirs/".id_of($two)."/name");
    isnt($n1, $n2, "with different agent names");
    like($n2, qr/^\Q$n1\E-[0-9a-f]{6}$/, "the second one has the first one's name and the hash of its path");
    my ($s1, $s2) = steps();
    is(scalar(@$s2), 2, "two agents started");
    isnt(id_of($one), id_of($two), "and two states");
    ok(has_pair($s2->[0], '-e', "AI_DIR=/home/agent/.aicli/agents/".id_of($one)), "each has its own state");
}

# a directory with a space, its name cleaned
reset_calls();
{
    my ($rc, $out) = agent($space, []);
    is($rc, 0, "a directory with a space: exit 0");
    my (undef, $s2) = steps();
    ok(has_pair($s2->[0], '-v', "$space:/work"), "the mount is one argument with the space in it");
    like($out, qr/container aicli-agent-agent-one-[0-9a-f]{6}, name /, "the container's id has the space replaced");
}

# the default name is <host>-<directory without .git>; the tags default to regular (bash) or the image's name
reset_calls();
{
    my ($rc, $out) = agent($gitdir, []);
    is($rc, 0, "a directory named like a clone: exit 0");
    my $name = short_host().'-aicli';
    like($out, qr/name \Q$name\E, project /m, "the name is <host>-<directory without .git>");
    my ($s1) = steps();
    ok(has_pair($s1->[-1], '--tags', 'regular'), "the tags of bash are regular");
    ok(has_pair($s1->[-1], '--name', $name), "and the name goes to the enrollment step");
}
reset_calls();
{
    my $rocket = "$tmp/work/rocketry";
    File::Path::make_path($rocket) or die "make_path $rocket: $!";
    $rocket = Cwd::abs_path($rocket);
    my ($rc) = agent($rocket, ['--rocm']);
    is($rc, 0, "--rocm: exit 0");
    my ($s1, $s2) = steps();
    ok(has_pair($s1->[0], '--tags', 'rocm'), "the tags of a flavor are its name");
    ok(has_pair($s2->[0], '-v', "aicli-agent-rocm:/home/agent"), "the home volume is per image: aicli-agent-rocm");
}

# the project binding: the directory's name, or the one given: kept, passed to the agent, forgotten by --no-project
reset_calls();
{
    my ($rc) = agent($gitdir, []);
    my (undef, $s2) = steps();
    ok(has_pair($s2->[0], '-e', 'AI_AGENT_PROJECT=aicli'), "no --project: the directory's name, without .git");
    my $odd = "$tmp/work/_my dir+x";
    mkdir $odd or die "mkdir $odd: $!";
    reset_calls();
    ($rc) = agent($odd, []);
    (undef, $s2) = steps();
    ok(has_pair($s2->[0], '-e', 'AI_AGENT_PROJECT=my-dir-x'), "a name with other characters: made a project name");
}
reset_calls();
{
    my ($rc, $out) = agent($proj, ['--project', 'gamma']);
    is($rc, 0, "--project gamma: exit 0");
    like($out, qr/project gamma$/m, "the line names the project");
    is(read_line_of("$cfg/dirs/$id/project"), 'gamma', "the binding is kept");
    my (undef, $s2) = steps();
    ok(has_pair($s2->[0], '-e', 'AI_AGENT_PROJECT=gamma'), "the agent gets AI_AGENT_PROJECT");
    reset_calls();
    ($rc) = agent($proj, []);
    (undef, $s2) = steps();
    ok(has_pair($s2->[0], '-e', 'AI_AGENT_PROJECT=gamma'), "a later start keeps the project");
    reset_calls();
    ($rc) = agent($proj, ['--no-project']);
    is($rc, 0, "--no-project: exit 0");
    ok(!-e "$cfg/dirs/$id/project", "the binding is forgotten");
    (undef, $s2) = steps();
    ok(has_pair($s2->[0], '-e', 'AI_AGENT_PROJECT=alpha'), "and the agent has the directory's name again");
}

# AGENT_VOLUME overrides the home volume
reset_calls();
{
    my $vdir = "$tmp/work/vol";
    File::Path::make_path($vdir) or die "make_path: $!";
    $vdir = Cwd::abs_path($vdir);
    my ($rc) = agent($vdir, [], env => {AGENT_VOLUME => 'my-agent-vol'});
    is($rc, 0, "AGENT_VOLUME: exit 0");
    my (undef, $s2) = steps();
    ok(has_pair($s2->[0], '-v', 'my-agent-vol:/home/agent'), "the home volume is that one");
}

# -d: detached in step 2 only (the enrollment is a short container)
reset_calls();
{
    my ($rc) = agent($proj, ['-d']);
    is($rc, 0, "-d: exit 0");
    my ($s1, $s2) = steps();
    ok(index_of($s2->[0], '-d') >= 0 && has_pair($s2->[0], '--restart', 'unless-stopped') && index_of($s2->[0], '--rm') < 0,
        "the agent is detached, restart unless-stopped, no --rm");
    ok(index_of($s1->[0], '-d') < 0, "the enrollment step is not detached");
}

# --bluetooth reaches the agent (step 2) only; the user's flags win over the defaults
reset_calls();
{
    my ($rc) = agent($proj, ['--bluetooth', '--ssh-agent']);
    is($rc, 0, "--bluetooth: exit 0");
    my ($s1, $s2) = steps();
    ok(index_of($s2->[0], '--network') >= 0 && $s2->[0][index_of($s2->[0], '--network') + 1] eq 'host', "the agent has the host network");
    ok(index_of($s1->[0], '--network') < 0, "the enrollment step has no bluetooth");
}

# --stop: stop and remove this directory's container
write_file("$stub/containers/aicli-agent-$id", "true\n");
reset_calls();
{
    my ($rc, $out) = agent($proj, []);
    is($rc, 1, "a running container of the directory: exit 1");
    like($out, qr/runs in container aicli-agent-\S+: agent\.sh --stop stops it/, "and names agent.sh --stop");
    ok(!scalar(grep { $_->[0] eq 'run' } calls()), "no second container");
}
reset_calls();
{
    my ($rc, $out) = agent($proj, ['--stop']);
    is($rc, 0, "--stop: exit 0");
    like($out, qr/stopped and removed aicli-agent-\S+ \(volume \Q$VOL\E kept\)/, "and says so");
    ok(!-e "$stub/containers/aicli-agent-$id", "the container is gone");
}
write_file("$stub/containers/aicli-agent-$id", "false\n");
reset_calls();
{
    my ($rc) = agent($proj, []);
    is($rc, 0, "a stopped container: removed, the run goes on");
    ok(scalar(grep { $_->[0] eq 'rm' } calls()), "rm is called");
}

# an unwritable directory: refused
SKIP: {
    skip "the unwritable directory needs a user who is not root", 1 if $< == 0;
    my $ro = "$tmp/ro-dir";
    File::Path::make_path($ro);
    chmod 0500, $ro or die "chmod $ro: $!";
    my ($rc) = agent($ro, ['--enroll', $TOKEN, '--broker', $BROKER]);
    is($rc, 1, "a directory the user cannot write: refused");
    chmod 0700, $ro or die "chmod $ro: $!";
}

# --- run.sh: its defaults unchanged, and the overrides ---
reset_calls();
{
    my $env = base_env();
    my $name = (split m{/}, $proj)[-1];
    my ($rc) = run_script(script => $run_sh, args => [], cwd => $proj, env => $env);
    is($rc, 0, "run.sh with no arguments: exit 0");
    my $run = last_run();
    ok(index_of($run, '--rm') >= 0, "--rm, as before");
    ok(has_pair($run, '--name', "aicli-pod-bash-$name"), "the default name is unchanged");
    ok(has_pair($run, '-v', "$proj:/work/$name"), "the default mount is /work/<name>");
    ok(has_pair($run, '-w', "/work/$name"), "and the working directory");
    ok(!scalar(grep { m{:/home/agent$} } @$run), "no home volume by default");
    ok(index_of($run, '-d') < 0, "not detached by default");
    ok(index_of($run, 'aicli-pod:bash') >= 0, "the bash image");
}
reset_calls();
{
    my $env = base_env();
    %$env = (%$env, WORKSPACE_DIR => '/work', HOME_VOLUME => 'hv-test', DETACH => '1');
    my ($rc) = run_script(script => $run_sh, args => ['--agent'], cwd => $proj, env => $env);
    is($rc, 0, "run.sh with WORKSPACE_DIR, HOME_VOLUME and DETACH: exit 0");
    my $run = last_run();
    ok(has_pair($run, '-w', '/work') && has_pair($run, '-v', "$proj:/work"), "WORKSPACE_DIR is the path in the container");
    ok(has_pair($run, '-v', 'hv-test:/home/agent'), "HOME_VOLUME is mounted at the home");
    ok(index_of($run, '-d') >= 0 && has_pair($run, '--restart', 'unless-stopped') && index_of($run, '--rm') < 0,
        "DETACH: -d and restart unless-stopped, no --rm");
    ok(index_of($run, '-i') < 0 && index_of($run, '-it') < 0, "and no -i");
}
# the options the claude-agent wrappers share: --dev and --web pick the dev image, the
# device flags of the others reach the container, --port publishes, --restart keeps,
# --force replaces, --ev3 and --camera pass their devices, the proxy goes in
reset_calls();
{
    my $env = base_env();
    my $name = (split m{/}, $proj)[-1];
    my ($rc) = run_script(script => $run_sh, args => ['--dev'], cwd => $proj, env => $env);
    is($rc, 0, "--dev: exit 0");
    my $run = last_run();
    ok(index_of($run, 'aicli-pod:dev') >= 0, "the dev image");
    ok(has_pair($run, '--name', "aicli-pod-dev-$name"), "the name carries the flavor");
    ok((grep { $_ eq '--shm-size=1g' } @$run), "the dev image gets /dev/shm for Firefox");
    ($rc) = run_script(script => $run_sh, args => ['--web'], cwd => $proj, env => $env);
    is($rc, 0, "--web: exit 0");
    ok(index_of(last_run(), 'aicli-pod:dev') >= 0, "--web is the dev image");
}
reset_calls();
{
    my $env = base_env();
    %$env = (%$env, EV3 => 1, CAMERA => 1, PORTS => '5173');
    my ($rc) = run_script(script => $run_sh, args => ['--ev3', '--camera', '--port', '8080'], cwd => $proj, env => $env);
    is($rc, 0, "--ev3 --camera --port: exit 0");
    my $run = last_run();
    ok((grep {/^-p$/} @$run) == 2, "two ports are published");
    ok(has_pair($run, '-p', '127.0.0.1:5173:5173'), "the PORTS environment");
    ok(has_pair($run, '-p', '127.0.0.1:8080:8080'), "and --port 8080");
    ok(has_pair($run, '-e', 'HIDRAW_IDS=0694:0005'), "--ev3 gives the brick's ids to the entrypoint");
    ok((grep {/^--device-cgroup-rule$/} @$run) >= 1, "and a cgroup rule for its hidraw major");
}
reset_calls();
{
    my $env = base_env();
    %$env = (%$env, HTTPS_PROXY => 'http://10.0.0.5:3128');
    my ($rc) = run_script(script => $run_sh, args => [], cwd => $proj, env => $env);
    is($rc, 0, "a proxy in the environment: exit 0");
    my $run = last_run();
    ok(has_pair($run, '-e', 'HTTPS_PROXY=http://10.0.0.5:3128'), "it goes into the container");
}
reset_calls();
{
# the sandbox of the tools: off for an agent's container (the tools need /dev/kfd, the serial
# ports and the home), and a setting from the environment wins
reset_calls();
{
    my $env = base_env();
    my ($rc) = run_script(script => $run_sh, args => [], cwd => $proj, env => $env);
    is($rc, 0, "run.sh with no AI_SANDBOX: exit 0");
    ok(has_pair(last_run(), '-e', 'AI_SANDBOX=none'), "the container gets AI_SANDBOX=none");
    ($rc) = run_script(script => $run_sh, args => [], cwd => $proj, env => {%$env, AI_SANDBOX => 'auto'});
    is($rc, 0, "AI_SANDBOX in the environment: exit 0");
    ok(has_pair(last_run(), '-e', 'AI_SANDBOX=auto'), "  and it is kept, not replaced by none");
}
    my $env = base_env();
    my ($rc, $out) = run_script(script => $run_sh, args => ['--restart', 'sometimes'], cwd => $proj, env => $env);
    is($rc, 2, "--restart with a bad policy: exit 2");
    like($out, qr/bad --restart policy/, "and says so");
    ($rc) = run_script(script => $run_sh, args => ['--restart', 'always'], cwd => $proj, env => $env);
    is($rc, 0, "--restart always: exit 0");
    my $run = last_run();
    ok(index_of($run, '-d') >= 0 && has_pair($run, '--restart', 'always') && index_of($run, '--rm') < 0,
        "detached, the policy kept, no --rm");
}
reset_calls();
{
    # a container of the same name is there: refused, and --force replaces it
    write_file("$stub/containers/aicli-pod-bash-alpha", "true\n");
    my $env = base_env();
    my ($rc, $out) = run_script(script => $run_sh, args => [], cwd => $proj, env => $env);
    is($rc, 1, "a container of the same name: exit 1");
    like($out, qr/already exists.*add --force/s, "and says how to replace it");
    reset_calls();
    ($rc) = run_script(script => $run_sh, args => ['--force'], cwd => $proj, env => $env);
    is($rc, 0, "--force: exit 0");
    ok((grep {$_->[0] eq 'rm'} calls()) == 1, "the old container is removed");
    unlink "$stub/containers/aicli-pod-bash-alpha";
}
reset_calls();
{
    # nothing of the home directory is mounted, whatever is there: the git name goes along as environment
    require IO::Socket::UNIX;
    File::Path::make_path("$home/.ssh");
    write_file("$home/.gitconfig", "[user]\n\tname = test\n");
    write_file("$home/.ssh/known_hosts", "host key\n");
    write_file("$stub/user.name", "A Test\n");
    write_file("$stub/user.email", "test\@example.org\n");
    my %socks;
    for my $s ("$home_real/a.sock", "$tmp/a.sock") {
        $socks{$s} = IO::Socket::UNIX->new(Local => $s, Listen => 1) or die "socket $s: $!";
    }
    my $mounts = sub { my ($r) = @_; map {$r->[$_ + 1]} grep {$r->[$_] eq '-v'} 0 .. $#$r };
    my %e = (%{base_env()}, HOME_VOLUME => 'hv-test', SSH_KNOWN_HOSTS => 1);
    my (undef, $out) = run_script(script => $run_sh, args => [], cwd => $proj, env => {%e, SSH_AUTH_SOCK => "$home_real/a.sock"});
    my $run = last_run();
    is_deeply([$mounts->($run)], ["$proj:/work/alpha", 'hv-test:/home/agent'], "the mounts: the directory and the volume, nothing else");
    like($out, qr/socket is in your home directory: not shared/, "an ssh-agent socket in the home is not shared, and it says so");
    ok(has_pair($run, '-e', 'GIT_AUTHOR_NAME=A Test') && has_pair($run, '-e', 'GIT_COMMITTER_EMAIL=test@example.org'), "the git name and address as environment");
    run_script(script => $run_sh, args => [], cwd => $proj, env => {%e, SSH_AUTH_SOCK => "$tmp/a.sock"});
    is_deeply([$mounts->(last_run())], ["$proj:/work/alpha", 'hv-test:/home/agent', "$tmp/a.sock:/run/ssh-agent.sock", "$home_real/.ssh/known_hosts:/etc/ssh/ssh_known_hosts:ro"], "a socket elsewhere is shared, and the known_hosts with it");
    unlink "$stub/user.name", "$stub/user.email";
    my ($rc) = run_script(script => $run_sh, args => [], cwd => $proj, env => \%e);
    is($rc, 0, "no git name: run.sh still runs");
    ok(!scalar(grep {m/^GIT_AUTHOR/} @{last_run()}), "and gives none");
    unlink "$home/.gitconfig", "$home/.ssh/known_hosts", "$home_real/a.sock", "$tmp/a.sock";
}

# --- pods/entrypoint.sh ---
# the agent's work directory: /work when it is a mount point, unless AI_AGENT_WORK is set
{
    my $env = base_env();
    mkdir("$tmp/aidir-ok") or die "mkdir: $!";
    my ($rc, $out) = run_script(script => $entry_sh, args => ['bash', '-c', 'echo "[$AI_AGENT_WORK]"'],
        cwd => $proj, env => {%$env, AI_DIR => "$tmp/aidir-ok", STUB_MOUNT_WORK => 1});
    is($rc, 0, "entrypoint with a command: exit 0");
    like($out, qr/^\[\/work\]$/m, "/ is a mount point: AI_AGENT_WORK=/work");
    ($rc, $out) = run_script(script => $entry_sh, args => ['bash', '-c', 'echo "[$AI_AGENT_WORK]"'],
        cwd => $proj, env => {%$env, AI_DIR => "$tmp/aidir-ok"});
    like($out, qr/^\[\]$/m, "no mount at /work: AI_AGENT_WORK stays empty");
    ($rc, $out) = run_script(script => $entry_sh, args => ['bash', '-c', 'echo "[$AI_AGENT_WORK]"'],
        cwd => $proj, env => {%$env, AI_DIR => "$tmp/aidir-ok", AI_AGENT_WORK => '/elsewhere', STUB_MOUNT_WORK => 1});
    like($out, qr/^\[\/elsewhere\]$/m, "AI_AGENT_WORK set: it is kept");
}

# the home is a volume: the directories of ssh and the caches are there and the tools may write in them; not the credentials
{
    my $h = "$tmp/homevol";
    mkdir $h or die "mkdir: $!";
    my %e = (%{base_env()}, HOME => $h, AI_DIR => "$tmp/aidir-ok", AI_SANDBOX_WRITE => '/dev/ttyACM0');
    my @sh = (script => $entry_sh, args => ['bash', '-c', 'echo "[$AI_SANDBOX_WRITE]"'], cwd => $proj);
    my ($rc, $out) = run_script(@sh, env => {%e, STUB_MOUNT => $h});
    is($rc, 0, "a home volume: exit 0");
    like($out, qr{^\[/dev/ttyACM0 \Q$h\E/\.ssh \Q$h\E/\.cache \Q$h\E/\.npm \Q$h\E/\.local/share \Q$h\E/\.local/state\]$}m, "the tools may write there, and where the setting said");
    is((stat("$h/.ssh"))[2] & 07777, 0700, "~/.ssh is made, for us only");
    # a command under the real sandbox, as the agent runs it
    SKIP: {
        require ai;
        skip "no landlock here", 3 unless sandbox::abi();
        mkdir "$h/.aicli" or die "mkdir: $!";
        my ($allow) = $out =~ /^\[(.*)\]$/m;
        my $try = sub {
            my ($file) = @_;
            my $pid = fork() // die "fork: $!";
            if (!$pid) {
                sandbox::confine(write => [$proj, grep {-e} split ' ', $allow]) or POSIX::_exit(9);
                open(my $fh, '>', $file) or POSIX::_exit(1);
                POSIX::_exit(0);
            }
            waitpid($pid, 0);
            return $? >> 8;
        };
        is($try->("$h/.ssh/known_hosts"), 0, "known_hosts can be written");
        is($try->("$h/.aicli/agent.json"), 1, "the credentials can not");
        is($try->("$h/.bashrc"), 1, "nor a file of the home itself");
    }
    my $h2 = "$tmp/homeplain";
    mkdir $h2 or die "mkdir: $!";
    ($rc, $out) = run_script(@sh, env => {%e, HOME => $h2});
    like($out, qr{^\[/dev/ttyACM0\]$}m, "a home that is no volume: nothing is added");
    ok(!-e "$h2/.ssh", "and nothing is made");
}

# the machine's volume, new and root's: only a mounted /machine is taken over
reset_calls();
{
    my %e = (%{base_env()}, AI_DIR => "$tmp/aidir-ok");
    run_script(script => $entry_sh, args => ['true'], cwd => $proj, env => {%e, STUB_MOUNT => '/machine'});
    is_deeply([map {$_->[4]} grep {$_->[0] eq 'sudo'} calls()], ['/machine'], "a new machine volume is taken over");
    reset_calls();
    run_script(script => $entry_sh, args => ['true'], cwd => $proj, env => \%e);
    ok(!scalar(grep {$_->[0] eq 'sudo'} calls()), "no such mount: nothing");
}

# AI_DIR not writable by us: sudo takes over that directory only, with a message
SKIP: {
    skip "the unwritable AI_DIR needs a user who is not root", 4 if $< == 0;
    my $ro = "$tmp/aidir-ro";
    mkdir($ro) or die "mkdir $ro: $!";
    chmod 0500, $ro or die "chmod $ro: $!";
    reset_calls();
    my ($rc, $out) = run_script(script => $entry_sh, args => ['bash', '-c', 'echo done'],
        cwd => $proj, env => {%{base_env()}, AI_DIR => $ro});
    is($rc, 0, "an unwritable AI_DIR: the entrypoint goes on (exit 0)");
    like($out, qr/entrypoint: \Q$ro\E is not writable by .* taking it over with sudo/, "and says why");
    my $uid = $<;
    my $gid = (split ' ', $()[0];
    ok(scalar(grep { $_->[0] eq 'sudo' && $_->[1] eq '-n' && $_->[2] eq 'chown' && $_->[3] eq "$uid:$gid" && $_->[4] eq $ro } calls()),
        "sudo -n chown UID:GID on that directory only");
    # sudo fails: a message, not an exit
    chmod 0700, $ro or die "chmod $ro: $!";
    chmod 0500, $ro or die "chmod $ro: $!";
    reset_calls();
    ($rc, $out) = run_script(script => $entry_sh, args => ['bash', '-c', 'echo done'],
        cwd => $proj, env => {%{base_env()}, AI_DIR => $ro, STUB_SUDO_RC => 1});
    is($rc, 0, "sudo fails: still exit 0");
    like($out, qr/sudo -n chown of \Q$ro\E failed/, "with the message");
    chmod 0700, $ro or die "chmod $ro: $!";
}
# the work directory under it, which docker made as root for a mount: taken over too, unless it is a mount
SKIP: {
    skip "the unwritable work directory needs a user who is not root", 2 if $< == 0;
    my $d = "$tmp/aidir-work";
    File::Path::make_path("$d/work");
    chmod 0500, "$d/work" or die "chmod $d/work: $!";
    reset_calls();
    run_script(script => $entry_sh, args => ['bash', '-c', 'true'], cwd => $proj, env => {%{base_env()}, AI_DIR => $d});
    is_deeply([map {$_->[4]} grep { $_->[0] eq 'sudo' } calls()], ["$d/work"], "an unwritable work directory in AI_DIR: only that one is taken over");
    reset_calls();
    run_script(script => $entry_sh, args => ['bash', '-c', 'true'], cwd => $proj, env => {%{base_env()}, AI_DIR => $d, STUB_MOUNT => "$d/work"});
    ok(!scalar(grep { $_->[0] eq 'sudo' } calls()), "a mounted one is the host's: left alone");
    chmod 0700, "$d/work" or die "chmod $d/work: $!";
}
# a writable AI_DIR: no sudo
reset_calls();
{
    my $ok = "$tmp/aidir-w";
    mkdir($ok) or die "mkdir $ok: $!";
    run_script(script => $entry_sh, args => ['bash', '-c', 'true'], cwd => $proj, env => {%{base_env()}, AI_DIR => $ok});
    ok(!scalar(grep { $_->[0] eq 'sudo' } calls()), "a writable AI_DIR: sudo is not called");
}

# --- restarts (exit 75) and updates (exit 76): agent.sh starts the agent again ---
sub set_codes { my ($text) = @_; write_file("$stub/run_codes", $text) }
sub agent_runs { return grep {index_of($_, '--agent') >= 0 && index_of($_, '--machine-file') < 0} map {[@{$_}[1 .. $#$_]]} grep {$_->[0] eq 'run'} calls() }
sub sid { return "$stub/$_[0]" }

# a restart: 75 twice, then 0. The three starts are the same docker run (its arguments), in the foreground
reset_calls(); set_codes("75\n75\n0\n");
{
    my ($rc, $out) = agent($proj, [], env => {AGENT_RESTART_QUICK => 0});
    is($rc, 0, "75, 75, 0: the last exit is the exit code");
    my @runs = agent_runs();
    is(scalar(@runs), 3, "three agent starts");
    is_deeply($runs[0], $runs[1], "the second start has the same arguments as the first");
    is_deeply($runs[1], $runs[2], "the third start has the same arguments too");
    my $n = () = $out =~ /asked for a restart: starting it again/g;
    is($n, 2, "one line each time it is started again");
    ok(has_pair($runs[0], '-e', 'AI_AGENT_RESTART=2'), "in the foreground the agent gets AI_AGENT_RESTART=2");
}

# a quick exit (less than the wait) waits first, and says so
reset_calls(); set_codes("75\n0\n");
{
    my ($rc, $out) = agent($proj, [], env => {AGENT_RESTART_QUICK => 3});
    is($rc, 0, "a quick restart: exit 0 in the end");
    like($out, qr/ran less than 3 s: waiting 3 s before it starts again/, "a quick agent waits, and says so");
}

# another code is this script's exit code, with one start
reset_calls(); set_codes("3\n");
{
    my ($rc) = agent($proj, [], env => {AGENT_RESTART_QUICK => 0});
    is($rc, 3, "exit 3 of the agent: agent.sh exits 3");
    is(scalar(agent_runs()), 1, "and it is not started again");
}

# detached (-d): no loop; the agent gets AI_AGENT_RESTART=1 and docker's restart policy does the rest
reset_calls(); set_codes("75\n0\n");
{
    my ($rc) = agent($proj, ['-d'], env => {AGENT_RESTART_QUICK => 0});
    is($rc, 75, "-d: the agent's code 75 is the exit of agent.sh (docker restarts the container)");
    is(scalar(agent_runs()), 1, "-d: one start, no loop");
    my ($run) = agent_runs();
    ok(has_pair($run, '-e', 'AI_AGENT_RESTART=1'), "-d: AI_AGENT_RESTART=1");
}
unlink "$stub/run_codes";

# the enrollment step is not restarted (it is not the agent): its exit is its own
reset_calls(); set_codes("75\n");
{
    write_file("$stub/enroll_fail", "");
    my ($rc) = agent($proj, [], env => {AGENT_RESTART_QUICK => 0});
    is($rc, 1, "a failed enrollment step is an error, not a restart");
    unlink "$stub/enroll_fail";
    ok(!scalar(agent_runs()), "and the agent is not started");
    unlink "$stub/run_codes";
}

# the private copy: the checkout's pods/run.sh is rewritten by the first start and the agent exits 75; the second
# start runs the copy made at the start, not the rewritten file
{
    my $ck = "$tmp/ck";
    File::Path::make_path("$ck/pods") or die "make_path $ck: $!";
    write_file("$ck/agent.sh", slurp_file($agent_sh), 0755);
    write_file("$ck/pods/run.sh", <<'SH', 0755);
#!/bin/bash
echo "ORIGINAL $*" >> "$AICLI_STUB/rlog"
if [[ " $* " == *" --agent "* ]] && [ ! -e "$AICLI_STUB/rewritten" ]; then
    : > "$AICLI_STUB/rewritten"
    printf '#!/bin/bash\necho REWRITTEN >> "$AICLI_STUB/rlog"\nexit 0\n' > "$CKRUN"
    exit 75
fi
exit 0
SH
    write_file("$ck/pods/docker-bake.hcl", "variable \"AICLI_REPO\" {\n  default = \"https://github.com/aardbeiplantje/aicli\"\n}\n");
    unlink "$stub/rlog", "$stub/rewritten";
    my ($rc) = run_script(script => "$ck/agent.sh", args => [], cwd => $proj,
        env => {%{base_env()}, AICLI_CONFIG => $cfg, CKRUN => "$ck/pods/run.sh", AGENT_RESTART_QUICK => 0});
    is($rc, 0, "a checkout rewritten during a run: the start ends with the agent's code");
    my $log = slurp_file("$stub/rlog");
    my @orig = ($log =~ /ORIGINAL/g);
    is(scalar(@orig), 3, "the restart runs the private copy, the original, each time (enrollment and two starts)");
    unlike($log, qr/REWRITTEN/, "the rewritten file is never run");
}

# a temp directory where nothing may be executed (mounted noexec): the scripts are given to bash. Here the file has no x bit,
# which refuses a direct start the same way
{
    my $nx = "$tmp/nx";
    File::Path::make_path("$nx/pods") or die "make_path $nx: $!";
    write_file("$nx/agent.sh", slurp_file($agent_sh), 0644);
    write_file("$nx/pods/run.sh", qq{#!/bin/bash\necho "RAN \$0" >> "\$AICLI_STUB/nxlog"\nexit 0\n}, 0644);
    write_file("$nx/pods/docker-bake.hcl", "variable \"AICLI_REPO\" {\n  default = \"https://github.com/aardbeiplantje/aicli\"\n}\n");
    unlink "$stub/nxlog";
    my ($rc, $out) = run_script(script => "$nx/agent.sh", args => [], cwd => $proj, env => {%{base_env()}, AICLI_CONFIG => $cfg});
    is($rc, 0, "run.sh that can not be executed directly: the agent starts all the same") or diag($out);
    my $n = () = slurp_file("$stub/nxlog") =~ /^RAN/mg;
    is($n, 2, "the enrollment step and the agent ran");
    # the place of the copy: the user's runtime directory when it is there, and nothing is left in it
    mkdir "$tmp/xdg" or die "mkdir: $!";
    unlink "$stub/nxlog";
    ($rc) = run_script(script => "$nx/agent.sh", args => [], cwd => $proj, env => {%{base_env()}, AICLI_CONFIG => $cfg, XDG_RUNTIME_DIR => "$tmp/xdg"});
    is($rc, 0, "with XDG_RUNTIME_DIR: it starts");
    like(slurp_file("$stub/nxlog"), qr{^RAN \Q$tmp\E/xdg/agent-sh\.}m, "  the copy is made there");
    is_deeply([glob("$tmp/xdg/*")], [], "  and removed at the end");
    unlink "$stub/nxlog";
    ($rc) = run_script(script => "$nx/agent.sh", args => [], cwd => $proj, env => {%{base_env()}, AICLI_CONFIG => $cfg, XDG_RUNTIME_DIR => "$tmp/none"});
    is($rc, 0, "XDG_RUNTIME_DIR that is not there: it starts");
    unlike(slurp_file("$stub/nxlog"), qr{\Q$tmp\E/none}, "  from the temp directory");
}

# --- the update (exit 76): a stand-in git (stub/remote is the fixture of the clone) and docker
sub slurp_file { my ($f) = @_; open(my $fh, '<', $f) or return ''; local $/; my $t = <$fh>; close($fh); return $t // '' }
my $remote = "$stub/remote";
File::Path::make_path("$remote/pods") or die "make_path $remote: $!";
write_file("$remote/agent.sh", "#!/bin/bash\necho \"EXEC \$*\" >> \"\$AICLI_STUB/exec.log\"\necho \"DA=\$DOCKER_ARGS\" >> \"\$AICLI_STUB/exec.log\"\nexit 0\n", 0755);
write_file("$remote/pods/run.sh", "#!/bin/bash\nexit 0\n", 0755);
my $C1 = 'a' x 40;
my $C2 = 'b' x 40;
my $cfg_src = "$cfg/src";
sub reset_update {
    unlink glob("$stub/{run_codes,build_fail,build_id,image_id,clone_fail,fetch_fail,exec.log,build_ref,commit,tags_*}");
    File::Path::remove_tree($cfg_src);
    write_file("$stub/commit", "$C1\n");
    write_file("$stub/image_id", "old1\n");
    write_file("$stub/build_id", "new2\n");
    write_file("$stub/tags_old1", "0\n");
    unlink "$cfg/dirs/$id/version";
}
my $ORIG_DA = '-e X=1 -e Y=2';

# the update: the clone is made, fetched, built from the commit, the exec runs its agent.sh with the original arguments
reset_update(); reset_calls(); set_codes("76\n");
{
    my ($rc, $out) = agent($proj, ['--build', '--foo', '--enroll', $TOKEN, '--broker', $BROKER],
        env => {AGENT_RESTART_QUICK => 0, DOCKER_ARGS => $ORIG_DA});
    is($rc, 0, "an update: the new agent.sh ends the run");
    ok(-f "$cfg_src/agent.sh" && -d "$cfg_src/.git", "the clone is made in the config's src");
    my $ex = slurp_file("$stub/exec.log");
    like($ex, qr/^EXEC --foo --broker \Q$BROKER\E$/m, "the original arguments, without --build, --enroll and its token");
    unlike($ex, qr/\Q$TOKEN\E|--build/, "the token is gone, --build is not kept");
    like($ex, qr/^DA=\Q$ORIG_DA\E$/m, "the environment is the same: DOCKER_ARGS is not added to twice");
    is(slurp_file("$stub/build_ref") =~ s/\s+//gr, $C1, "the image is built from the fetched commit (AICLI_REF)");
    is(slurp_file("$cfg/dirs/$id/version"), "$C1 new2\n", "the commit and the image of the update are kept for this directory");
    my @clone = grep {$_->[0] eq 'git' && index_of($_, 'clone') >= 0} calls();
    ok(@clone && grep({$_ eq 'https://github.com/aardbeiplantje/aicli'} @{$clone[0]}), "the default address is the bake file's");
}

# the address: AICLI_REPO wins over the bake file
reset_update(); reset_calls(); set_codes("76\n0\n");
{
    my ($rc, $out) = agent($proj, [], env => {AGENT_RESTART_QUICK => 0, AICLI_REPO => 'https://example.invalid/fork'});
    my @clone = grep {$_->[0] eq 'git' && index_of($_, 'clone') >= 0} calls();
    ok(@clone && grep({$_ eq 'https://example.invalid/fork'} @{$clone[0]}), "AICLI_REPO is the address of the clone");
}

# no newer version: the same commit again, the agent starts again as it was
reset_update(); reset_calls(); set_codes("76\n0\n");
write_file("$cfg/dirs/$id/version", "$C1 old1\n");
{
    my ($rc, $out) = agent($proj, [], env => {AGENT_RESTART_QUICK => 0});
    is($rc, 0, "no newer version: the agent is started again");
    like($out, qr/no newer version/, "and says so");
    is(scalar(agent_runs()), 2, "two agent starts");
    ok(!-e "$stub/exec.log", "no exec");
}

# a failed fetch, a failed clone, a failed build: one line each, the agent started again as it was
for my $case ([fetch_fail => 'cannot fetch'], [clone_fail => 'cannot clone'], [build_fail => 'does not build']) {
    my ($flag, $text) = @$case;
    reset_update(); reset_calls(); set_codes("76\n0\n");
    write_file("$stub/$flag", "");
    my ($rc, $out) = agent($proj, [], env => {AGENT_RESTART_QUICK => 0});
    is($rc, 0, "$flag: the agent is started again, and exits as it does");
    like($out, qr/update failed: .*\Q$text\E/, "$flag: one line says why");
    is(scalar(agent_runs()), 2, "$flag: two agent starts");
    ok(!-e "$stub/exec.log", "$flag: no exec");
    ok(!-e "$cfg/dirs/$id/version", "$flag: no version kept");
}

# the old image is removed after the build when no other tag has it, never when another tag has it
reset_update(); reset_calls(); set_codes("76\n");
{
    my ($rc) = agent($proj, [], env => {AGENT_RESTART_QUICK => 0});
    ok(scalar(grep {$_->[0] eq 'image' && $_->[1] eq 'rm' && $_->[2] eq 'old1' && @$_ == 3} calls()), "the old image is removed (plain image rm)");
}
reset_update(); reset_calls(); set_codes("76\n");
write_file("$stub/tags_old1", "1\n");
{
    my ($rc) = agent($proj, [], env => {AGENT_RESTART_QUICK => 0});
    ok(!scalar(grep {$_->[0] eq 'image' && $_->[1] eq 'rm'} calls()), "an old image with another tag is kept");
}
reset_update(); unlink "$stub/exec.log";

# an update of a detached agent is not done here: no loop, no update, only the restart level 1
reset_update(); reset_calls(); set_codes("76\n");
{
    my ($rc) = agent($proj, ['-d'], env => {AGENT_RESTART_QUICK => 0});
    ok(!scalar(grep {$_->[0] eq 'git'} calls()), "-d: no update is fetched");
}

# --- the automatic update of an agent: --no-auto-update is kept for the directory, --auto-update forgets it ---
reset_calls(); set_codes("0\n");
{
    my ($rc) = agent($proj, ['--no-auto-update'], env => {AGENT_RESTART_QUICK => 0});
    is($rc, 0, "--no-auto-update: exit 0");
    is(read_line_of("$cfg/dirs/$id/auto-update"), 'off', "the choice is kept for the directory: off");
    my (undef, $s2) = steps();
    ok(has_pair($s2->[0], '-e', 'AI_AGENT_AUTO_UPDATE=0'), "the agent gets AI_AGENT_AUTO_UPDATE=0");
    ok(!scalar(grep {$_ eq '--no-auto-update'} @{$s2->[0]}), "and the flag does not go to ai.pl");
}
reset_calls(); set_codes("0\n");
{
    my ($rc) = agent($proj, [], env => {AGENT_RESTART_QUICK => 0});
    my (undef, $s2) = steps();
    ok(has_pair($s2->[0], '-e', 'AI_AGENT_AUTO_UPDATE=0'), "a later start keeps it off");
}
reset_calls(); set_codes("0\n");
{
    my ($rc) = agent($proj, ['--auto-update'], env => {AGENT_RESTART_QUICK => 0});
    ok(!-e "$cfg/dirs/$id/auto-update", "--auto-update forgets the choice");
    my (undef, $s2) = steps();
    ok(!scalar(grep {$_ =~ m/\AAI_AGENT_AUTO_UPDATE=/} @{$s2->[0]}), "and the agent is updated by the server again (no variable)");
}

# the old image in use by a container: docker refuses its removal, quietly; the update goes on
reset_update(); reset_calls(); set_codes("76\n");
write_file("$stub/rm_fail", "");
{
    my ($rc, $out) = agent($proj, [], env => {AGENT_RESTART_QUICK => 0});
    is($rc, 0, "an old image that is in use: the update goes on (exit 0 of the new agent.sh)");
    unlike($out, qr/removed the old image/, "and no removal is reported");
    ok(scalar(grep {$_->[0] eq 'image' && $_->[1] eq 'rm'} calls()), "docker image rm was tried");
    unlink "$stub/rm_fail";
}

# --- shellcheck, when it is installed ---
SKIP: {
    my $sc = `command -v shellcheck 2>/dev/null`;
    chomp $sc;
    skip "shellcheck is not installed", 3 unless length $sc;
    for my $f ($agent_sh, $run_sh, $entry_sh) {
        my $rc = system($sc, $f) >> 8;
        is($rc, 0, "shellcheck is clean: ".substr($f, length($root_dir) + 1));
    }
}

done_testing();
