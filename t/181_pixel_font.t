#!/usr/bin/perl
# the pixel font of the page's font choice: VT323 (SIL Open Font License) in ai/ui/vendor/fonts, its file is the one
# NOTICE names (the checksum), its licence is there. The page has the choice (default, pixel; default is the look's
# own font, nothing set), and the file is served by the agent behind the login only, as font/woff2.
use strict; use warnings;

use Test::More;
use Cwd ();
use Digest::SHA ();
use Socket ();
use FindBin;
use lib "$FindBin::Bin/lib";
use Page;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

# the directory of the checkout, before TestAI::setup changes the working directory
my $dir = Cwd::abs_path("$FindBin::Bin/..");

$::DEBUG = 0;
$::UI = 1;
$::ORIG_ENV{AI_PROJECT_FILE} = '';

use ai;
use ui;
use TestAI;

TestAI::setup();
$ui::OUTBOX = [];
$ui::active = undef;
$ui::gate = 'gate-secret';
$ui::token = 'local-token-0123456789abcdef';
$ui::html_file = "$dir/ai/ui/index.html"; # the agent's files are next to the page (set when it starts)

sub slurp {
    my ($file) = @_;
    open(my $fh, '<:raw', $file) or die "no $file: $!";
    local $/;
    my $bytes = <$fh>;
    close($fh);
    return $bytes;
}

my $fonts = "$dir/ai/ui/vendor/fonts";
my $font_file = "$fonts/vt323-latin-400.woff2";

# --- the files: the font, its licence, and the NOTICE with its checksum ---------------------
{
    ok(-f $font_file, 'the font file is in ai/ui/vendor/fonts');
    ok(-f "$fonts/VT323-OFL.txt", 'and its licence next to it');
    ok(-f "$fonts/NOTICE", 'and the NOTICE that names it');
    my $notice = slurp("$fonts/NOTICE");
    my ($sum) = $notice =~ m/SHA-256: ([0-9a-f]{64})/;
    is(Digest::SHA::sha256_hex(slurp($font_file)), $sum, 'the file is the one NOTICE names (its SHA-256)');
    like($notice, qr/Copyright 2011, The VT323 Project Authors/, 'NOTICE names the copyright');
    like($notice, qr/SIL Open Font License, Version 1\.1/, 'and the licence');
    like(slurp("$fonts/VT323-OFL.txt"), qr/SIL OPEN FONT LICENSE Version 1\.1/, 'the licence text is the OFL 1.1');
    is(substr(slurp($font_file), 0, 4), 'wOF2', 'the file is a WOFF2 font');
}

# --- the page: the font and the choice, the default takes nothing from the page ---------------
{
    my $html = Page::text("$dir/ai/ui/index.html"); # with its script and style
    like($html, qr{\@font-face \{ font-family: "VT323";}, 'the page declares VT323');
    like($html, qr{url\("/vendor/fonts/vt323-latin-400\.woff2"\)}, 'from the agent\'s own address for it');
    like($html, qr{html\[data-font="pixel"\] \{ --mono: "VT323"}, 'pixel sets the monospace and sans text to VT323');
    like($html, qr{--fscale: 1\.2;}, 'and raises the size for its smaller letters');
    like($html, qr{<select id="font" aria-label="font">\s*<option value="default">default</option>\s*<option value="pixel">pixel</option>}s,
        'the menu offers default and pixel');
    like($html, qr{var FONTS = \["default", "pixel"\];}, 'the page\'s list of choices');
    like($html, qr{localStorage\.getItem\("aicli-font"\)}, 'the choice is kept in this browser');
    unlike($html, qr{html\[data-font="default"\]}, 'the default has no rule of its own (it is the look\'s font)');
}

# --- the agent serves the file behind the login ----------------------------------------------
sub dispatch {
    my ($m, $path, $h) = @_;
    socketpair(my $a, my $b, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC()) or die "socketpair: $!";
    $a->blocking(0); $b->blocking(0);
    my $cn = {fh => $a, out => '', req => ''};
    ui::_dispatch($cn, $m, $path, $h // {}, '');
    return ($cn, $a, $b);
}
sub reply {
    my ($cn, $a, $b) = @_;
    my $raw = '';
    for (1 .. 200) {
        my $n = sysread($b, my $buf, 65536);
        if (defined $n and $n > 0) { $raw .= $buf; next }
        last if $cn->{closed} or (defined $n and $n == 0 and $raw =~ m/\r\n\r\n/);
        select(undef, undef, undef, 0.01);
    }
    close($a); close($b);
    my ($code) = $raw =~ m{\AHTTP/1\.1 (\d+)};
    my ($head, $body) = split /\r\n\r\n/, $raw, 2;
    return ($code // '', $head // '', $body // '');
}

my $gate = {'x-aicli-gate' => 'gate-secret'};
{
    my ($code, $head, $body) = reply(dispatch('GET', '/vendor/fonts/vt323-latin-400.woff2', $gate));
    is($code, 200, 'GET of the font, behind the login: 200');
    like($head, qr{^Content-Type: font/woff2\r?$}m, 'as a WOFF2 font');
    is($body, slurp($font_file), 'the bytes of the file, as they are');
    is(length($body), -s $font_file, 'the whole file');
}
{
    my ($code) = reply(dispatch('GET', '/vendor/fonts/vt323-latin-400.woff2', {}));
    is($code, 401, 'without the login: 401, no font');
}
{
    my ($code) = reply(dispatch('GET', '/vendor/fonts/missing.woff2', $gate));
    is($code, 404, 'a font that is not there: 404');
    my ($code2) = reply(dispatch('GET', '/vendor/fonts/../../ai.pm', $gate));
    is($code2, 404, 'a path out of the fonts directory: 404');
    my ($code3) = reply(dispatch('GET', '/vendor/fonts/vt323-latin-400.ttf', $gate));
    is($code3, 404, 'only woff2 files are served from there');
}

done_testing();
