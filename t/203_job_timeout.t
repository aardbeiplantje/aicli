#!/usr/bin/perl
# the time limit of a job tool's child: a job runs in the background, so its program has the tool's own limit
# (AI_<TOOL>_TIMEOUT, else the row's timeout, else AI_TOOL_TIMEOUT), for the chat's job and for a sub-agent's call;
# bash keeps AI_TOOL_TIMEOUT; _run's timeout option wins over both. A stand-in ImageMagick that sleeps.
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;
use File::Temp ();

my $PNG = "\x89PNG\r\n\x1a\n".("\0" x 20);

sub write_file {
    my ($path, $bytes) = @_;
    open(my $fh, '>:raw', $path) or die "$path: $!";
    print {$fh} $bytes;
    close($fh);
    return $path;
}

# the stand-in sleeps two seconds, then writes its output (the last argument)
my $STUB = <<'SH';
#!/bin/sh
for last; do :; done
sleep 2
printf 'stub-output' > "$last"
SH

sub fresh {
    my (%env) = @_;
    my $bin = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    write_file("$bin/magick", $STUB);
    chmod 0755, "$bin/magick";
    TestAI::setup(AI_TOOL_CALLS => 'native', PATH => "$bin:$ENV{PATH}", %env);
    $tools::MAGICK_LOOKED = 0;
    my $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
    $ai::WORKSPACE = $ws;
    chdir($ws);
    write_file("$ws/in.png", $PNG);
    return $ws;
}

sub convert { return TestAI::finish_job(ai::execute_tool('convert', 'CONVERT_5d1a', ['in.png', $_[0], '', '', '', '', '', ''])) }

# a sub-agent's call: execute_tool_async, waited for here
sub convert_async {
    my ($out) = @_;
    my ($done, @r);
    ai::execute_tool_async('convert', 'CONVERT_5d1a', ['in.png', $out, '', '', '', '', '', ''], sub {@r = @_; $done = 1});
    my $t = Time::HiRes::time();
    loop::run(sub {$done or Time::HiRes::time() - $t > 20});
    return @r;
}

my $row = $tools::TOOLS->{convert}{timeout};
is($row, 600, "convert's row has its own limit");

# 1. the limits
{
    fresh(AI_TOOL_TIMEOUT => 7);
    is(tools::tool_timeout('bash'), 7, "bash: AI_TOOL_TIMEOUT");
    is(tools::tool_timeout(undef), 7, "no tool: AI_TOOL_TIMEOUT");
    is(tools::tool_timeout('convert'), 600, "convert: its row");
    $::ORIG_ENV{AI_CONVERT_TIMEOUT} = 30;
    is(tools::tool_timeout('convert'), 30, "AI_CONVERT_TIMEOUT wins over the row");
    $::ORIG_ENV{AI_CONVERT_TIMEOUT} = 0;
    is(tools::tool_timeout('convert'), 0, "0 is no limit");
    $::ORIG_ENV{AI_CONVERT_TIMEOUT} = 'soon';
    is(tools::tool_timeout('convert'), 600, "a value that is no number is not taken");
    $::ORIG_ENV{AI_BASH_TIMEOUT} = 30;
    is(tools::tool_timeout('bash'), 7, "a tool that is no job keeps AI_TOOL_TIMEOUT");
    local $tools::TOOLS->{convert}{timeout};
    delete $tools::TOOLS->{convert}{timeout};
    delete $::ORIG_ENV{AI_CONVERT_TIMEOUT};
    is(tools::tool_timeout('convert'), 7, "a job tool without a row's limit: AI_TOOL_TIMEOUT");
}

# 2. the chat's job has the tool's limit, not AI_TOOL_TIMEOUT
{
    my $ws = fresh(AI_TOOL_TIMEOUT => 1);
    local $tools::TOOLS->{convert}{timeout} = 10;
    my ($res, $err) = convert('a.png');
    ok(!$err, "a job of 2 s with AI_TOOL_TIMEOUT=1 and the tool's 10 s ends") or diag($err);
    like($res // '', qr/wrote a\.png/, "and writes its picture");
    ok(-f "$ws/a.png", "the picture is there");
}

# 3. AI_CONVERT_TIMEOUT wins over the row: too short, the child is stopped
{
    my $ws = fresh(AI_TOOL_TIMEOUT => 100, AI_CONVERT_TIMEOUT => 1);
    local $tools::TOOLS->{convert}{timeout} = 100;
    my ($res, $err) = convert('b.png');
    like($err // '', qr/timeout after 1s/, "the job is stopped with the timeout as its reason") or diag($res);
    ok(!-e "$ws/b.png", "no picture");
}

# 4. 0 is no limit
{
    fresh(AI_TOOL_TIMEOUT => 1, AI_CONVERT_TIMEOUT => 0);
    my ($res, $err) = convert('c.png');
    ok(!$err, "AI_CONVERT_TIMEOUT=0: no limit") or diag($err);
}

# 5. a sub-agent's call of the job tool has the tool's limit too
{
    my $ws = fresh(AI_TOOL_TIMEOUT => 1);
    local $tools::TOOLS->{convert}{timeout} = 10;
    my ($res, $err) = convert_async('d.png');
    ok(!$err, "a sub-agent's convert of 2 s with AI_TOOL_TIMEOUT=1 ends") or diag($err);
    ok(-f "$ws/d.png", "and writes its picture");
    fresh(AI_TOOL_TIMEOUT => 100, AI_CONVERT_TIMEOUT => 1);
    ($res, $err) = convert_async('e.png');
    like($err // '', qr/timeout after 1s/, "and AI_CONVERT_TIMEOUT stops it") or diag($res);
}

# 6. bash keeps AI_TOOL_TIMEOUT, also with a variable of its name
{
    fresh(AI_TOOL_TIMEOUT => 1, AI_BASH_TIMEOUT => 10);
    my ($res, $err) = ai::execute_tool('bash', 'BASH_7c48', ['sleep 2; echo late']);
    like($err // '', qr/timeout after 1s/, "bash is stopped at AI_TOOL_TIMEOUT") or diag($res);
    ($res, $err) = ai::execute_tool('bash', 'BASH_7c48', ['echo soon']);
    like($res // '', qr/soon/, "and a quick one runs") or diag($err);
}

# 7. _run's own timeout option
{
    fresh(AI_TOOL_TIMEOUT => 100);
    my $worker = sub { sleep 2; print "slept"; POSIX::_exit(0) };
    my $out = eval { tools::_run($worker, timeout => 1) };
    like($@, qr/timeout after 1s/, "_run(timeout => 1) stops the child") or diag($out);
    $::ORIG_ENV{AI_TOOL_TIMEOUT} = 1;
    $out = eval { tools::_run($worker, timeout => 0) };
    is($out, 'slept', "_run(timeout => 0): no limit, over AI_TOOL_TIMEOUT") or diag($@);
    my $job = do { local $tools::ASYNC = 1; tools::_run($worker, timeout => 5) };
    is($job->{timeout}, 5, "the job it hands back has the limit");
}

done_testing();
