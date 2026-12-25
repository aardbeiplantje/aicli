#!/usr/bin/perl
# the image gets every program file of the repository: each module in the root
# is in the COPY lines of the Dockerfile (a missing one only shows at run time)
use strict; use warnings;

use Test::More;
use FindBin;

my $ROOT = "$FindBin::Bin/..";
opendir(my $dh, $ROOT) or die "opendir: $!";
my @pm = sort grep {/\.pm\z/} readdir($dh);
closedir($dh);

open(my $fh, '<', "$ROOT/Dockerfile") or die "Dockerfile: $!";
my @copy = grep {/^COPY\s/} <$fh>;
close($fh);
my %in = map {$_ => 0} @pm;
for my $line (@copy) {
    for my $f (@pm) {
        $in{$f}++ if $line =~ m/(?<![\w.])\Q$f\E(?![\w.])/;
    }
}

ok(@pm, "there are modules in the root");
for my $f (@pm) {
    ok($in{$f}, "$f is copied into the image (in every stage that has the program)");
}

# stl2goo of the slice tools: stl-slicer at a whole commit id (checked after the fetch), on the PATH, before the code's COPY
open($fh, '<', "$ROOT/Dockerfile") or die "Dockerfile: $!";
my $docker = do {local $/; <$fh>};
close($fh);
like($docker, qr/^ARG STL_SLICER_COMMIT=[0-9a-f]{40}$/m, "stl-slicer pinned to a whole commit id");
like($docker, qr/test "\$\(git rev-parse HEAD\)" = "\$\{STL_SLICER_COMMIT\}"/, "the commit checked after the fetch");
like($docker, qr{ln -s /opt/stl-slicer/bin/stl2goo /usr/local/bin/stl2goo}, "stl2goo on the PATH");
ok(index($docker, 'STL_SLICER_COMMIT') < rindex($docker, 'COPY ai.pl'), "built before the dev stage copies the code (the build cache)");

done_testing();
