#!/usr/bin/perl
# the modules the images copy (Dockerfile, both COPY lines of the main image; pods/Dockerfile's install line):
# every local module the programs load, directly or through another, is in each of them. A module left out of a
# COPY line makes the web interface die at its start (the pods' install stops on a name it does not have).
use strict; use warnings;

use Test::More;
use FindBin;

my $ROOT = "$FindBin::Bin/..";
sub slurp { my ($f) = @_; open(my $fh, '<', $f) or die "$f: $!\n"; local $/; my $s = <$fh>; close($fh); return $s }

# the local modules of the root: NAME.pm files, and what each one loads (use/require of a name with a file here)
my %local = map { (my $f = $_) =~ s{\A.*/}{}; ($f =~ s/\.pm\z//r => 1) }
    grep { m{\.pm\z} } glob("$ROOT/*.pm");
my %needs;
for my $name (keys %local) {
    my $src = slurp("$ROOT/$name.pm");
    # a module loaded by name (the name is the file's, as written in the source)
    $needs{$name} = [ grep { $local{$_} } ($src =~ m/^\s*(?:use|require)\s+([A-Za-z_]\w*)\b/mg) ];
}
my %prog;
for my $f (qw(ai.pl)) {
    my $src = slurp("$ROOT/$f");
    $prog{$_} = 1 for grep { $local{$_} } ($src =~ m/^\s*(?:use|require)\s+([A-Za-z_]\w*)\b/mg);
}
# the closure: what the programs load, and what those load
my %need = %prog;
my @todo = keys %prog;
while (@todo) {
    my $m = shift @todo;
    for my $d (@{$needs{$m} // []}) {
        next if $need{$d};
        $need{$d} = 1;
        push @todo, $d;
    }
}
$need{$_} = 1 for qw(remote_chat remote_tunnel remote_bind remote_hub remote_tools remote_agent ui worker);
my @need = sort map { "$_.pm" } grep { $local{$_} } keys %need;
ok(scalar(@need) > 5, "the programs load local modules (".scalar(@need).")");

my $main = slurp("$ROOT/Dockerfile");
my @copies = $main =~ m/^COPY (ai\.pl [^\n]*?) \/\s*$/mg;
ok(@copies >= 2, "the main image has its COPY lines (".scalar(@copies).")");
for my $i (0 .. $#copies) {
    my @have = sort grep { /\.pm\z/ } split ' ', $copies[$i];
    my %have = map { $_ => 1 } @have;
    my @miss = grep { !$have{$_} } @need;
    is_deeply(\@miss, [], "COPY line ".($i + 1)." of the main image has every module it loads")
        or diag("missing: @miss");
}

my $pod = slurp("$ROOT/pods/Dockerfile");
my ($install) = $pod =~ m/install -m 0644(.*?)\/out\/;/s;
ok(defined $install, "the pods' install line is there") or BAIL_OUT("no install line");
my %pod = map { $_ => 1 } ($install =~ m/"\$tmp\/src\/([\w.]+)"/g);
my @pmiss = grep { !$pod{$_} } @need;
is_deeply(\@pmiss, [], "the pods' install line has every module it loads")
    or diag("missing: @pmiss");

done_testing();
