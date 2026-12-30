#!/usr/bin/perl
# the history of a session on the page, by pages: the start of the chat comes from the archive too, every item once and in
# order, the indexes stay right while a compaction happens between two requests, the checks of the route, and the
# taken-out groups (GET only, after their item)
use strict; use warnings;

use Test::More;
use FindBin;
use JSON::XS ();
use Socket ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::UI = 1;
use ai;
use ui;
use TestAI;
TestAI::setup();

my $J = JSON::XS->new->canonical(1)->utf8;
sub put {
    my ($file, @msgs) = @_;
    open(my $fh, '>', $file) or die "open $file: $!";
    print {$fh} map {$J->encode($_)."\n"} @msgs;
    close($fh) or die "close $file: $!";
}

# a GET on the route, as a client: the status and the body
sub get {
    my ($acct, $q) = @_;
    socketpair(my $a, my $b, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0) or die "socketpair: $!";
    my $cn = {fh => $a, out => ''};
    ui::_history($cn, $acct, $q);
    my $raw = do { local $/; <$b> } // '';
    close($b);
    my ($code) = $raw =~ m{\AHTTP/1\.1 (\d{3})};
    my ($body) = $raw =~ m{\r\n\r\n(.*)\z}s;
    return ($code, $body);
}

# 240 exchanges: the first 30 are in the archive (a compaction took them out); the chat has a note in front
my $name = 'history-route-test';
mkdir "$ai::SESSIONS_DIR/$name" or die "mkdir: $!";
my $cwd = "$ai::ROOT/acme/alpha";
open(my $cw, '>', "$ai::SESSIONS_DIR/$name/cwd") or die $!; print {$cw} "$cwd\n"; close $cw;
my @all;
for my $i (1 .. 240) {
    push @all, {role => 'user', content => "question $i"}, {role => 'assistant', content => "answer $i"};
}
ai::archive_messages(compact => [@all[0 .. 59]], dir => "$ai::SESSIONS_DIR/$name");
put("$ai::SESSIONS_DIR/$name/chat", {role => 'user', content => "[Summary of the conversation so far, a]\nthe summary"}, @all[60 .. $#all]);
# the thinking of an archived answer (answer 5, in the archive): matched by its key, there is no index for it
{
    open(my $mf, '>>', ai::meta_file("$ai::SESSIONS_DIR/$name")) or die $!;
    print {$mf} $J->encode({i => 0, k => ai::_answer_key('answer 5'), thinking => 'pondered five', usage => ''})."\n";
    close $mf;
}

my $ev = ui::_history_data($name);
is($ev->{before}, 280, "the event: the newest 200 of the 480 items the archive and the chat give");
ok(${$ev->{more}}, "the event: more (older items)");
my @got = map {$_->{text}} @{$ev->{messages}};
is($got[0], 'question 141', "the event: starts at item 280 (the 141st exchange)");
is($got[-1], 'answer 240', "the event: ends at the newest");

# page up: every item once, in order, from the newest back to the start
my ($before, $guard) = ($ev->{before}, 0);
my @texts = map {$_->{text}} @{$ev->{messages}};
while ($before > 0 and $guard++ < 10) {
    my ($code, $body) = get(undef, "session=$name&before=$before");
    is($code, 200, "page before $before: 200");
    my $p = $J->decode($body);
    is($p->{before}, ($before > 200 ? $before - 200 : 0), "page before $before: its first item");
    unshift @texts, map {$_->{text}} @{$p->{messages}};
    $before = $p->{before};
    ok($before == 0 ? !${$p->{more}} : ${$p->{more}}, "page before $before: more is right");
}
my $expect = [map {("question $_", "answer $_")} 1 .. 240];
is_deeply(\@texts, $expect, "every item once, in order, from the start to the end");

# the thinking of an answer that is in the archive comes back with it (matched by its key)
{
    my $p = $J->decode((get(undef, "session=$name&before=10"))[1]);
    my ($a5) = grep {($_->{text} // "") eq "answer 5"} @{$p->{messages}};
    is($a5 && $a5->{thinking}, "pondered five", "an archived answer: its thinking is there");
}

# a compaction between two requests: the indexes of the items stay the same
{
    my $pre  = $J->decode((get(undef, "session=$name&before=280"))[1]); # the items 80 .. 279
    my @chat_now = ai::load_messages("$ai::SESSIONS_DIR/$name/chat");
    ai::archive_messages(compact => [@chat_now[1 .. 40]], dir => "$ai::SESSIONS_DIR/$name"); # 20 exchanges move to the archive
    put("$ai::SESSIONS_DIR/$name/chat", {role => 'user', content => "[Summary of the conversation so far, b]\nmore summary"}, @chat_now[41 .. $#chat_now]);
    my $post = $J->decode((get(undef, "session=$name&before=280"))[1]);
    is($post->{before}, 80, "after a compaction: the same page starts at the same item");
    is_deeply([map {$_->{text}} @{$post->{messages}}], [map {$_->{text}} @{$pre->{messages}}], "after a compaction: the same items");
}

# the route's checks
{
    my ($c, $b) = get(undef, "session=$name&before=abc");
    is($c, 400, "a before that is not a number: 400");
    ($c) = get(undef, "session=../x&before=3");
    is($c, 400, "a bad session name: 400");
    ($c) = get(undef, "session=$name");
    is($c, 400, "no before: 400");
    ($c) = get(undef, "session=no-such-session-here&before=3");
    is($c, 404, "a session that is not there: 404");
    ($c) = get('other', "session=$name&before=3");
    is($c, 404, "another account's session: 404");
    ($c, $b) = get('acme', "session=$name&before=3");
    is($c, 200, "the session's account: 200");
    my ($c3, $b3) = get(undef, "session=$name&before=99999");
    is($J->decode($b3)->{before}, 280, "a before above the count is the count");
    my ($c4, $b4) = get(undef, "session=$name&before=0");
    my $z = $J->decode($b4);
    is_deeply([$z->{messages}, $z->{more}, $z->{before}], [[], \0, 0], "before 0: an empty page, no more");
}

# the limit of the bytes: big items are sent up to HISTORY_BYTES, and at least one
{
    my $big = 'x' x 60000;
    my $bn = 'history-route-big';
    mkdir "$ai::SESSIONS_DIR/$bn" or die $!;
    put("$ai::SESSIONS_DIR/$bn/chat", map {{role => 'user', content => "$_ $big"}} 1 .. 10);
    my $d = ui::_history_data($bn);
    ok(@{$d->{messages}} >= 1 && @{$d->{messages}} < 10, "the bytes: some of the big items, not all");
    is($d->{before}, 10 - @{$d->{messages}}, "the bytes: before is the first item sent");
    ok(length($J->encode($d->{messages})) <= $ui::HISTORY_BYTES + 70000, "the bytes: the slice is about HISTORY_BYTES");
}

# the taken-out groups come with the page, after their item; the event leaves them out
{
    my $g = 'history-route-gone';
    mkdir "$ai::SESSIONS_DIR/$g" or die $!;
    open(my $gc, '>', "$ai::SESSIONS_DIR/$g/cwd") or die $!; print {$gc} "$cwd\n"; close $gc;
    my @kept = ({role => 'user', content => 'one'}, {role => 'assistant', content => 'one answer'});
    my @gone = ({role => 'user', content => 'two'}, {role => 'assistant', content => 'two answer'});
    ai::archive_messages(revert => \@gone, dir => "$ai::SESSIONS_DIR/$g", after => ai::message_sig($kept[-1]));
    put("$ai::SESSIONS_DIR/$g/chat", @kept);
    my ($c, $b) = get(undef, "session=$g&before=2");
    my $p = $J->decode($b);
    is(scalar @{$p->{messages}}, 3, "gone: two items and the group");
    is($p->{messages}[2]{role}, 'gone', "gone: the group follows its item");
    is($p->{messages}[2]{how}, 'revert', "gone: its how");
    is_deeply([map {$_->{text}} @{$p->{messages}[2]{messages}}], ['two', 'two answer'], "gone: its messages");
    my $e = ui::_history_data($g);
    is(scalar @{$e->{messages}}, 2, "gone: the event has no taken-out groups");
}

done_testing();
