#!/usr/bin/perl
# random_number: whole numbers from a true random source, in the range asked, as many as asked; the arguments checked.
# tool_seed: a generator's seed (empty or 'random': a random one; else the whole number given)
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

sub run { return TestAI::finish_job(ai::execute_tool('random_number', 'RANDOM_NUMBER_8f3e', $_[0])) }

my ($res, $err) = run([]);
ok(!$err, "no arguments: one number") or diag($err);
like($res, qr/\A\d+\n\z/, "  a whole number on its own line");
ok($res >= 0 && $res <= 2147483647, "  from 0 to 2147483647");

($res, $err) = run(['1', '6', '100']);
ok(!$err, "a hundred dice rolls") or diag($err);
my @n = split ' ', $res // '';
is(scalar @n, 100, "  a hundred numbers");
is(scalar(grep { $_ < 1 || $_ > 6 || $_ != int $_ } @n), 0, "  each from 1 to 6");
my %seen = map { $_ => 1 } @n;
ok(keys(%seen) >= 4, "  most faces seen");

($res) = run(['-3', '-3']);
is($res, "-3\n", "min and max the same: that number");
($res) = run(['10', '1', '20']);
is(scalar(grep { $_ < 1 || $_ > 10 } split ' ', $res), 0, "min and max the wrong way round: swapped");

for my $case ([['x'], qr/min: a whole number/], [['', '1.5'], qr/max: a whole number/], [['', '', '0'], qr/count: a whole number from 1 to 100/],
              [['', '', '101'], qr/count/], [['0', '99999999999'], qr/at most 4294967295 apart/]) {
    my (undef, $e) = run($case->[0]);
    like($e // '', $case->[1], "refused: @{$case->[0]}");
}

# tool_seed
my %s = map { tools::tool_seed($_) => 1 } ('', 'random', 'RANDOM', 'any', 'none') x 4;
ok(keys(%s) >= 2, "tool_seed: empty and random give random seeds, not always the same");
is(scalar(grep { !/\A\d+\z/ || $_ > 2147483647 } keys %s), 0, "  whole numbers from 0 to 2**31 - 1");
is(tools::tool_seed(' 42 '), 42, "tool_seed: a number given is the seed");
ok(!eval { tools::tool_seed('abc'); 1 }, "tool_seed: refuses a word");
like($@, qr/seed: a whole number, or random/, "  saying what it takes");

done_testing();
