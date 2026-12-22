#!/usr/bin/perl
# read_document: a document's text. Word .docx, OpenDocument, PowerPoint .pptx and Excel .xlsx are read in Perl (built here
# with IO::Compress::Zip); a Word 97 .doc and RTF go to catdoc (a stand-in on the PATH here: its arguments are checked), a PDF
# to pdftotext (the real one, when it is installed); plain text as it is. The answer is cut past AI_DOCUMENT_MAX; output
# writes the whole text. translate's file option uses the same reader.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use IO::Compress::Zip qw(zip $ZipError);
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

TestAI::setup(AI_TOOL_CALLS => 'native', AI_PROVIDER => 'openai');
$ai::WORKSPACE = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
chdir($ai::WORKSPACE) or die "chdir: $!";

my $call = sub { my @a = @_; my $r = eval { tools::read_document_7a3e(\@a) }; return defined $r ? $r : "ERROR: $@" };

# a zip of these members
sub make_zip {
    my ($file, %members) = @_;
    my $first = 1;
    for my $name (sort keys %members) {
        zip(\$members{$name} => $file, Name => $name, ($first ? () : (Append => 1)))
            or die "zip $file: $ZipError";
        $first = 0;
    }
    return;
}

# 1. Word .docx: paragraphs as lines, tabs, breaks, entities; field codes and deleted text left out
make_zip('letter.docx',
    '[Content_Types].xml' => '<Types/>',
    'word/document.xml' => '<w:document><w:body>'
        .'<w:p><w:r><w:t>Dear Anna,</w:t></w:r></w:p>'
        .'<w:p><w:r><w:t xml:space="preserve">Tom &amp; I </w:t></w:r><w:r><w:t>arrive at 9&#160;am.</w:t></w:r></w:p>'
        .'<w:p><w:r><w:t>Name</w:t></w:r><w:r><w:tab/><w:t>Caf&#xE9;</w:t></w:r><w:r><w:br/><w:t>next line</w:t></w:r></w:p>'
        .'<w:p><w:r><w:instrText>PAGE</w:instrText></w:r><w:r><w:delText>gone</w:delText></w:r><w:r><w:t>Bye</w:t></w:r></w:p>'
        .'</w:body></w:document>');
my $r = $call->('letter.docx');
is($r, "Dear Anna,\nTom & I arrive at 9\xC2\xA0am.\nName\tCaf\xC3\xA9\nnext line\nBye\n", 'a .docx as lines, UTF-8');

# 2. OpenDocument text and spreadsheet
make_zip('notes.odt', 'mimetype' => 'application/vnd.oasis.opendocument.text',
    'content.xml' => '<office:document-content><office:body><office:text>'
        .'<text:h>Title</text:h><text:p>a<text:s text:c="3"/>b<text:tab/>c<text:line-break/>d</text:p>'
        .'</office:text></office:body></office:document-content>');
is($call->('notes.odt'), "Title\na   b\tc\nd\n", 'an .odt');
make_zip('sums.ods', 'mimetype' => 'application/vnd.oasis.opendocument.spreadsheet',
    'content.xml' => '<table:table><table:table-row><table:table-cell><text:p>x</text:p></table:table-cell>'
        .'<table:table-cell><text:p>1</text:p></table:table-cell></table:table-row></table:table>');
is($call->('sums.ods'), "x\t1\n", 'an .ods row as tab-separated cells');

# 3. PowerPoint: the slides in their order (slide10 after slide2)
make_zip('talk.pptx',
    'ppt/slides/slide1.xml' => '<p:sld><a:p><a:r><a:t>Hello</a:t></a:r></a:p></p:sld>',
    'ppt/slides/slide2.xml' => '<p:sld><a:p><a:r><a:t>Two</a:t></a:r><a:br/><a:r><a:t>lines</a:t></a:r></a:p></p:sld>',
    'ppt/slides/slide10.xml' => '<p:sld><a:p><a:r><a:t>Ten</a:t></a:r></a:p></p:sld>');
is($call->('talk.pptx'), "--- slide 1 ---\nHello\n\n--- slide 2 ---\nTwo\nlines\n\n--- slide 3 ---\nTen\n", 'a .pptx, slides in order');

# 4. Excel: shared and inline strings, numbers
make_zip('book.xlsx',
    'xl/sharedStrings.xml' => '<sst><si><t>Item</t></si><si><r><t>Pri</t></r><r><t>ce</t></r></si></sst>',
    'xl/worksheets/sheet1.xml' => '<worksheet><sheetData>'
        .'<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>'
        .'<row r="2"><c r="A2" t="inlineStr"><is><t>Tea</t></is></c><c r="B2"><v>2.5</v></c></row>'
        .'</sheetData></worksheet>');
is($call->('book.xlsx'), "--- sheet 1 ---\nItem\tPrice\nTea\t2.5\n", 'an .xlsx');

# 5. a .doc and RTF go to catdoc, with UTF-8 output; a missing program names its package
{
    my $bin = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    open(my $fh, '>', "$bin/catdoc") or die $!;
    print {$fh} "#!/bin/sh\necho \"catdoc \$*\"\n";
    close($fh) or die $!;
    chmod(0755, "$bin/catdoc") or die $!;
    open($fh, '>:raw', 'old.doc') or die $!; print {$fh} "\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1".("\0" x 64); close($fh) or die $!;
    open($fh, '>', 'memo.rtf') or die $!; print {$fh} "{\\rtf1 hello}"; close($fh) or die $!;
    local $::ORIG_ENV{PATH} = '/nonexistent';
    like($call->('old.doc'), qr/catdoc is not installed \(the catdoc package\)/, 'no catdoc: says which package');
    $::ORIG_ENV{PATH} = $bin;
    like($call->('old.doc'), qr/\Acatdoc -d utf-8 -w \S*old\.doc$/, 'a .doc read by catdoc');
    like($call->('memo.rtf'), qr/\Acatdoc -d utf-8 -w \S*memo\.rtf$/, 'RTF read by catdoc');
}

# 6. a PDF with a text layer, by pdftotext
SKIP: {
    skip 'no pdftotext here', 1 unless tools::_program('pdftotext');
    my @obj = ('<< /Type /Catalog /Pages 2 0 R >>', '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>',
        undef, '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>');
    my $stream = "BT /F1 18 Tf 20 50 Td (Gate closes at noon) Tj ET";
    $obj[3] = "<< /Length ".length($stream)." >>\nstream\n$stream\nendstream";
    my $pdf = "%PDF-1.4\n";
    my @off;
    for my $i (0 .. $#obj) { push @off, length $pdf; $pdf .= ($i + 1)." 0 obj\n$obj[$i]\nendobj\n" }
    my $xref = length $pdf;
    $pdf .= "xref\n0 ".(@obj + 1)."\n0000000000 65535 f \n".join('', map {sprintf "%010d 00000 n \n", $_} @off);
    $pdf .= "trailer\n<< /Size ".(@obj + 1)." /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n";
    open(my $fh, '>:raw', 'gate.pdf') or die $!; print {$fh} $pdf; close($fh) or die $!;
    like($call->('gate.pdf'), qr/Gate closes at noon/, 'a PDF by pdftotext');
}

# 7. plain text as it is; a binary that is no document, a zip that is none, no file
{
    open(my $fh, '>', 'plain.txt') or die $!; print {$fh} "just text\n"; close($fh) or die $!;
    is($call->('plain.txt'), "just text\n", 'plain text');
    open($fh, '>:raw', 'blob.bin') or die $!; print {$fh} "\x01\x02\x00\xff\xfe"; close($fh) or die $!;
    like($call->('blob.bin'), qr/not a document read_document knows/, 'a binary refused');
    make_zip('other.zip', 'a.txt' => 'x');
    like($call->('other.zip'), qr/a zip, but not a Word, OpenDocument, PowerPoint or Excel document/, 'another zip');
    like($call->('nothere.docx'), qr/not a file/, 'no such file');
    like($call->(''), qr/no document is given/, 'no path');
}

# 8. a long text cut, with the length said; output writes all of it and offers nothing cut
{
    local $::ORIG_ENV{AI_DOCUMENT_MAX} = 20;
    open(my $fh, '>', 'long.txt') or die $!; print {$fh} 'x' x 100; close($fh) or die $!;
    like($call->('long.txt'), qr/\Ax{20}\n\[cut: the document has 100 characters, the first 20 .*output file/, 'cut, with the length');
    like($call->('letter.docx', 'letter.txt'), qr/\A\[OK\] the text of letter\.docx \(\d+ characters\) written to letter\.txt\z/,
         'output: written');
    is(do { local $/; open(my $in, '<', 'letter.txt') or die $!; <$in> }, $r, 'the whole text in the file');
}

# 9. the read tool gives a document's text too, and plain files as they are
like(tools::read_c5a3(['letter.docx']), qr/\A\[the text of the document, as read_document reads it\]\nDear Anna,/, 'read: a .docx as text');
is(tools::read_c5a3(['plain.txt']), "just text\n", 'read: plain text as it is');
is(tools::read_c5a3(['other.zip']), do { local $/; open(my $in, '<:raw', 'other.zip') or die $!; <$in> }, 'read: another zip as it is');

# 10. offered to the chat
ok(tools::available('read_document'), 'read_document is offered');

done_testing();
