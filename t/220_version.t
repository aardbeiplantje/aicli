#!/usr/bin/perl
# the version the agent logs at its start (utils::version): an image's file "version", else the commit of a git
# checkout, else "unknown"; and pods/Dockerfile writes that file from its pin
use strict; use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/..";
use File::Temp ();
use utils ();

my $dir = File::Temp::tempdir(CLEANUP => 1);
is(utils::version($dir), 'unknown', "no file and no checkout: unknown");
open(my $fh, '>', "$dir/version") or die $!;
print {$fh} "0123456789ab 2026-12-29\n";
close($fh) or die $!;
is(utils::version($dir), '0123456789ab 2026-12-29', "an image's file is the version");
SKIP: {
    my $root = "$FindBin::Bin/..";
    skip "no git checkout", 1 unless -e "$root/.git" and !-e "$root/version" and `git --version 2>/dev/null`;
    like(utils::version(), qr/\A[0-9a-f]{12} \d{4}-\d\d-\d\d \(git\)\z/, "a checkout says its commit and date");
}
my $slurp = sub { open(my $h, '<', "$FindBin::Bin/../$_[0]") or die "$_[0]: $!"; local $/; my $s = <$h>; close($h); $s };
like($slurp->('pods/Dockerfile'), qr/AICLI_REF"\).*> \/out\/version;/, "the pods' image has the file");
like($slurp->('ai.pl'), qr/log::audit\("remote agent \$name: ai\.pl version "\.utils::version\(\)\)/, "the agent logs it at its start");
done_testing();
