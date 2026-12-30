#!/usr/bin/perl
# the whole conversation of a session from its archive and its chat: each message once, in order; the compaction marks,
# the taken-out groups (revert, redo, restart) and the device's copy of a chat (archive_replaced)
use strict; use warnings;

use Test::More;
use FindBin;
use JSON::XS ();
use File::Temp ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::UI = 1;
use ai;
use TestAI;
TestAI::setup();

my $J = JSON::XS->new->canonical(1)->utf8;
my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $n = 0;
sub fresh { my $d = "$tmp/s".(++$n); mkdir $d or die "mkdir: $!"; return $d }
sub put {
    my ($file, @msgs) = @_;
    open(my $fh, '>', $file) or die "open $file: $!";
    print {$fh} map {ref $_ ? $J->encode($_)."\n" : "$_\n"} @msgs;
    close($fh) or die "close $file: $!";
}
sub texts { map {$_->{m}{content} // ''} @_ }
sub shown { my @e = @_; join ' ', map {(ref $_->{m}{content} ? '?' : substr($_->{m}{content} // '', 0, 6)).($_->{compacted} ? '*' : '')} @e }
sub msg { my ($role, $content, %x) = @_; return {role => $role, content => $content, %x} }
my $LONG = 'a question that is long enough to count as a real message in the history';
my $BIG  = 'output line 'x200; # more than 600 characters: a tool's output is pruned

# 1. one compaction: the archive's head, then the chat (its note, the tail)
{
    my $d = fresh();
    my @head = (msg(user => $LONG), msg(assistant => 'first answer'));
    ai::archive_messages(compact => \@head, dir => $d);
    put("$d/chat", msg(user => '[Summary of the conversation so far, the older messages were removed to save context]
the summary'), msg(user => 'second question'), msg(assistant => 'second answer'), msg(user => 'third'), msg(assistant => 'third answer'));
    my @e = ai::chat_timeline($d);
    is(scalar @e, 6, "compaction: every message once (the note is not an entry)");
    is_deeply([texts(@e)], [$LONG, 'first answer', 'second question', 'second answer', 'third', 'third answer'], "compaction: in order");
    is_deeply([map {$_->{compacted} ? 1 : 0} @e], [0, 0, 1, 0, 0, 0], "compaction: the message after the note is marked");
    is_deeply([map {$_->{chat_index}} @e[2 .. 5]], [1, 2, 3, 4], "compaction: chat entries have their index in the chat");
    ok(!defined $e[0]{chat_index}, "compaction: an archived message has no chat index");
}

# 2. two compactions: the second archives the first note as well
{
    my $d = fresh();
    ai::archive_messages(compact => [msg(user => $LONG), msg(assistant => 'a1')], dir => $d);
    ai::archive_messages(compact => [msg(user => '[Summary of the conversation so far, x]'), msg(user => 'q2'), msg(assistant => 'a2')], dir => $d);
    put("$d/chat", msg(user => '[Summary of the conversation so far, y]'), msg(user => 'q3'), msg(assistant => 'a3'));
    my @e = ai::chat_timeline($d);
    is_deeply([texts(@e)], [$LONG, 'a1', 'q2', 'a2', 'q3', 'a3'], "two compactions: each message once, in order");
    is_deeply([map {$_->{compacted} ? 1 : 0} @e], [0, 0, 1, 0, 1, 0], "two compactions: both marks");
}

# 3. prune, then compact: each message once, with its full output
{
    my $d = fresh();
    my $tool = msg(tool => $BIG, tool_call_id => 'c1');
    my ($changed, $pruned) = ai::prune_tool_results($tool);
    ok($changed && length($pruned->{content}) < 600, "prune: the copy is short");
    is(ai::message_sig($pruned), ai::message_sig($tool), "prune: the copy has the sig of the original");
    my $calls = msg(assistant => '', tool_calls => [{id => 'c1', type => 'function', function => {name => 'bash', arguments => '{}'}}]);
    my @head = ($tool, $calls); # the originals, archived by the prune
    ai::archive_messages(prune => [msg(user => $LONG), $calls, $tool, msg(assistant => 'a2')], dir => $d);
    my ($c2, $ptool) = ai::prune_tool_results($tool);
    put("$d/chat", msg(user => $LONG), $calls, $ptool, msg(assistant => 'a2'), msg(user => 'q2'), msg(assistant => 'a3'));
    my @e = ai::chat_timeline($d);
    is_deeply([texts(@e)], [$LONG, '', $BIG, 'a2', 'q2', 'a3'], "prune: the output is shown whole, once");
    is(length($e[2]{m}{content}), length($BIG), "prune: the entry has the full output");
    # the next compaction takes the pruned copies out of the chat
    ai::archive_messages(compact => [msg(user => $LONG), $calls, $ptool, msg(assistant => 'a2')], dir => $d);
    put("$d/chat", msg(user => '[Summary of the conversation so far, z]'), msg(user => 'q2'), msg(assistant => 'a3'));
    @e = ai::chat_timeline($d);
    is_deeply([texts(@e)], [$LONG, '', $BIG, 'a2', 'q2', 'a3'], "prune then compact: each message once");
    is(length($e[2]{m}{content}), length($BIG), "prune then compact: still the full output");
    is_deeply([map {$_->{compacted} ? 1 : 0} @e], [0, 0, 0, 0, 1, 0], "prune then compact: the mark after the note");
    is(scalar @head, 2, "prune: the test keeps its originals");
}

# 4. a revert and a restart: their place after the message kept in front of them
{
    my $d = fresh();
    my @kept = (msg(user => 'one'), msg(assistant => 'one answer'), msg(user => 'two'), msg(assistant => 'two answer'));
    my @gone = (msg(user => 'three'), msg(assistant => 'three answer'));
    ai::archive_messages(revert => \@gone, dir => $d, after => ai::message_sig($kept[-1]));
    put("$d/chat", @kept);
    my @e = ai::chat_timeline($d);
    is(scalar @e, 4, "revert: the chat's messages are the entries");
    is(scalar @{$e[3]{gone}}, 1, "revert: the group sits after the message it names");
    is($e[3]{gone}[0]{how}, 'revert', "revert: its how");
    is_deeply([map {$_->{content}} @{$e[3]{gone}[0]{messages}}], ['three', 'three answer'], "revert: its messages in order");
    ok(!@{$e[0]{gone}}, "revert: no other entry has it");

    # a group without a kept message in front is left out (no place to show it)
    my $d2 = fresh();
    ai::archive_messages(revert => [msg(user => 'lost')], dir => $d2);
    put("$d2/chat", msg(user => 'only'));
    my @e2 = ai::chat_timeline($d2);
    is(scalar @e2, 1, "revert: without an after it is left out");
    ok(!@{$e2[0]{gone}}, "revert: nothing shown for it");
}

# 5. two identical short messages are both kept
{
    my $d = fresh();
    ai::archive_messages(prune => [msg(user => 'yes'), msg(assistant => 'ok'), msg(user => 'yes')], dir => $d);
    put("$d/chat", msg(user => 'yes'), msg(assistant => 'ok'), msg(user => 'yes'), msg(assistant => 'ok'));
    my @e = ai::chat_timeline($d);
    is_deeply([texts(@e)], ['yes', 'ok', 'yes', 'ok'], "identical short messages: each copy kept");
    my $c = fresh();
    ai::archive_messages(compact => [msg(user => 'yes'), msg(assistant => 'ok')], dir => $c);
    put("$c/chat", msg(user => '[Summary of the conversation so far, w]'), msg(user => 'yes'), msg(assistant => 'ok2'));
    @e = ai::chat_timeline($c);
    is_deeply([texts(@e)], ['yes', 'ok', 'yes', 'ok2'], "identical short messages: a compacted pair and a kept pair both shown");
}

# 6. the old archive: lines without the archived field
{
    my $d = fresh();
    put("$d/chat.archive", $J->encode(msg(user => $LONG))."\n", $J->encode(msg(assistant => 'old answer'))."\n");
    put("$d/chat", msg(user => 'now'));
    is_deeply([texts(ai::chat_timeline($d))], ['now'], "old lines: left out without a compactions file");

    put("$d/compactions", $J->encode({how => 'summarized 2 older messages', time => 1})."\n");
    is_deeply([texts(ai::chat_timeline($d))], ['now'], "old lines: left out with no note in the chat (a revert took them out)");
    put("$d/chat", msg(user => '[Summary of the conversation so far, w]'), msg(user => 'now'));
    is_deeply([texts(ai::chat_timeline($d))], [$LONG, 'old answer', 'now'], "old lines: one compact-like sequence with a compactions file and a note");
    is_deeply([map {$_->{compacted} ? 1 : 0} ai::chat_timeline($d)], [0, 0, 1], "old lines: the mark is where the note is");
}
{
    my $d = fresh();
    my $tool = msg(tool => $BIG, tool_call_id => 'o1');
    my $calls = msg(assistant => '', tool_calls => [{id => 'o1', type => 'function', function => {name => 'bash', arguments => '{}'}}]);
    put("$d/chat.archive", $J->encode(msg(user => $LONG))."\n", $J->encode($calls)."\n", $J->encode($tool)."\n");
    put("$d/compactions", $J->encode({how => 'old tool output removed from 1 messages'})."\n");
    my ($c, $pt) = ai::prune_tool_results($tool);
    put("$d/chat", msg(user => $LONG), $calls, $pt, msg(user => 'next'));
    my @e = ai::chat_timeline($d);
    is_deeply([texts(@e)], [$LONG, '', $BIG, 'next'], "old lines with pruned output: each once, the full output");
}

# 7. broken lines and missing files
{
    my $d = fresh();
    put("$d/chat.archive", "not json\n", $J->encode({role => 'user', content => 'kept', archived => {how => 'compact', g => 'g1'}}));
    is_deeply([texts(ai::chat_timeline($d))], ['kept'], "a broken archive line is skipped");
    is(scalar(ai::chat_timeline(fresh())), 0, "no files: an empty timeline");
    is(scalar(ai::chat_timeline("$tmp/no-such-dir")), 0, "a missing directory: an empty timeline");
}

# 8. archive_replaced: what the device took out of its chat goes to the archive of this session
{
    my $d = fresh();
    put("$d/chat", msg(system => 'sys'), msg(user => 'u1'), msg(assistant => 'a1'), msg(user => 'u2'), msg(assistant => 'a2'));
    my $new = join '', map {$J->encode($_)."\n"} msg(system => 'sys'), msg(user => '[Summary of the conversation so far, s]'), msg(user => 'u2'), msg(assistant => 'a2');
    is(ai::archive_replaced($d, $new), 2, "replaced, compacted: the two old messages before the kept ones are archived");
    my @lines = map {$J->decode($_)} grep {m/\S/} split /\n/, do { local $/; open(my $fh, '<', "$d/chat.archive") or die; <$fh> };
    is_deeply([map {$_->{archived}{how}} @lines], ['compact', 'compact'], "replaced, compacted: how is compact");
    is_deeply([map {$_->{content}} @lines], ['u1', 'a1'], "replaced, compacted: in order");

    my $p = fresh();
    my $big = msg(tool => $BIG, tool_call_id => 'r1');
    put("$p/chat", msg(user => $LONG), $big);
    my ($c, $pt) = ai::prune_tool_results($big);
    my $pnew = join '', map {$J->encode($_)."\n"} msg(user => $LONG), $pt;
    is(ai::archive_replaced($p, $pnew), 2, "replaced, pruned: the old messages up to the pruned one are archived");
    my $pa = do { local $/; open(my $fh, '<', "$p/chat.archive") or die; <$fh> };
    like($pa, qr/"how":"prune"/, "replaced, pruned: how is prune");

    # text that is not ASCII: the chat file and the device's copy are both UTF-8 bytes
    my $n = fresh();
    my @n = (msg(user => "caf\x{e9} \x{4e2d}"), msg(assistant => "\x{2713} r\x{e9}ponse"), msg(user => "d\x{e9}j\x{e0} vu"));
    put("$n/chat", @n);
    my $nnew = join '', map {$J->encode($_)."\n"} msg(user => "[Summary of the conversation so far, \x{e9}]"), $n[2];
    is(ai::archive_replaced($n, $nnew), 2, "replaced, not ASCII: the two old messages are archived");
    is((ai::chat_timeline($n))[0]{m}{content}, "caf\x{e9} \x{4e2d}", "replaced, not ASCII: the text is whole");

    my $u = fresh();
    my $old = join '', map {$J->encode($_)."\n"} msg(user => 'a'), msg(assistant => 'b');
    put("$u/chat", $old);
    is(ai::archive_replaced($u, $old), 0, "replaced, unchanged: nothing archived");
    is(ai::archive_replaced($u, $old.$J->encode(msg(user => 'c'))."\n"), 0, "replaced, appended: nothing archived");
    ok(!-e "$u/chat.archive", "replaced, unchanged: no archive file");
}

done_testing();
