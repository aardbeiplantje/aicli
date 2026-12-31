#!/usr/bin/perl
# The job's texts on the page: a job's text is kept as bytes (ai::to_bytes), the page's JSON encodes characters once. jobs::detail and
# jobs::view give the page characters, so a quote, a dash, a bullet, an accent, a euro sign or Japanese reaches the page once encoded
# (not as "â" and hidden characters), and a cut at the length limit never lands inside a character. The OCR block's data too.
use strict; use warnings;

use Test::More;
use FindBin;
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

TestAI::setup();

my $TEXT = "\x{201c}Molenaarssoep\x{201d} \x{2013} 250 gr. \x{2022} caf\x{e9} \x{20ac} \x{65e5}\x{672c}\nlast line";
my $BYTES = $TEXT; utf8::encode($BYTES);          # what a job's finish gives (ai::to_bytes)
my $J = JSON::XS->new->utf8->canonical->allow_nonref;

# the page's JSON: encoded once, as the server sends it; decoded as the browser does
sub page_of { my ($v) = @_; return $J->decode($J->encode($v)) }

my (@PENDING, %DONE);
sub fake_job { return bless({start => sub { push @PENDING, $_[0] },
    finish => sub { my ($r) = @_; die "$r->{error}\n" if $r->{error}; return $r->{text} }}, 'tools::job') }
sub start_job { my ($tool, @args) = @_; my $rec = jobs::start($tool, fake_job(), args => [@args]);
    $DONE{$rec->{id}} = pop @PENDING; return $rec->{id} }

# a finished OCR job: its text in the record as bytes
my $id = start_job('ocr', 'scan.png', '', '', 'model', '');
$DONE{$id}->({text => $BYTES});

my $d = page_of(jobs::detail($id));
is($d->{text}, $TEXT, "the detail's text reaches the page once encoded: the characters as they are");
unlike($d->{text}, qr/\x{00e2}/, "no mojibake: no 'a with circumflex' in the text");

my ($row) = grep {$_->{id} eq $id} @{page_of(jobs::view())};
my ($note) = split /\n/, $TEXT, 2;
is($row->{note}, $note, "the list's note is characters too");

# a cut at the length limit: the text is cut as characters, so the page's text is valid
{
    my $long = "\x{20ac}" x 70000;
    my $id2 = start_job('ocr', 'long.png', '', '', 'model', '');
    my $bytes = $long; utf8::encode($bytes);
    $DONE{$id2}->({text => $bytes});
    my $d2 = page_of(jobs::detail($id2));
    is(length($d2->{text}), 65536, "a long text is cut at 65536 characters");
    is($d2->{text}, "\x{20ac}" x 65536, "and the cut is between characters: each one is whole");
}

# a running job's progress and its file name: characters too
{
    my $id3 = start_job('ocr', 'p.png', '', '', 'model', '');
    $jobs::JOB{$id3}{progress} = "reading \x{201c}p\x{201d} \x{2022}";
    my $prog = page_of(jobs::detail($id3))->{progress};
    is($prog, "reading \x{201c}p\x{201d} \x{2022}", "a running job's progress reaches the page as characters");
}

# the OCR block of a job's result: its name, engine and text as characters, the note left out
{
    my $r = tools::ocr_result("caf\x{e9}.png", 'nanonets-ocr2-3b', $TEXT, 'caf\x{e9}.txt', undef);
    my $b = tools::ocr_block('ocr', ai::to_bytes($r));
    is_deeply(page_of($b), {name => "caf\x{e9}.png", engine => 'nanonets-ocr2-3b', text => $TEXT},
        "the OCR block's data: characters once, the note left out");
}

done_testing();
