#!/usr/bin/perl
# the pods' fetch stage (pods/Dockerfile): ai.pl and its modules come from one pinned commit of the
# repository (AICLI_REF). The install line names the modules it copies: they are the modules of the main
# image's COPY line, the pin is the same in pods/docker-bake.hcl, and when this clone has the pinned
# commit, that commit has every one of them and no other module at its root (the install stops on a
# name the archive does not have, so a pin that is not moved with the install line fails the build).
use strict; use warnings;

use Test::More;
use FindBin;

my $ROOT = "$FindBin::Bin/..";
sub slurp { my ($f) = @_; open(my $fh, '<', $f) or die "$f: $!\n"; local $/; my $s = <$fh>; close($fh); return $s }

my $pod  = slurp("$ROOT/pods/Dockerfile");
my $bake = slurp("$ROOT/pods/docker-bake.hcl");
my $main = slurp("$ROOT/Dockerfile");

my ($ref) = $pod =~ m/^ARG AICLI_REF=([0-9a-f]{40})\s*$/m;
ok($ref, "pods/Dockerfile pins one full commit id") or BAIL_OUT("no pin in pods/Dockerfile");
my ($bake_ref) = $bake =~ m/variable "AICLI_REF" \{\s*default = "([0-9a-f]{40})"/;
is($bake_ref, $ref, "pods/docker-bake.hcl pins the same commit");

# the modules the install line copies out of the archive's root
my ($install) = $pod =~ m/install -m 0644(.*?)\/out\/;/s;
ok(defined $install, "the fetch stage installs its modules") or BAIL_OUT("no install line");
my @got = sort grep {/\.pm\z/} ($install =~ m/"\$tmp\/src\/([\w.]+)"/g);

# the main image copies the same modules (its first COPY line)
my ($copy) = $main =~ m/^COPY (ai\.pl [^\n]*?) \/\s*$/m;
ok(defined $copy, "the main image's COPY line is there") or BAIL_OUT("no COPY line in Dockerfile");
my @want = sort grep {/\.pm\z/} split ' ', $copy;
is_deeply(\@got, \@want, "the pods copy the main image's modules, no more and no less")
    or diag("pods: @got\nmain: @want");

# the pinned commit, when this clone has it (a clone with no history, or the image, skips this)
my @tree = eval {
    open(my $ls, '-|', 'git', '-C', $ROOT, 'ls-tree', '-r', '--name-only', $ref) or die "git\n";
    my @f = map {chomp; $_} <$ls>;
    close($ls) or die "git\n";
    @f;
};
SKIP: {
    skip "this clone has not the pinned commit $ref", 4 unless @tree;
    my %root = map {$_ => 1} grep {!m{/}} @tree;
    my @at_pin = sort grep {/\.pm\z/} keys %root;
    my @missing = grep {!$root{$_}} @got;
    is_deeply(\@missing, [], "every module the install line copies is in the pinned commit")
        or diag("not in the pinned commit: @missing");
    is_deeply(\@got, \@at_pin, "the pinned commit has no module the install line leaves out");
    ok($root{'ai.pl'}, "ai.pl is in the pinned commit");
    ok((grep {m{\Aai/}} @tree), "and its ai/ directory (the templates and the page)");
}

done_testing();
