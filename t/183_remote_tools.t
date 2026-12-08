#!/usr/bin/perl
# the typed tools of a remote agent (remote_tools.pm): the agent's full specs (the program must be one
# of its own, a mutating tool is refused, the parameters are checked), the public form the broker keeps
# (no program, no flags), the check of a call's arguments (types, ranges, choices, patterns, no leading
# '-', unknown names), and the argv built from a call (fixed args, flags, positional values, booleans).
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use JSON::XS ();
use lib "$FindBin::Bin/..";

use remote_tools;

my $J = JSON::XS->new->canonical(1)->utf8;
my %programs = (perl => 1, 'gitlab-runner' => 1);

# a tool list as an agent's file has it
my @list = (
    {name => 'runner_list', description => 'the runners of this machine', program => 'gitlab-runner', args => ['list']},
    {name => 'runner_verify', description => 'check the runners', program => 'gitlab-runner', args => ['verify'],
        params => [
            {name => 'runner', type => 'string', flag => '--name', description => 'one runner'},
            {name => 'tag', type => 'string', flag => '--tag-list', pattern => '[a-z0-9,-]{1,40}'},
            {name => 'level', type => 'string', enum => ['low', 'high']},
            {name => 'limit', type => 'integer', flag => '--limit', min => 1, max => 50},
            {name => 'quiet', type => 'boolean', flag => '--quiet'},
            {name => 'word', type => 'string', required => 1},
        ], timeout => 30},
);
my $tools = remote_tools::load(\@list, programs => \%programs);
my $verify = $tools->{runner_verify};

# the full specs
is($tools->{runner_list}{timeout}, 60, "a tool with no timeout: 60 seconds");
is($verify->{timeout}, 30, "a tool's own timeout");
is_deeply($tools->{runner_list}{params}, [], "a tool with no parameters has none");

# the agent's own programs only
eval { remote_tools::load([{name => 'x_y', description => 'd', program => 'bash', args => []}], programs => \%programs) };
like($@, qr/its program is not one of the agent's programs \(--programs\): 'bash'/, "a program the agent does not run: refused");

# a mutating tool is not built yet
eval { remote_tools::load([{name => 'x_y', description => 'd', program => 'perl', mutates => 1}], programs => \%programs) };
like($@, qr/mutating tools are not built yet/, "a mutating tool: refused");

# the names, the description, the timeout, the duplicates
for my $bad (
    [{name => 'Bad', description => 'd', program => 'perl'}, qr/a tool's name is a lower-case word/],
    [{name => 'ok', description => '', program => 'perl'}, qr/it needs a description/],
    [{name => 'ok', description => 'd', program => 'perl', timeout => 500}, qr/a timeout of 1 to 120 seconds/],
    [{name => 'ok', description => 'd', program => 'perl', args => [[1]]}, qr/its args are a list of words/],
    [{name => 'ok', description => 'd', program => 'perl', params => [{name => 'p', type => 'list'}]}, qr/a string, an integer or a boolean/],
    [{name => 'ok', description => 'd', program => 'perl', params => [{name => 'p', flag => 'name'}]}, qr/the flag of p is --name or -n/],
    [{name => 'ok', description => 'd', program => 'perl', params => [{name => 'p', pattern => '('}]}, qr/not a regular expression/],
    [{name => 'ok', description => 'd', program => 'perl', params => [{name => 'p', type => 'integer', min => 5, max => 1}]}, qr/min <= max/],
    [{name => 'ok', description => 'd', program => 'perl', params => [{name => 'p', type => 'boolean'}]}, qr/needs its flag/],
) {
    eval { remote_tools::load([$bad->[0]], programs => \%programs) };
    like($@, $bad->[1], "refused: ".(($bad->[0]{name} // '').": ".(($@ // '') =~ s/\n//r)));
}
eval { remote_tools::load([@list, @list], programs => \%programs) };
like($@, qr/it appears twice/, "two tools of one name: refused");

# the public form: the name, the description and the parameters with their checks, no program and no flags
my $public = remote_tools::check_public([map {remote_tools::public_of($_)} values %$tools]);
my ($pv) = grep {$_->{name} eq 'runner_verify'} @$public;
ok(!exists $pv->{program} && !exists $pv->{args}, "the public form has no program and no args");
my ($pname) = grep {$_->{name} eq 'runner'} @{$pv->{params}};
ok(!exists $pname->{flag}, "the public form has no flags");
is($pname->{pattern}, $remote_tools::DEFAULT_PATTERN, "a string's pattern is the default when none is given");
is_deeply((grep {$_->{name} eq 'level'} @{$pv->{params}})[0]{enum}, ['low', 'high'], "a choice list is kept");
is((grep {$_->{name} eq 'limit'} @{$pv->{params}})[0]{max}, 50, "an integer's range is kept");
is((grep {$_->{name} eq 'word'} @{$pv->{params}})[0]{required}, 1, "required is kept");

# the chat's and the broker's check of a call uses the public form: the same answers as the agent's
my $pspec = (grep {$_->{name} eq 'runner_verify'} @$public)[0];
is(remote_tools::check_args($pspec, {word => 'x'}), undef, "a call with the required word is right");
like(remote_tools::check_args($pspec, {}), qr/the argument 'word' is needed/, "a required argument missing: refused");
like(remote_tools::check_args($pspec, {word => 'x', nope => 1}), qr/no argument 'nope' \(the arguments of runner_verify: /, "an unknown argument: refused");
like(remote_tools::check_args($pspec, {word => '-x'}), qr/does not start with '-'/, "a value that starts with '-': refused");
like(remote_tools::check_args($pspec, {word => 'x', tag => 'Big Tag'}), qr/does not fit its pattern/, "a pattern: refused");
like(remote_tools::check_args($pspec, {word => 'x', level => 'middle'}), qr/not a value of its choices/, "a choice: refused");
like(remote_tools::check_args($pspec, {word => 'x', limit => 51}), qr/between 1 and 50/, "an integer over its range: refused");
like(remote_tools::check_args($pspec, {word => 'x', limit => 'ten'}), qr/a whole number/, "an integer that is not one: refused");
like(remote_tools::check_args($pspec, {word => 'x', limit => 1.5}), qr/a whole number/, "a fraction for an integer: refused");
like(remote_tools::check_args($pspec, {word => ['x']}), qr/not a list or an object/, "a list for a string: refused");
like(remote_tools::check_args($pspec, {word => 'x', quiet => 'maybe'}), qr/true or false/, "a boolean that is not one: refused");
is(remote_tools::check_args($pspec, {word => 'x', quiet => JSON::XS::true()}), undef, "a JSON boolean is right");
is(remote_tools::check_args($pspec, {word => 'x', quiet => 'false', runner => ''}), undef, "a string boolean and an empty value are right");
like(remote_tools::check_args($pspec, "not an object"), qr/the arguments are a JSON object/, "arguments that are not an object: refused");
is(remote_tools::check_args($pspec, undef), "the argument 'word' is needed\n", "no arguments at all: the required one is asked");

# the argv: the program, its fixed args, then the parameters in the order of the list
is_deeply(remote_tools::argv($tools->{runner_list}, {}), ['gitlab-runner', 'list'], "a tool with no parameters: its program and args");
is_deeply(remote_tools::argv($verify, {word => 'hi'}), ['gitlab-runner', 'verify', 'hi'],
    "a positional value is the argv's last word");
is_deeply(remote_tools::argv($verify, {word => 'hi', limit => 7, quiet => 1, tag => 'a,b', runner => 'r1', level => 'low'}),
    ['gitlab-runner', 'verify', '--name', 'r1', '--tag-list', 'a,b', 'low', '--limit', '7', '--quiet', 'hi'],
    "flags before their values, positional values where they are in the list, the boolean as its flag");
is_deeply(remote_tools::argv($verify, {word => 'hi', quiet => 'false'}), ['gitlab-runner', 'verify', 'hi'],
    "a boolean false is no flag");
eval { remote_tools::argv($verify, {word => 'x', limit => 99}) };
like($@, qr/between 1 and 50/, "the argv is not built for a refused call (the agent checks it too)");

# a value that is a number is a string for the program
is_deeply(remote_tools::argv($verify, {word => 5, limit => 3}), ['gitlab-runner', 'verify', '--limit', '3', '5'],
    "a number is passed as its digits");

# the agent checks a call again before it runs anything (the broker's check is not the only one): a tool
# it does not have, and arguments that do not fit, are answered with a refusal and nothing is started
{
    require remote_agent;
    my $agent = remote_agent->new(url => 'https://broker.example', name => 'strix', programs => ['perl', 'gitlab-runner'],
        work => File::Temp::tempdir(CLEANUP => 1), token => 'agent-token-0123456789abcdef', tools => \@list);
    my @answers;
    no warnings 'redefine';
    local *remote_agent::_result = sub { my ($self, $id, $exit, $out) = @_; push @answers, [$id, $exit, $out] };
    my $id = '0123456789abcdef01234567';
    $agent->_run({id => $id, project => 'acme/alpha', tool => 'bash', arguments => {}});
    is($answers[-1][1], 126, "a tool the agent does not have: refused by the agent (126)");
    like($answers[-1][2], qr/refused: bash is not a tool of this agent \(its tools: runner_list, runner_verify\)/, "and says so");
    $agent->_run({id => $id, project => 'acme/alpha', tool => 'runner_verify', arguments => {limit => 99, word => 'x'}});
    is($answers[-1][1], 2, "arguments that do not fit: refused by the agent (2)");
    like($answers[-1][2], qr/between 1 and 50/, "and says why");
    $agent->_run({id => $id, project => 'acme/alpha', tool => 'runner_verify', arguments => {}});
    like($answers[-1][2], qr/the argument 'word' is needed/, "a required argument missing: refused by the agent");
    $agent->_run({id => 'not-an-id', project => 'acme/alpha', tool => 'runner_list', arguments => {}});
    is($answers[-1][1], 2, "a job id that is not one: refused");
}

done_testing();
