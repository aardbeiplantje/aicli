#!/usr/bin/perl
# the defaults of an agent's enrollment: the name is a random UUID (version 4) when none is given,
# and it has no program list any more: the tags are the enrollment's own (--tags), not the programs' names
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..";

require "$FindBin::Bin/../remote_agent.pm";

my %seen;
for (1 .. 50) {
    my $n = remote_agent::new_name();
    like($n, qr/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/, "a UUID version 4: $n");
    $seen{$n}++;
}
is(scalar keys %seen, 50, "every name is new");

ok(!remote_agent->can('tags_of_programs'), "no tags are made from programs");

done_testing();
