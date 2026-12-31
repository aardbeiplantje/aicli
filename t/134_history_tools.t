#!/usr/bin/perl
# the history of a session on the page: the tool calls of the chat come back with their results,
# as the live page showed them (a tool line, then its result), in their place between what was
# said; a call without a result yet has no result line
use strict; use warnings;

use Test::More;
use FindBin;
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::UI = 1;
use ai;
use ui;
use TestAI;
TestAI::setup();

my $J = JSON::XS->new->canonical(1)->utf8;
my $name = 'history-tools-test';
mkdir "$ai::SESSIONS_DIR/$name" or die "mkdir: $!";
open(my $fh, '>', "$ai::SESSIONS_DIR/$name/chat") or die $!;
print {$fh} map {$J->encode($_)."\n"} (
    {role => 'user', content => 'show the greeting'},
    {role => 'assistant', content => '', tool_calls => [{id => 'call_1', type => 'function',
        function => {name => 'bash', arguments => $J->encode({code => "echo hi"})}}]},
    {role => 'tool', tool_call_id => 'call_1', content => "hi\n"},
    {role => 'assistant', content => 'It says hi.'},
    {role => 'assistant', content => '', tool_calls => [{id => 'call_2', type => 'function',
        function => {name => 'bash', arguments => $J->encode({code => "sleep 1"})}}]},
);
close $fh;

my $h = ui::_history_data($name);
my @m = @{$h->{messages}};
is_deeply([map {$_->{role}} @m], ['user', 'tool', 'assistant', 'tool'],
    "what was said, the call with its result, the answer, and a call still without its result, in order");
is($m[0]{text}, 'show the greeting', "what the user said");
like($m[1]{text}, qr/bash echo hi/, "the call's line: its name and its first argument line, as the live line");
is($m[1]{result}, "  output: 1 line, 3 bytes", "and its result's line, as the live one is (t/157_tool_output.t)");
is($m[1]{result_full}, "hi\n", "with the whole output, for a click");
is($m[2]{text}, 'It says hi.', "the answer after it");
like($m[3]{text}, qr/bash sleep 1/, "a call that has not answered yet");
ok(!exists $m[3]{result}, "and it has no result line");
ok(!${$h->{more}}, "not cut");

# the whole call, for the page's tool line when it is opened: the name, then each argument in full,
# a value's further lines indented under it
is($m[1]{full}, "BASH\n  code: echo hi", "the whole call of a bash call: its name and its argument");
{
    my $name2 = 'history-full-test';
    mkdir "$ai::SESSIONS_DIR/$name2" or die "mkdir: $!";
    open(my $fh2, '>', "$ai::SESSIONS_DIR/$name2/chat") or die $!;
    print {$fh2} map {$J->encode($_)."\n"} (
        {role => 'assistant', content => '', tool_calls => [{id => 'call_w', type => 'function',
            function => {name => 'write', arguments => $J->encode({path => 'notes.txt', content => "one\ntwo"})}}]},
        {role => 'tool', tool_call_id => 'call_w', content => "[OK] wrote notes.txt\n"},
    );
    close $fh2;
    my ($w) = grep {$_->{role} eq 'tool'} @{ui::_history_data($name2)->{messages}};
    is($w->{full}, "WRITE\n  path: notes.txt\n  content: one\n    two",
        "a value over several lines: its further lines are indented under it");
}

# an id may come again in a later answer: each call gets the result of its own answer
{
    my $name3 = 'history-ids-test';
    mkdir "$ai::SESSIONS_DIR/$name3" or die "mkdir: $!";
    open(my $fh3, '>', "$ai::SESSIONS_DIR/$name3/chat") or die $!;
    print {$fh3} map {$J->encode($_)."\n"} (
        {role => 'assistant', content => '', tool_calls => [{id => 'call_0', type => 'function',
            function => {name => 'bash', arguments => $J->encode({code => 'echo first'})}}]},
        {role => 'tool', tool_call_id => 'call_0', content => "first\n"},
        {role => 'assistant', content => '', tool_calls => [{id => 'call_0', type => 'function',
            function => {name => 'bash', arguments => $J->encode({code => 'echo second'})}}]},
        {role => 'tool', tool_call_id => 'call_0', content => "second\n"},
    );
    close $fh3;
    my @t = grep {$_->{role} eq 'tool'} @{ui::_history_data($name3)->{messages}};
    is($t[0]{result_full}, "first\n", "a call gets the result of its own answer, though a later answer has the same id");
    is($t[1]{result_full}, "second\n", "and the later call gets its own result");
}

# an OCR read on the page: its text is a block of its own, once, in the history. A job's text is its message in the chat
# ("[job J1 (ocr): done]" and the result: a block, not a message of the user); tesseract's is in its tool's result, after the
# call's result. The note for the model and the file line are not in the block.
{
    my $name4 = 'history-ocr-test';
    mkdir "$ai::SESSIONS_DIR/$name4" or die "mkdir: $!";
    my $note = "(The user sees this whole text in the chat already, and it is saved as scan.txt. Do not write it out again: say in a sentence that it is read, or answer what the user asked about it.)";
    my $job_text = "text of scan.png (nanonets-ocr2-3b):\nHello OCR\nsecond line\n[aicli file] scan.txt\n$note";
    my $tess_text = "text of photo.png (eng):\nTesseract line\n[aicli file] photo.txt\n(The user sees this whole text in the chat already, and it is saved as photo.txt. Do not write it out again: say in a sentence that it is read, or answer what the user asked about it.)";
    open(my $fh4, '>', "$ai::SESSIONS_DIR/$name4/chat") or die $!;
    print {$fh4} map {$J->encode($_)."\n"} (
        {role => 'user', content => 'read the scan'},
        {role => 'assistant', content => '', tool_calls => [{id => 'call_j', type => 'function',
            function => {name => 'ocr', arguments => $J->encode({input => 'scan.png', engine => 'model'})}}]},
        {role => 'tool', tool_call_id => 'call_j', content => "job J1 started (ocr): reading scan.png"},
        {role => 'user', content => "[job J1 (ocr): done]\n$job_text"},
        {role => 'assistant', content => 'The scan is read.'},
        {role => 'assistant', content => '', tool_calls => [{id => 'call_t', type => 'function',
            function => {name => 'ocr', arguments => $J->encode({input => 'photo.png', engine => 'tesseract'})}}]},
        {role => 'tool', tool_call_id => 'call_t', content => $tess_text},
    );
    close $fh4;
    my @all = @{ui::_history_data($name4)->{messages}};
    my @blocks = grep {$_->{role} eq 'ocr' or $_->{ocr}} @all;
    is(scalar(@blocks), 2, "two OCR blocks in the history: the job's and tesseract's, each once");
    my ($job) = grep {$_->{role} eq 'ocr'} @all;
    is($job->{name}, 'scan.png', "the job's block: the picture's name");
    is($job->{engine}, 'nanonets-ocr2-3b', "and its engine");
    is($job->{text}, "Hello OCR\nsecond line", "and its text, without the file line and the note");
    ok(!grep({$_->{role} eq 'user' and ($_->{text} // '') =~ m/\[job J1/} @all), "the job's message is not a message of the user");
    my ($tool) = (grep {$_->{role} eq 'tool'} @all)[-1]; # the last tool item: tesseract's call (the job's start is the one before)
    is($tool->{ocr}{text}, "Tesseract line", "tesseract's block is on its tool's item, with the text only");
    is($tool->{ocr}{engine}, 'eng', "and its engine");
    is_deeply([map {$_->{path}} @{$tool->{files} || []}], [], "no file is listed for a file that is not there (photo.txt)");
    unlike(join("\n", map {$_->{text} // ''} @all), qr/The user sees this whole text/, "the note for the model is in no item of the page");
}

done_testing();
