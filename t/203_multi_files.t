#!/usr/bin/perl
# a call (and a job) can offer more than one file on the page: the one its tool names (offered_file), and every
# "[aicli file] NAME" line of its result, for any tool. Each is checked: in the project, a file that is there, no
# `..` out of it, each once, in order. Each gets its file event live, the history lists them all, and a job keeps
# them all (its record's `files`, `file` the first), in its list row and its detail with their sizes. The model gets
# the lines in its result; the page shows the result without them.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use JSON::XS ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::UI = 1;
use ai;
use ui;
use TestAI;

my $J = JSON::XS->new->canonical(1)->utf8;

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
sub calls_reply {
    my ($name, $id, $args) = @_;
    return [sse({choices => [{delta => {tool_calls => [{index => 0, id => $id, function => {name => $name, arguments => $args}}]}}]},
        {choices => [{delta => {}, finish_reason => 'tool_calls'}]})];
}
sub text_reply {
    my ($text) = @_;
    return [sse({choices => [{delta => {content => $text}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})];
}
sub spew { my ($f, $d) = @_; open(my $h, '>:raw', $f) or die "$f: $!"; print {$h} $d; close $h; return }

TestAI::setup(AI_TOOL_CALLS => 'native', AI_TOOL_DISPLAY => 'brief');
my $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
my $out = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1); # a place out of the project
$ai::WORKSPACE = $ws;
$ai::ROOT = $ws;
chdir($ws);
mkdir "$ws/sub";
spew("$ws/a.png", "A" x 10);
spew("$ws/sub/b.wav", "B" x 20);
spew("$out/secret.png", "S");
(my $rel_out = "$out/secret.png") =~ s{\A/}{};

my $LIST = join('', map {"\n[aicli file] $_"} 'a.png', 'sub/b.wav', 'a.png', 'missing.png', "../".("../" x 10)."$rel_out",
    "$out/secret.png", 'sub/../a.png', 'sub');

# 1. offered_files itself
{
    is_deeply([tools::offered_files('perl', ['x'], $ws, "done$LIST")], ['a.png', 'sub/b.wav'],
        "every listed file, in order, each once; missing, out of the project, `..` out, a folder: not offered");
    is_deeply([tools::offered_files('write', ['sub/b.wav', 'x'], $ws, "[OK] wrote sub/b.wav$LIST")], ['sub/b.wav', 'a.png'],
        "the tool's own file first, then the listed ones, no duplicate");
    is_deeply([tools::offered_files('perl', ['x'], '', "done$LIST")], [], "no workspace: nothing");
    is_deeply([tools::offered_files('perl', ['x'], $ws, "done")], [], "a result that names no file: nothing");
    is(tools::without_result_files("done$LIST"), "done", "the display drops the lines");
}

# 2. a perl call whose output names two files: two file events, the model gets the lines, the page not
my @EV;
{
    my $code = 'print "made them\n[aicli file] a.png\n[aicli file] sub/b.wav\n[aicli file] a.png\n[aicli file] missing.png\n[aicli file] ../x.png\n"';
    TestAI::mock_http(calls_reply('perl', 'call_1', $J->encode({code => $code})), text_reply('done'));
    local $ai::EVENT_SINK = sub { push @EV, [@_] };
    TestAI::capture {ai::chat_completion("make two")};
    my @files = map {$_->[1]} grep {$_->[0] eq 'file'} @EV;
    is_deeply([map {$_->{path}} @files], ['a.png', 'sub/b.wav'], "two file events, each once, the bad names left out");
    ok(length($files[1]{v} // '') > 0, "with a version");
    like($TestAI::REQUESTS[1]{data} // '', qr/\[aicli file\] sub\/b\.wav/, "the model's result has the lines");
    my @shown = grep {$_->[0] eq 'result'} @EV;
    ok(@shown && $shown[0][1]{text} !~ /\[aicli file\]/, "the page's result has none");
}

# 3. the history of the call lists both
{
    my @tools = grep {$_->{role} eq 'tool'} @{ui::_history_data('test')->{messages}};
    my @with = grep {$_->{files}} @tools;
    is(scalar(@with), 1, "the history: the call has files");
    is_deeply([map {$_->{path}} @{$with[0]{files}}], ['a.png', 'sub/b.wav'], "both of them, in order");
}

# 4. a job whose result names two files: its record, its row, its detail, the history file, the start call's history
{
    my @PENDING;
    my $job = bless({start => sub { push @PENDING, $_[0] }, finish => sub { return $_[0] }}, 'tools::job');
    my @E2;
    local $ai::EVENT_SINK = sub { push @E2, [@_] };
    my $rec = jobs::start('generate_image', $job, args => ['two', 'a.png']);
    (pop @PENDING)->("wrote a.png: 10 bytes\n[aicli file] sub/b.wav\n[aicli file] a.png\n[aicli file] missing.png");
    is($rec->{state}, 'done', "the job is done");
    is($rec->{file}, 'a.png', "its file is the first");
    is_deeply($rec->{files}, ['a.png', 'sub/b.wav'], "its files are both");
    is_deeply([map {$_->[1]{path}} grep {$_->[0] eq 'file'} @E2], ['a.png', 'sub/b.wav'], "a file event each");
    my ($row) = grep {$_->{id} eq $rec->{id}} @{jobs::view()};
    is_deeply($row->{files}, ['a.png', 'sub/b.wav'], "the list's row has both");
    is($row->{file}, 'a.png', "and its file");
    my $d = jobs::detail($rec->{id});
    is_deeply($d->{files}, [{path => 'a.png', size => 10}, {path => 'sub/b.wav', size => 20}], "the detail: both, with their sizes");
    is($d->{file_size}, 10, "and the first's size as before");
    is_deeply(jobs::files_in($ai::AI_SESSION_DIR)->{$rec->{id}}, ['a.png', 'sub/b.wav'], "the history file keeps both");

    # the page's history: the call that started the job has the job's files
    my $chat = "$ai::AI_SESSION_DIR/chat";
    open(my $h, '>>', $chat) or die $!;
    print {$h} $J->encode($_)."\n" for (
        {role => 'user', content => 'a job'},
        {role => 'assistant', content => '', tool_calls => [{id => 'jc', type => 'function',
            function => {name => 'generate_image', arguments => $J->encode({prompt => 'two', output => 'a.png'})}}]},
        {role => 'tool', tool_call_id => 'jc', content => "job $rec->{id} started (generate_image): its result comes into the chat when it is done\n"});
    close $h;
    my @tools = grep {$_->{role} eq 'tool'} @{ui::_history_data('test')->{messages}};
    is_deeply([map {$_->{path}} @{$tools[-1]{files}}], ['a.png', 'sub/b.wav'], "the job's start call has both files");
}

# 5. a record kept before a job had more than one file: its file is its files
{
    my $dir = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    spew("$dir/jobs", $J->encode({id => 'J9', tool => 'generate_image', state => 'done', file => 'a.png'})."\n");
    is_deeply(jobs::files_in($dir), {J9 => ['a.png']}, "an old record: its one file");
    is_deeply([jobs::files_of({file => 'x.png'})], ['x.png'], "files_of an old record");
    is_deeply([jobs::files_of({})], [], "a record with none");
}

done_testing();
