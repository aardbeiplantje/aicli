#!/usr/bin/perl
# what an agent says about its machine (remote_agent.pm about, stage 2 of the helpers): the shape, no host or user
# name or path in it, the GPU word from the KFD node properties, the programs on PATH (a stand-in directory), the
# NVIDIA names from nvidia-smi (a stand-in with a time limit), and the strings the broker would refuse left out.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..";
use File::Temp ();
use Sys::Hostname ();
use POSIX ();

use utils ();
use remote_agent;

my $tmp = File::Temp::tempdir(CLEANUP => 1, DIR => ($ENV{TMPDIR} // '/tmp'));
my ($sleep_dir) = grep {-x "$_/sleep"} split /:/, $ENV{PATH} // '';
my $sleep = (defined $sleep_dir ? $sleep_dir : '/usr/bin').'/sleep';

# --- the GPU word: gfx_target_version as the KFD node has it
is(remote_agent::_gfx_word(110501), 'gfx1151', 'the KFD version 110501 is gfx1151');
is(remote_agent::_gfx_word(90010), 'gfx90a', 'the KFD version 90010 is gfx90a');
is(remote_agent::_gfx_word(120001), 'gfx1201', 'the KFD version 120001 is gfx1201');

# --- the shape of about() on this machine
my $a = remote_agent::about();
ok(ref $a eq 'HASH', 'about() gives a hash of what the machine has');
my %known = map {($_ => 1)} qw(os arch cpu cores memory_gb gpu programs devices version);
is_deeply([grep {!$known{$_}} sort keys %$a], [], 'only the known keys');
my $word = qr{\A[A-Za-z0-9 ._+()/@,:-]{1,80}\z};
for my $k (qw(os arch cpu version)) {
    next unless defined $a->{$k};
    like($a->{$k}, $word, "$k is a string the broker takes");
}
for my $k (qw(gpu programs devices)) {
    next unless defined $a->{$k};
    ok(ref $a->{$k} eq 'ARRAY' && @{$a->{$k}} <= 40, "$k is a list of at most 40");
    for my $item (@{$a->{$k}}) { like($item, qr{\A[A-Za-z0-9 ._+()/@,:-]{1,40}\z}, "$k item $item") }
}
ok(!defined $a->{cores} || $a->{cores} =~ m/\A\d+\z/, 'cores is a whole number');
ok(!defined $a->{memory_gb} || $a->{memory_gb} =~ m/\A\d+\z/, 'memory is a whole number of GB');
if (defined $a->{cores} and open(my $fh, '<', '/proc/cpuinfo')) {
    my $n = () = grep {m/^processor\s*:/} <$fh>;
    close($fh);
    is($a->{cores}, $n, 'cores are the processors of /proc/cpuinfo');
}
my $host = Sys::Hostname::hostname() // '';
my $user = $ENV{USER} // $ENV{LOGNAME} // '';
my $all = join("\n", map {ref $a->{$_} ? @{$a->{$_}} : $a->{$_}} sort keys %$a);
ok(!($host ne '' and index($all, $host) >= 0), 'no host name in it');
ok(!($user ne '' and length $user > 2 and index($all, $user) >= 0), 'no user name in it');
ok($all !~ m{/home/|/work|/data/|/tmp/}, 'no path of this machine in it');

# --- the programs on PATH: a stand-in directory, the program list of the agent
my $bin = "$tmp/bin";
mkdir($bin) or die "cannot make $bin: $!\n";
for my $p (qw(gcc hipcc)) {
    open(my $fh, '>', "$bin/$p") or die "cannot write $bin/$p: $!\n";
    print {$fh} "#!/bin/sh\nexit 0\n";
    close($fh) or die "cannot close $bin/$p: $!\n";
    chmod(0755, "$bin/$p") or die "cannot chmod $bin/$p: $!\n";
}
{
    local $ENV{PATH} = $bin;
    my $b = remote_agent::about();
    is_deeply($b->{programs}, ['gcc', 'hipcc'], 'the programs on PATH, in the agent\'s list order');
}

# --- NVIDIA: nvidia-smi on PATH gives the names (the word is lower case, spaces to dashes)
my $smi = "$bin/nvidia-smi";
open(my $fh, '>', $smi) or die "cannot write $smi: $!\n";
print {$fh} "#!/bin/sh\necho 'NVIDIA GeForce RTX 4090'\n";
close($fh) or die "cannot close $smi: $!\n";
chmod(0755, $smi) or die "cannot chmod $smi: $!\n";
{
    local $ENV{PATH} = $bin;
    my $b = remote_agent::about();
    ok((grep {$_ eq 'nvidia-geforce-rtx-4090'} @{$b->{gpu} // []}), 'the NVIDIA name from nvidia-smi');
}

# --- a slow nvidia-smi is cut at 1.5 s: about() returns in time, without its names
open($fh, '>', $smi) or die "cannot write $smi: $!\n";
print {$fh} "#!/bin/sh\nexec $sleep 20\n";
close($fh) or die "cannot close $smi: $!\n";
{
    local $ENV{PATH} = $bin;
    my $t0 = time;
    my $b = remote_agent::about();
    ok(time - $t0 < 10, 'a slow nvidia-smi does not hold about() (1.5 s limit)');
    ok(!grep({$_ eq 'nvidia-slow'} @{$b->{gpu} // []}), 'and its names are not kept');
}

# --- the strings the broker would refuse are left out: the GPU list keeps the good ones
{
    local $ENV{PATH} = $bin;
    open($fh, '>', $smi) or die "cannot write $smi: $!\n";
    print {$fh} "#!/bin/sh\necho 'NVIDIA Good'\n";
    close($fh) or die "cannot close $smi: $!\n";
    chmod(0755, $smi) or die "cannot chmod $smi: $!\n";
    my $b = remote_agent::about();
    ok((grep {$_ eq 'nvidia-good'} @{$b->{gpu} // []}), 'a usable name is kept');
}

# --- with no PATH and no programs: the probes that remain (no programs key, no GPU from nvidia-smi)
{
    local $ENV{PATH} = "$tmp/empty";
    my $b = remote_agent::about();
    ok(!exists $b->{programs}, 'no programs key when none is on PATH');
    ok(!grep({$_ eq 'nvidia-good'} @{$b->{gpu} // []}), 'and no NVIDIA name without nvidia-smi');
}

done_testing();
