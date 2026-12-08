package remote_tools;
# The typed tools of a remote agent (PLAN.md, "remote agents"). A tool is a program of the agent
# with fixed arguments and typed parameters: the chat asks for a tool by name with its arguments,
# and the agent builds the argv itself. Never a shell, and the chat never names a program.
#
# The agent's file (`ai.pl --agent --tools FILE`, a JSON list) is the full spec:
#   {"name": "runner_list", "description": "...", "program": "gitlab-runner", "args": ["list"],
#    "params": [...], "timeout": 60}
# A parameter:
#   {"name": "tag", "type": "string", "flag": "--tag-list", "required": 0, "description": "...",
#    "pattern": "a regex for the whole value", "enum": ["a", "b"]}
#   {"name": "limit", "type": "integer", "flag": "--limit", "min": 1, "max": 50}
#   {"name": "verbose", "type": "boolean", "flag": "--debug"}   (a boolean is its flag when true)
# A parameter with no flag is positional: its value goes into the argv in the order of the list.
# A value is a string (a number for an integer, true or false for a boolean). An empty value is no
# value. A value never starts with '-', so no option can be smuggled in. The program must be one of
# the agent's own programs (--programs), and a mutating tool is refused: "mutates" is not built yet.
#
# The broker keeps the public form (public_of: the name, the description and the parameters, with
# the effective pattern, and no program or flags) and checks a call against it. The agent checks the
# same call again against the full spec before it runs anything.

use strict; use warnings;

our $MAX_TOOLS     = 32;
our $MAX_PARAMS    = 16;
our $MAX_TIMEOUT   = 120;   # seconds, the broker's limit too
our $DEFAULT_TIMEOUT = 60;
our $DEFAULT_PATTERN = '[A-Za-z0-9._:/=+,@][A-Za-z0-9._:/=+,@-]{0,199}';
our $MAX_VALUE     = 200;   # bytes in a string value

sub _name_ok { my ($n) = @_; return defined $n && !ref($n) && $n =~ m/\A[a-z][a-z0-9_]{0,31}\z/ }
sub _text_ok { my ($s, $max) = @_; return defined $s && !ref($s) && length($s) <= $max && $s !~ m/[\x00-\x08\x0b-\x1f]/ }
sub _plain_list { my ($l) = @_; return ref($l) eq 'ARRAY' && !grep {ref($_) || !defined($_)} @$l }

# the full specs of a tool list, for the agent: {name => spec}. Dies with the reason.
# programs: a hash of the agent's own programs (name => 1)
sub load {
    my ($list, %o) = @_;
    my $programs = $o{programs} // {};
    die "the tools are a list of tool objects\n" unless ref($list) eq 'ARRAY';
    die "at most $MAX_TOOLS tools\n" if @$list > $MAX_TOOLS;
    my %tools;
    for my $t (@$list) {
        die "a tool is a JSON object\n" unless ref($t) eq 'HASH';
        my $name = $t->{name};
        die "a tool's name is a lower-case word with '_' ('".($name // '')."')\n" unless _name_ok($name);
        die "tool $name: it needs a description (up to 500 characters)\n" unless _text_ok($t->{description}, 500) && length $t->{description};
        die "tool $name: mutating tools are not built yet (\"mutates\" is refused)\n" if $t->{mutates};
        die "tool $name: it appears twice\n" if $tools{$name};
        my $program = $t->{program};
        die "tool $name: its program is not one of the agent's programs (--programs): '".($program // '')."'\n"
            unless defined $program && !ref($program) && $programs->{$program};
        die "tool $name: its args are a list of words\n" unless _plain_list($t->{args} // []);
        my $timeout = $t->{timeout} // $DEFAULT_TIMEOUT;
        die "tool $name: a timeout of 1 to $MAX_TIMEOUT seconds\n"
            unless defined $timeout && !ref($timeout) && $timeout =~ m/\A\d+\z/ && $timeout >= 1 && $timeout <= $MAX_TIMEOUT;
        my $params = _check_params($name, $t->{params} // [], full => 1);
        $tools{$name} = {name => $name, description => $t->{description}, program => $program,
            args => [@{$t->{args} // []}], params => $params, timeout => $timeout + 0};
    }
    return \%tools;
}

# the parameters of a tool, checked; a parameter is kept with its effective pattern (and min and
# max for an integer), and its flag (the agent's, with full => 1)
sub _check_params {
    my ($tool, $list, %o) = @_;
    die "tool $tool: its parameters are a list of up to $MAX_PARAMS objects\n"
        unless ref($list) eq 'ARRAY' && @$list <= $MAX_PARAMS;
    my (%seen, @out);
    for my $p (@$list) {
        die "tool $tool: a parameter is a JSON object\n" unless ref($p) eq 'HASH';
        my $n = $p->{name};
        die "tool $tool: a parameter's name is a lower-case word with '_'\n" unless _name_ok($n);
        die "tool $tool: the parameter $n appears twice\n" if $seen{$n}++;
        my $type = $p->{type} // 'string';
        die "tool $tool: the parameter $n is a string, an integer or a boolean\n"
            unless !ref($type) && $type =~ m/\A(?:string|integer|boolean)\z/;
        die "tool $tool: the description of $n is up to 300 characters\n"
            if defined $p->{description} && !_text_ok($p->{description}, 300);
        my %q = (name => $n, type => $type, required => ($p->{required} ? 1 : 0),
            description => $p->{description} // '');
        if ($type eq 'string') {
            my $pat = $p->{pattern} // $DEFAULT_PATTERN;
            die "tool $tool: the pattern of $n is not a regular expression\n"
                unless _text_ok($pat, 300) && defined eval { qr/\A(?:$pat)\z/; 1 };
            $q{pattern} = $pat;
            if (defined $p->{enum}) {
                die "tool $tool: the choices of $n are a list of words\n"
                    unless _plain_list($p->{enum}) && @{$p->{enum}};
                $q{enum} = [@{$p->{enum}}];
            }
        }
        if ($type eq 'integer') {
            my ($min, $max) = ($p->{min} // 0, $p->{max} // 1_000_000_000);
            die "tool $tool: the range of $n is two whole numbers, min <= max\n"
                unless "$min" =~ m/\A-?\d{1,10}\z/ && "$max" =~ m/\A-?\d{1,10}\z/ && $min <= $max && !ref($min) && !ref($max);
            $q{min} = $min + 0;
            $q{max} = $max + 0;
        }
        # the agent's spec: a boolean is its flag, so it has one
        die "tool $tool: a boolean parameter ($n) needs its flag\n"
            if $o{full} and $type eq 'boolean' and !defined $p->{flag};
        if (defined $p->{flag}) {
            die "tool $tool: the flag of $n is --name or -n\n"
                unless !ref($p->{flag}) && $p->{flag} =~ m/\A--?[A-Za-z][A-Za-z0-9-]{0,31}\z/;
            $q{flag} = $p->{flag};
        }
        push @out, \%q;
    }
    return \@out;
}

# the public form of a tool: what the broker and the chat get (no program, no flags)
sub public_of {
    my ($spec) = @_;
    return {
        name        => $spec->{name},
        description => $spec->{description},
        params      => [map {
            my %q = %$_;
            delete $q{flag};
            \%q
        } @{$spec->{params}}],
    };
}

# a tool list as the agent sends it, checked: the public forms (the broker keeps them). Dies with the reason.
sub check_public {
    my ($list) = @_;
    die "the tools are a list of tool objects\n" unless ref($list) eq 'ARRAY';
    die "at most $MAX_TOOLS tools\n" if @$list > $MAX_TOOLS;
    my (%seen, @out);
    for my $t (@$list) {
        die "a tool is a JSON object\n" unless ref($t) eq 'HASH';
        my $name = $t->{name};
        die "a tool's name is a lower-case word with '_'\n" unless _name_ok($name);
        die "tool $name: it needs a description (up to 500 characters)\n"
            unless _text_ok($t->{description}, 500) && length $t->{description};
        die "tool $name: it appears twice\n" if $seen{$name}++;
        my $params = _check_params($name, $t->{params} // [], full => 0);
        push @out, public_of({name => $name, description => $t->{description}, params => $params});
    }
    return \@out;
}

# the values of a call, normalized: {name => 'string'} for the given ones (a boolean is 'true' or
# 'false'), or the reason it is refused
sub normalize {
    my ($spec, $args) = @_;
    $args //= {};
    return (undef, "the arguments are a JSON object (the names of remote_list)\n") unless ref($args) eq 'HASH';
    my %known = map {($_->{name} => $_)} @{$spec->{params}};
    for my $k (sort keys %$args) {
        return (undef, "no argument '$k' (the arguments of ".$spec->{name}.": "
            .(join(', ', sort keys %known) || 'none').")\n") unless $known{$k};
    }
    my %out;
    for my $p (@{$spec->{params}}) {
        my $v = $args->{$p->{name}};
        if (!defined $v or (!ref($v) and $v eq '')) {
            return (undef, "the argument '$p->{name}' is needed\n") if $p->{required};
            next;
        }
        my ($s, $err) = _value($p, $v);
        return (undef, $err) if defined $err;
        $out{$p->{name}} = $s;
    }
    return (\%out, undef);
}

sub _value {
    my ($p, $v) = @_;
    my $n = $p->{name};
    if ($p->{type} eq 'boolean') {
        return ($v ? 'true' : 'false', undef) if ref($v) =~ m/Boolean\z/;
        return ($v, undef) if !ref($v) and $v =~ m/\A(?:true|false)\z/;
        return ($v ? 'true' : 'false', undef) if !ref($v) and $v =~ m/\A[01]\z/;
        return (undef, "the argument '$n' is true or false\n");
    }
    return (undef, "the argument '$n' is a single value, not a list or an object\n") if ref($v);
    my $s = "$v";
    if ($p->{type} eq 'integer') {
        return (undef, "the argument '$n' is a whole number\n") unless $s =~ m/\A-?\d{1,10}\z/;
        return (undef, "the argument '$n' is between $p->{min} and $p->{max}\n")
            if $s < $p->{min} or $s > $p->{max};
        return ($s + 0, undef) if $s =~ m/\A-?\d+\z/;
    }
    return (undef, "the argument '$n' is up to $MAX_VALUE bytes\n") if length($s) > $MAX_VALUE;
    return (undef, "the argument '$n' does not start with '-'\n") if $s =~ m/\A-/;
    return (undef, "the argument '$n' is not a value of its choices\n")
        if $p->{enum} and !grep {$_ eq $s} @{$p->{enum}};
    my $pat = $p->{pattern};
    return (undef, "the argument '$n' does not fit its pattern\n") if defined $pat and $s !~ m/\A(?:$pat)\z/;
    return ($s, undef);
}

# the reason a call is refused, or undef when it is right (the broker's check of a call)
sub check_args {
    my ($spec, $args) = @_;
    my (undef, $err) = normalize($spec, $args);
    return $err;
}

# the argv of a call of a full spec: its program, its args, then the given parameters in order.
# Dies with the reason when the arguments are refused.
sub argv {
    my ($spec, $args) = @_;
    my ($norm, $err) = normalize($spec, $args);
    die $err if defined $err;
    my @argv = ($spec->{program}, @{$spec->{args}});
    for my $p (@{$spec->{params}}) {
        next unless exists $norm->{$p->{name}};
        my $v = $norm->{$p->{name}};
        if ($p->{type} eq 'boolean') {
            push @argv, $p->{flag} if $v eq 'true';
            next;
        }
        push @argv, $p->{flag} if defined $p->{flag};
        push @argv, $v;
    }
    return \@argv;
}

1;
