#!/usr/bin/perl
# the calc tool: a scientific calculator in this process (a tokenizer and a recursive descent parser, no eval of the
# model's text). The operators and their order, the functions and constants, degrees, statements with names, the
# results' format (15 significant digits), the errors (each line said, the call an error with the other results in
# it), and the tool: offered to the model and its sub-agents, a native and a text call.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;

use ai;
use TestAI;

sub sse { join('', map {"data: ".$::JSON->encode($_)."\n\n"} @_) . "data: [DONE]\n\n" }
sub text_reply {
    my ($text) = @_;
    return [sse({choices => [{delta => {content => $text}}]}, {choices => [{delta => {}, finish_reason => 'stop'}]})];
}
sub calc { my ($e, $a) = @_; my ($out, $err) = ai::execute_tool('calc', 'CALC_3e9a', [$e, $a // '']); return defined $err ? "ERR $err" : $out }
sub val  { my ($e, $a) = @_; my $r = calc($e, $a); $r =~ s/\A.* = //; $r =~ s/\n\z//; return $r }

TestAI::setup(AI_TOOL_CALLS => 'native');

# offered, with one required argument
{
    my ($tool) = grep {$_->{function}{name} eq 'calc'} @{tools::native_list()};
    ok($tool, 'calc is in the request');
    is_deeply([sort keys %{$tool->{function}{parameters}{properties}}], [qw(angles expression)], 'its arguments: expression and angles');
    is_deeply($tool->{function}{parameters}{required}, ['expression'], 'expression is required');
    ok((grep {$_->{function}{name} eq 'calc'} @{tools::native_list(exclude => ['agent'])}), 'a sub-agent has it too');
}

# the order of the operators
for my $c (
    ['1 + 2 * 3', 7], ['(1 + 2) * 3', 9], ['2 ^ 3 ^ 2', 512], ['2 ** 10', 1024], ['-2 ^ 2', -4], ['(-2) ^ 2', 4],
    ['2 ^ -1', 0.5], ['10 - 4 - 3', 3], ['100 / 10 / 5', 2], ['7 % 3', 1], ['-7 % 3', 2], ['7.5 % 2', 1.5], ['--3', 3],
    ['+4', 4], ['3!', 6], ['3!!', 720], ['2 * 3!', 12], ['-3!', -6], ['1e3 + .5', 1000.5], ['2.5E-1', 0.25],
){
    is(val($c->[0]), $c->[1], "$c->[0] = $c->[1]");
}

# the functions and the constants
for my $c (
    ['sqrt(16)', 4], ['cbrt(-27)', -3], ['exp(0)', 1], ['ln(e)', 1], ['log(1000)', 3], ['log(8, 2)', 3], ['log2(1024)', 10],
    ['log10(0.01)', -2], ['abs(-3.5)', 3.5], ['floor(-2.5)', -3], ['ceil(-2.5)', -2], ['trunc(-2.7)', -2], ['sign(-9)', -1],
    ['round(2.5)', 3], ['round(-2.5)', -3], ['round(2.675, 2)', 2.68], ['round(1234, -2)', 1200], ['min(3, 1, 2)', 1],
    ['max(3, 1, 2)', 3], ['sum(1, 2, 3.5)', 6.5], ['mean(1, 2, 3, 4)', 2.5], ['median(3, 1, 2)', 2], ['median(4, 1, 3, 2)', 2.5],
    ['var(2, 4, 4, 4, 5, 5, 7, 9)', '4.57142857142857'], ['stdev(1, 2, 3, 4)', '1.29099444873581'], ['hypot(3, 4)', 5],
    ['hypot(1, 2, 2)', 3], ['pow(2, 8)', 256], ['fact(5)', 120], ['ncr(52, 5)', 2598960], ['ncr(5, 7)', 0], ['npr(5, 2)', 20],
    ['gcd(12, 18, 30)', 6], ['lcm(4, 6, 10)', 60], ['pi', '3.14159265358979'], ['tau / pi', 2], ['phi', '1.61803398874989'],
    ['atan2(1, 1) * 4', '3.14159265358979'], ['sinh(0) + cosh(0)', 1], ['tanh(30)', 1], ['asinh(0)', 0], ['acosh(1)', 0],
    ['atanh(0.5)', '0.549306144334055'], ['SQRT(4) + PI - pi', 2],
){
    is(val($c->[0]), $c->[1], "$c->[0] = $c->[1]");
}

# angles: radians by default, degrees when asked (a multiple of 90 is exact)
is(val('sin(pi / 2)'), 1, 'radians by default');
is(val('sin(30)', 'deg'), 0.5, 'degrees: sin(30)');
is(val('cos(90)', 'deg'), 0, 'degrees: cos(90) is 0, exactly');
is(val('sin(180)', 'deg'), 0, 'degrees: sin(180) is 0');
is(val('tan(180)', 'deg'), 0, 'degrees: tan(180) is 0');
is(val('cos(-180)', 'deg'), -1, 'degrees: cos(-180)');
is(val('atan(1)', 'deg'), 45, 'degrees: atan gives degrees');
is(val('asin(1)', 'degrees'), 90, 'degrees: "degrees" too');
is(val('acos(0)', 'rad'), val('pi / 2'), 'rad is the default');

# the format: 15 significant digits
is(val('0.1 + 0.2'), '0.3', '0.1 + 0.2 is 0.3 (15 digits)');
is(val('1 / 3'), '0.333333333333333', 'a third');
is(val('2 ^ 53'), '9.00719925474099e+15', 'a large number with an exponent');
is(val('123456789 * 1000'), '123456789000', 'a whole number as it is');
is(val('-0 * 5'), '0', 'no -0');

# statements: ; or new lines, names kept for the next ones
is(calc("r = 12.5; area = pi * r^2\nround(area, 1)"), "r = 12.5\narea = 490.873852123405\nround(area, 1) = 490.9\n", 'statements, names, each with its result');
is(calc("x = 2; x = x * 3; x"), "x = 2\nx = 6\nx = 6\n", 'a name given again');
is(calc(";; 1 + 1 ;\n\n"), "1 + 1 = 2\n", 'empty statements left out');

# errors: each line says its own, the call is an error with the results of the others
my $r = calc("a = 2; sqrt(-1); a * 3");
like($r, qr/\AERR /, 'a failed statement makes the call an error');
like($r, qr/a = 2\n.*sqrt\(-1\): error: sqrt is not defined for -1\n.*a \* 3 = 6/s, 'with the other results in it');
for my $c (
    ['1 / 0', qr/division by zero/], ['5 % 0', qr/division by zero/], ['ln(0)', qr/ln is not defined for 0/],
    ['log(5, 1)', qr/base of log/], ['asin(2)', qr/asin is not defined/], ['acosh(0.5)', qr/acosh is not defined/],
    ['(-8) ^ (1/3)', qr/not a real number/], ['0 ^ -1', qr/0 to a negative power/], ['171!', qr/too large above 170/],
    ['2.5!', qr/whole numbers/], ['(-1)!', qr/numbers from 0/], ['ncr(5.5, 2)', qr/ncr takes whole numbers/],
    ['tan(90)', qr/tan is not defined for 90/, 'deg'], ['10 ^ 400', qr/out of range/], ['exp(1000)', qr/out of range/],
    ['foo', qr/no value named foo/], ['sin', qr/sin is a function/], ['nope(1)', qr/no function nope/],
    ['sqrt(1, 2)', qr/sqrt takes 1 argument, not 2/], ['atan2(1)', qr/atan2 takes 2 arguments, not 1/],
    ['max()', qr/max takes at least 1 argument, not 0/], ['var(3)', qr/var takes at least 2 arguments/],
    ['round(1.5, 0.5)', qr/round's digits/], ['2 +', qr/expected a number.*found the end/], ['(1', qr/expected '\)'/],
    ['1 2', qr/unexpected '2'/], ['1 = 2', qr/= can only follow a name/], ['pi = 3', qr/pi is a constant/],
    ['sqrt = 3', qr/sqrt is a function/], ['x =', qr/nothing after =/], ['2 @ 3', qr/does not know '\@'/],
    ['system("ls")', qr/does not know '"'/], ['$x', qr/does not know '\$'/],
){
    like(calc($c->[0], $c->[2]), qr/\AERR .*\Q$c->[0]\E: error: .*$c->[1]/s, "refused: $c->[0]");
}
like(calc(''), qr/nothing to work out/, 'nothing to work out');
like(calc('1', 'grad'), qr/angles is deg or rad/, 'angles: deg or rad only');
like(calc('1+' x 2001 . '1'), qr/longer than 4000 characters/, 'a limit on the length');
like(calc(join(';', (1) x 101)), qr/at most 100 statements/, 'a limit on the statements');

# a native call runs, and its result is in the chat
{
    TestAI::setup(AI_TOOL_CALLS => 'native');
    TestAI::mock_http(
        [sse({choices => [{delta => {tool_calls => [{index => 0, id => 'c1', function => {name => 'calc', arguments => '{"expression":"2.5 * 1.08^3"}'}}]}}]},
             {choices => [{delta => {}, finish_reason => 'tool_calls'}]})],
        text_reply("about 3.15"),
    );
    TestAI::capture {ai::chat_completion("what is 2.5 * 1.08^3")};
    my ($result) = map {$_->{content}} grep {($_->{role} // '') eq 'tool'} ai::load_messages();
    is($result, "2.5 * 1.08^3 = 3.14928\n", 'a native call: its result in the tool message');
}

# and a text call
{
    TestAI::setup(AI_TOOL_CALLS => 'text');
    TestAI::mock_http(
        text_reply("///CALC_3e9a+EO_a71c+EO_5d2b\n6 * 7\nEO_a71c\n\nEO_5d2b\nCALC_3e9a"),
        text_reply("42"),
    );
    TestAI::capture {ai::chat_completion("six times seven")};
    ok((grep {m/6 \* 7 = 42/} map {$_->{content} // ''} ai::load_messages()), 'a text call: the result is in the chat');
}

done_testing();
