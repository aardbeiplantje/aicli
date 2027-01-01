package Page;
# a page of ai/ui as one text for the tests: the HTML and, after it, its own scripts and stylesheets (the files it
# loads with src= and href=; the vendored ones and the icons are left out)
use strict; use warnings;
use File::Basename ();

sub slurp {
    my ($file) = @_;
    open(my $fh, '<', $file) or die "$file: $!";
    local $/;
    return scalar <$fh>;
}

sub text {
    my ($file) = @_;
    my $html = slurp($file);
    my $dir = File::Basename::dirname($file);
    my @files = $html =~ m{<(?:script src|link rel="stylesheet" href)="/([a-z-]+\.(?:js|css))"}g;
    return join("\n", $html, map { slurp("$dir/$_") } @files);
}

1;
