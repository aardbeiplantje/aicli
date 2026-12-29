#!/usr/bin/perl
# agent.sh, pods/run.sh and pods/entrypoint.sh: no docker here, so a stand-in `docker` on PATH
# records its arguments (one line per call) and answers the inspect calls from files: a volume
# exists when $STUB/volumes/NAME is there, a container when $STUB/containers/NAME holds "true"
# (running) or "false" (stopped). The entrypoint's sudo and mountpoint are stand-ins too.
# The root checks of agent.sh and the chown by root cannot be tested without root: skipped.
use strict; use warnings;

use Test::More;
use FindBin;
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
    info|image|buildx) exit 0 ;;
    volume)
        [ "$2" = inspect ] && [ -e "$S/volumes/$3" ] && exit 0
        exit 1 ;;
    container)
        if [ "$2" = inspect ] && [ -e "$S/containers/$5" ]; then cat "$S/containers/$5"; exit 0; fi
        exit 1 ;;
    stop)
        [ -e "$S/containers/$2" ] || exit 1
        echo false > "$S/containers/$2"; exit 0 ;;
    rm)
        rm -f "$S/containers/$2" || exit 1; exit 0 ;;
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
    like($out, qr/usage: agent\.sh --enroll TOKEN/, "and prints the usage");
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

# --- the errors before anything is started ---
reset_calls();
{
    my ($rc, $out) = agent($proj, []);
    is($rc, 1, "a first start without --enroll: exit 1");
    like($out, qr/first start needs --enroll TOKEN .*nothing started/, "and says it needs the token");
    ok(!scalar(grep { $_->[0] eq 'run' } calls()), "no container started");
}
reset_calls();
{
    my ($rc, $out) = agent($proj, ['--enroll', $TOKEN]);
    is($rc, 1, "--enroll without a broker: exit 1");
    like($out, qr/--enroll needs --broker URL \(or AICLI_BROKER\)/, "and says so");
    ok(!scalar(grep { $_->[0] eq 'run' } calls()), "no container started");
}
{
    # the home directory and / are refused
    my ($rc, $out) = agent($home_real, ['--enroll', $TOKEN, '--broker', $BROKER]);
    is($rc, 1, "the home directory is refused");
    like($out, qr/your home .*cd into a directory for the agent/, "and says so");
    ($rc, $out) = agent('/', ['--enroll', $TOKEN, '--broker', $BROKER]);
    is($rc, 1, "/ is refused");
    like($out, qr/the agent's directory is \/: cd into/, "and says so");
}

# --- the first start: enrollment and the run ---
reset_calls();
{
    my ($rc, $out) = agent($proj, ['--enroll', $TOKEN, '--broker', $BROKER, '--tags', 'arduino,gfx1151', '--name', 'strix']);
    is($rc, 0, "the first start with --enroll: exit 0");
    my $id = id_of($proj);
    like($out, qr/^agent directory \Q$proj\E, volume aicli-agent-\Q$id\E, container aicli-agent-\Q$id\E$/m,
        "one line with the directory, the volume and the container");
    my $run = last_run();
    ok($run, "docker run is called");
    is($run->[0], '--init', "the run options come first: --init");
    ok(has_pair($run, '--name', "aicli-agent-$id"), "the container is named by the id");
    ok(has_pair($run, '-v', "$proj:/work"), "the directory is mounted at /work");
    ok(has_pair($run, '-w', '/work'), "and is the working directory");
    ok(has_pair($run, '-e', 'AI_AGENT_WORK=/work'), "AI_AGENT_WORK=/work is passed");
    ok(has_pair($run, '-v', "aicli-agent-$id:/home/agent"), "the home volume is mounted at /home/agent");
    ok(index_of($run, '--rm') >= 0, "a foreground run: --rm");
    ok(index_of($run, '-d') < 0, "and not detached");
    is_deeply([@{$run}[-9 .. -1]], ['--agent', '--enroll', $TOKEN, '--broker', $BROKER, '--tags', 'arduino,gfx1151', '--name', 'strix'],
        "the image's command: --agent, the enrollment, the tags and the name");
    is($run->[-10], 'aicli-pod:bash', "the bash image");
    ok(index_of($run, '--no-bluetooth') < 0 && index_of($run, '--network') < 0, "no bluetooth by default");
    ok(index_of($run, '/run/ssh-agent.sock') < 0, "no ssh-agent by default");
}

# the name and the tags when they are not given: <short hostname>-<directory>, "regular" for bash
reset_calls();
{
    my ($rc, $out) = agent($gitdir, ['--enroll', $TOKEN, '--broker', $BROKER]);
    is($rc, 0, "a first start with the defaults: exit 0");
    my $name = short_host().'-aicli';
    like($out, qr/^agent name: \Q$name\E \(tags: regular\)$/m, "the name is <host>-<directory without .git>, the tags regular");
    my $run = last_run();
    is_deeply([@{$run}[-9 .. -1]], ['--agent', '--enroll', $TOKEN, '--broker', $BROKER, '--tags', 'regular', '--name', $name],
        "the enrollment carries them");
    ok(has_pair($run, '-v', "$gitdir:/work"), "the clone is mounted at /work");
}

# the flavor's name is the default tag; the user's flags win over the defaults
reset_calls();
{
    my ($rc) = agent($proj2, ['--rocm', '--enroll', $TOKEN, '--broker', $BROKER, '--bluetooth', '--ssh-agent', '--no-chat']);
    is($rc, 0, "--rocm, --bluetooth and --ssh-agent with an enrollment: exit 0");
    my $run = last_run();
    ok(index_of($run, '--ipc=host') >= 0, "the rocm image's options (--ipc=host)");
    ok(index_of($run, '--network') >= 0, "--bluetooth: the host network");
    is($run->[index_of($run, '--network') + 1], 'host', "the network is host");
    ok(index_of($run, '--no-chat') >= 0, "the ai.pl option goes to ai.pl after --agent");
    is($run->[index_of($run, '--tags') + 1], 'rocm', "the tag of the rocm flavor is rocm");
    ok(index_of($run, '--agent') < index_of($run, '--no-chat'), "after --agent");
    ok(index_of($run, '--ssh-agent') < 0, "--ssh-agent is not an ai.pl option");
    my $ai = index_of($run, '--agent');
    is($run->[$ai + 7], '--name', "ai.pl's --name follows its tags");
    is($run->[$ai + 8], short_host().'-alpha', "the default name of the enrollment: <host>-<directory>");
}

# --- later starts ---
my $vol_proj = "aicli-agent-".id_of($proj);
write_file("$stub/volumes/$vol_proj", "");
reset_calls();
{
    my ($rc, $out) = agent($proj, []);
    is($rc, 0, "a later start: exit 0 (the volume exists)");
    my $run = last_run();
    is($run->[-1], '--agent', "the command is --agent alone");
    ok(index_of($run, '--enroll') < 0, "no enrollment");
    ok(has_pair($run, '-v', "aicli-agent-".id_of($proj).":/home/agent"), "the same home volume");
}

# a running container of the directory: refused, with the way to stop it
write_file("$stub/containers/aicli-agent-".id_of($proj), "true\n");
reset_calls();
{
    my ($rc, $out) = agent($proj, []);
    is($rc, 1, "a running container of the directory: exit 1");
    like($out, qr/runs in container aicli-agent-\S+: agent\.sh --stop stops it/, "and names agent.sh --stop");
    ok(!scalar(grep { $_->[0] eq 'run' } calls()), "no second container");
}

# a stopped container: removed (checked), then the run goes on
write_file("$stub/containers/aicli-agent-".id_of($proj), "false\n");
reset_calls();
{
    my ($rc) = agent($proj, []);
    is($rc, 0, "a stopped container: exit 0");
    my @c = calls();
    my ($rm) = grep { $_->[0] eq 'rm' } @c;
    ok($rm && $rm->[1] eq "aicli-agent-".id_of($proj), "the stopped container is removed first");
    ok(scalar(grep { $_->[0] eq 'run' } @c), "and the run goes on");
}

# --stop: stop and remove the running container
write_file("$stub/containers/aicli-agent-".id_of($proj), "true\n");
reset_calls();
{
    my ($rc, $out) = agent($proj, ['--stop']);
    is($rc, 0, "--stop: exit 0");
    like($out, qr/stopped and removed aicli-agent-\S+ \(volume \Q$vol_proj\E kept\)/, "and says so");
    my @c = calls();
    ok((grep { $_->[0] eq 'stop' } @c) && (grep { $_->[0] eq 'rm' } @c), "stop and rm are called");
    ok(!-e "$stub/containers/aicli-agent-".id_of($proj), "the container is gone");
}

# --- two directories of one name, and a directory with a space ---
my $a = "$tmp/one/proj";
my $b = "$tmp/two/proj";
File::Path::make_path($a, $b) or die "make_path: $!";
$a = Cwd::abs_path($a);
$b = Cwd::abs_path($b);
reset_calls();
{
    my ($rc1) = agent($a, ['--enroll', $TOKEN, '--broker', $BROKER]);
    my ($rc2) = agent($b, ['--enroll', $TOKEN, '--broker', $BROKER]);
    is($rc1 + $rc2, 0, "both same-named directories start");
    my @runs = grep { $_->[0] eq 'run' } calls();
    my ($n1, $n2) = map { $_->[index_of($_, '--name') + 1] } @runs[0, 1];
    isnt($n1, $n2, "and they have different containers");
    like($n1, qr/^aicli-agent-proj-[0-9a-f]{6}$/, "named by the directory's name and a hash");
    ok(has_pair($runs[0], '-v', "$a:/work") && has_pair($runs[1], '-v', "$b:/work"), "each mounts its own directory");
}
reset_calls();
{
    my ($rc, $out) = agent($space, ['--enroll', $TOKEN, '--broker', $BROKER]);
    is($rc, 0, "a directory with a space: exit 0");
    my $run = last_run();
    ok(has_pair($run, '-v', "$space:/work"), "the mount is one argument with the space in it");
    like($out, qr/container aicli-agent-agent-one-[0-9a-f]{6}$/m, "the id has the space replaced");
    is(scalar(grep { $_ eq "$space:/work" } @$run), 1, "and one such argument");
}

# AGENT_VOLUME overrides the volume's name
reset_calls();
{
    write_file("$stub/volumes/my-agent-vol", "");
    my ($rc, $out) = agent($proj2, [], env => {AGENT_VOLUME => 'my-agent-vol'});
    is($rc, 0, "AGENT_VOLUME: exit 0 with that volume (the directory has none of its own)");
    ok(has_pair(last_run(), '-v', "my-agent-vol:/home/agent"), "the volume is mounted");
}

# -d: detached, restarting by itself
reset_calls();
{
    write_file("$stub/volumes/aicli-agent-".id_of($proj2), "");
    my ($rc) = agent($proj2, ['-d']);
    is($rc, 0, "-d: exit 0");
    my $run = last_run();
    ok(index_of($run, '-d') >= 0 && has_pair($run, '--restart', 'unless-stopped'), "detached, restart unless-stopped");
    ok(index_of($run, '--rm') < 0, "and no --rm");
}

# an unwritable directory: refused
SKIP: {
    skip "the unwritable directory needs a user who is not root", 1 if $< == 0;
    my $ro = "$tmp/ro-dir";
    File::Path::make_path($ro);
    chmod 0500, $ro or die "chmod $ro: $!";
    my ($rc, $out) = agent($ro, ['--enroll', $TOKEN, '--broker', $BROKER]);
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
reset_calls();
{
    # the home volume is mounted before the .gitconfig file (which is a file inside the home)
    write_file("$home/.gitconfig", "[user]\n\tname = test\n");
    my $env = base_env();
    %$env = (%$env, HOME_VOLUME => 'hv-test');
    run_script(script => $run_sh, args => [], cwd => $proj, env => $env);
    my $run = last_run();
    my $vi = index_of($run, 'hv-test:/home/agent');
    my $gi = index_of($run, "$home_real/.gitconfig:/home/agent/.gitconfig:ro");
    ok($vi >= 0 && $gi > $vi, "the home volume comes before the .gitconfig mount");
    unlink "$home/.gitconfig";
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
