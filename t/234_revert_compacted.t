#!/usr/bin/perl
# a revert and a redo when the last question of the user was compacted away: the compaction is taken back first
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::UI = 1;
use ai;
use ui;
use TestAI;

my $tmp = TestAI::setup();
my $J = JSON::XS->new->canonical(1)->utf8;
my $dir = $ai::AI_SESSION_DIR;
my $sys = {role => 'system', content => 's'};
my @events;
{ no warnings 'redefine'; *ui::publish = sub { push @events, [@_] }; }

sub q_ { return {role => 'user', content => $_[0]} }
sub a_ { return {role => 'assistant', content => $_[0]} }
sub ctx_note { return {role => 'user', content => "[Summary of the conversation so far, the older messages were removed to save context]\n$_[0]"} }
sub shown { return join(' ', map {($_->{compacted} ? '|' : '').$_->{text}} @{ui::_history_data($ai::AI_SESSION)->{messages}}) }
sub chat { return join(' ', map {ai::is_context_note($_) ? 'NOTE' : $_->{content}} ai::load_messages()) }
sub fresh { unlink(map {"$dir/$_"} qw(chat.archive compactions first_request)); @events = (); ai::write_messages($sys, @_); return }
sub put { my ($f, @l) = @_; open(my $fh, '>>', "$dir/$f") or die $!; print {$fh} $J->encode($_)."\n" for @l; close($fh) or die $!; return }

# the question is behind the note, its answer went on after it
fresh(ctx_note('x'), a_('a2-end'));
ai::archive_messages(compact => [q_('q1'), a_('a1'), q_("q2 \x{e9}"), a_('a2')]);
is(shown(), "q1 a1 q2 \x{e9} a2 |a2-end", 'the page shows the whole conversation');
ui::_rewind(1);
is(chat(), 's q1 a1', "a revert takes the whole last exchange out, and the chat has the earlier one again");
is(shown(), 'q1 a1', 'and the page shows that');
is($events[-1][0], 'history', 'the page is told');
ui::_rewind(1);
is(shown(), '', 'the next revert goes on');
ui::_rewind(1);
is($events[-1][0], 'failed', 'nothing left: it is said');
like($events[-1][1]{text}, qr/nothing to revert/, 'with the reason');

# more than one exchange, over the note
fresh(ctx_note('x'), q_('q3'), a_('a3'));
ai::archive_messages(compact => [q_('q1'), a_('a1'), q_('q2'), a_('a2')]);
ui::_rewind(1);
is(shown(), 'q1 a1 q2 a2', 'the exchange after the note goes, the compaction stays');
like(chat(), qr/NOTE/, 'the note is in the chat');
ui::_rewind(1);
is(shown(), 'q1 a1', 'the next one is behind the note');

# two compactions: the second is taken back, the first stays
fresh(ctx_note('two'), a_('end'));
ai::archive_messages(compact => [q_('q1'), a_('a1')]);
ai::archive_messages(compact => [ctx_note('one'), q_('q2'), a_('a2'), q_('q3')]);
ui::_rewind(1);
is(chat(), 's NOTE q2 a2', 'two compactions: the first one stands');
is(shown(), 'q1 a1 |q2 a2', 'and the page shows everything once');

# pruned after the compaction: the full output is back, once
my $big = {role => 'tool', tool_call_id => 'c1', content => 'x' x 2000};
my $call = {role => 'assistant', content => 'call', tool_calls => [{id => 'c1', type => 'function', function => {name => 'bash', arguments => '{}'}}]};
my (undef, $small) = ai::prune_tool_results($big);
fresh(ctx_note('x'), $call, $small, a_('end'));
ai::archive_messages(compact => [q_('q1'), a_('a1'), q_('q2')]);
ai::archive_messages(prune => [$call, $big]);
is(ai::undo_compaction(), 1, 'a compaction with a prune after it is taken back');
is(scalar(grep {($_->{content} // '') eq $big->{content}} ai::load_messages()), 1, 'the full output is in the chat');
is(-s "$dir/chat.archive", 0, 'and nothing of it is in the archive twice');
ok(!grep({exists $_->{archived}} ai::load_messages()), 'no mark of the archive gets into the chat');

# an archive of before: no marks, a count in the record; a revert came after it
fresh(ctx_note('x'), a_('end'));
put('chat.archive', q_('q1'), a_('a1'), q_('q2'), q_('reverted'), a_('r'));
put('compactions', {how => 'summarized 3 older messages', time => 1});
ai::spew("$dir/first_request", 'q1');
ui::_rewind(1);
is(chat(), 's q1 a1', 'an old archive: found by its count and its first request');
# and one that cannot be told: left alone, and said
fresh(ctx_note('x'), a_('end'));
put('chat.archive', q_('other'), a_('a1'), q_('q2'));
put('compactions', {how => 'summarized 3 older messages', time => 1});
ui::_rewind(1);
is(chat(), 's NOTE', 'an old archive that does not say where it starts: the last exchange goes, the summary stays');
is(shown(), 'other a1', 'and the page does not show it any more');
ui::_rewind(1);
is(shown(), '', 'the next one goes too');
ui::_rewind(1);
is($events[-1][0], 'failed', 'then nothing is left, and it is said');

# old reverts are no part of a chat with no note, though it was compacted once (the page showed them, and no revert could take them out)
fresh(q_('now'), a_('yes'));
put('chat.archive', q_('reverted long ago'), a_('r'));
put('compactions', {how => 'summarized 3 older messages', time => 1});
is(shown(), 'now yes', 'an old revert is not shown');
ui::_rewind(1);
is(shown(), '', 'after the revert of the last exchange the page is empty');

# a redo of such a question: its answer goes, the question is asked again
{
    fresh(ctx_note('x'), a_('a2-end'));
    ai::archive_messages(compact => [q_('q1'), a_('a1'), q_('q2'), a_('a2')]);
    my $ran = 0;
    no warnings 'redefine';
    local *ai::run_turn = sub { $ran++; return 1 };
    ai::redo_turn();
    is($ran, 1, 'redo: the request is made');
    is(chat(), 's q1 a1 q2', 'on the chat that ends with the question');
}

# a device took its compaction back: the master's archive does not show the messages twice
fresh(ctx_note('x'), a_('a2-end'));
ai::archive_messages(compact => [q_('q1'), a_('a1'), q_('q2'), a_('a2')]);
my $new = join '', map {$J->encode($_)."\n"} $sys, q_('q1'), a_('a1');
is(ai::archive_replaced($dir, $new), 0, "a device's chat without its note: nothing is archived");
ai::write_messages($sys, q_('q1'), a_('a1'));
is(shown(), 'q1 a1', 'and each message is shown once');

done_testing();
