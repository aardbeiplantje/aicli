#!/usr/bin/perl
# the python tool: a Python 3 script run by python3 -I in a forked child in the workspace (no AI_ variable, no
# PYTHON* setting, matplotlib told to draw without a screen and to keep its cache in the call's temp folder, which is
# removed after), its output the result, an exception the error; offered only where python3 is. On the web page the
# pictures it saved are offered as a bash call's are. With numpy, scipy and matplotlib installed (the dev image): a
# fit, a test and a plot.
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

my $tmp = TestAI::setup(AI_TOOL_CALLS => 'native', AI_TOOL_DISPLAY => 'brief', PATH => $ENV{PATH}, PYTHONPATH => '/nonexistent',
    TMPDIR => File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1));
plan skip_all => 'no python3 on the PATH' unless tools::_program('python3');
my $ws = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
$ai::WORKSPACE = $ws;
$ai::ROOT = $ws;
chdir($ws);
sub py { my ($code) = @_; return ai::execute_tool('python', 'PYTHON_6c3f', [$code]) }
sub temps { opendir(my $d, ai::tmpdir()) or return 0; return scalar grep {m/\Aaicli_python_/} readdir $d }

# offered, with one argument
{
    my ($tool) = grep {$_->{function}{name} eq 'python'} @{tools::native_list()};
    ok($tool, 'python is in the request where python3 is');
    is_deeply($tool->{function}{parameters}{required}, ['code'], 'its code is required');
    ok(tools::available('python'), 'available');
    {
        local $::ORIG_ENV{PATH} = '/nonexistent';
        local $ENV{PATH} = '/nonexistent';
        ok(!tools::available('python'), 'not offered without python3 on the PATH');
    }
}

# what the script gets: the workspace, python3 -I, no AI_ variable, matplotlib's settings
{
    my ($out, $err) = py(join("\n",
        'import os, sys',
        'print("cwd", os.getcwd())',
        'print("ai", sorted(k for k in os.environ if k.startswith("AI_")))',
        'print("isolated", sys.flags.isolated, sys.flags.ignore_environment)',
        'print("mpl", os.environ.get("MPLBACKEND"), os.path.isdir(os.environ.get("MPLCONFIGDIR", "")))',
        'print("path", any(p == "/nonexistent" for p in sys.path))',
        'print(6 * 7)'));
    is($err, undef, 'a script runs') or diag $err;
    like($out, qr/^cwd \Q$ws\E$/m, 'in the workspace');
    like($out, qr/^ai \[\]$/m, 'with no AI_ variable');
    like($out, qr/^isolated 1 1$/m, 'isolated (-I): no PYTHON* settings, no user site');
    like($out, qr/^path False$/m, 'PYTHONPATH is not read');
    like($out, qr/^mpl Agg True$/m, 'matplotlib draws without a screen, its cache in a folder of the call');
    like($out, qr/^42$/m, 'its output is the result');
    is(temps(), 0, 'the temp folder is removed');
}

# errors
{
    my ($out, $err) = py("print('before')\nraise ValueError('boom')");
    like($err // '', qr/exit code: 1.*before.*ValueError: boom/s, 'an exception is the error, with the output and the traceback');
    is(temps(), 0, 'the temp folder is removed after a failure too');
    (undef, $err) = py("  \n");
    like($err // '', qr/need a Python script/, 'an empty script is refused');
    (undef, $err) = py("open('/etc/aicli-python-probe', 'w')");
    like($err // '', qr/PermissionError|Permission denied|Read-only|No such file/, 'a write out of the workspace fails');
}

# a timeout: AI_TOOL_TIMEOUT, as bash
{
    local $::ORIG_ENV{AI_TOOL_TIMEOUT} = 1;
    my $t0 = time;
    my (undef, $err) = py("import time\ntime.sleep(10)");
    ok(defined $err, 'a script past AI_TOOL_TIMEOUT is stopped');
    ok(time - $t0 < 8, 'at once');
}

# on the web page: a picture the script wrote is offered, the model's result names it
{
    my $png = "\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x01\0\0\0\x01\x08\x06\0\0\0\x1f\x15\xc4\x89\0\0\0\rIDATx\xdac\xf8\x0f\0\0\x01\x01\0\x05\x18\xd8N\0\0\0\0IEND\xaeB`\x82";
    my $code = "data = " . join('', map {sprintf('\\x%02x', ord)} split //, $png) =~ s/\A/b'/r . "'\nopen('plot.png', 'wb').write(data)\nprint('saved')";
    TestAI::mock_http(calls_reply('python', 'call_1', $J->encode({code => $code})), text_reply('done'));
    my @EV;
    {
        local $ai::EVENT_SINK = sub { push @EV, [@_] };
        TestAI::capture {ai::chat_completion("plot it")};
    }
    my @files = map {$_->[1]} grep {$_->[0] eq 'file'} @EV;
    is(scalar(@files), 1, 'a picture the script saved: one file event');
    is($files[0]{path}, 'plot.png', 'for that picture');
    like($TestAI::REQUESTS[1]{data} // '', qr/\[aicli file\] plot\.png/, "the model's result names it");
}

# with numpy, scipy and matplotlib (the dev image): a fit, a test and a plot
SKIP: {
    my ($have) = py("import numpy, scipy, matplotlib\nprint('yes')");
    skip 'numpy, scipy or matplotlib not installed', 4 unless ($have // '') =~ m/yes/;
    open(my $h, '>', "$ws/data.csv") or die; print {$h} "x,y\n".join('', map {"$_,".(2 * $_ + 1)."\n"} 0 .. 9); close $h;
    my ($out, $err) = py(join("\n",
        'import numpy as np',
        'from scipy import stats',
        'import matplotlib.pyplot as plt',
        'd = np.loadtxt("data.csv", delimiter=",", skiprows=1)',
        'r = stats.linregress(d[:, 0], d[:, 1])',
        'print("fit %.3f %.3f" % (r.slope, r.intercept))',
        't = stats.ttest_ind([1, 2, 3, 4], [5, 6, 7, 8])',
        'print("p %.4f" % t.pvalue)',
        'plt.plot(d[:, 0], d[:, 1]); plt.savefig("line.png")',
        'print("plot")'));
    is($err, undef, 'numpy, scipy and matplotlib run') or diag $err;
    like($out, qr/^fit 2\.000 1\.000$/m, 'a linear fit of a CSV file');
    like($out, qr/^p 0\.0\d+$/m, 'a t-test');
    ok(-s "$ws/line.png", 'a plot saved in the workspace');
}

# with trimesh and manifold3d (the dev image, pip): a mesh made, cut, checked and saved in the workspace
SKIP: {
    my ($have) = py("import trimesh, manifold3d\nprint('yes')");
    skip 'trimesh or manifold3d not installed', 4 unless ($have // '') =~ m/yes/;
    my ($out, $err) = py(join("\n",
        'import trimesh',
        'part = trimesh.creation.box((20, 20, 10)).difference(trimesh.creation.cylinder(radius=4, height=30))',
        'print("watertight", part.is_watertight)',
        'print("volume %.0f" % part.volume)',
        'part.export("part.stl"); part.export("part.glb")',
        'print("back", trimesh.load("part.stl").is_watertight)'));
    is($err, undef, 'trimesh runs') or diag $err;
    like($out, qr/^watertight True$/m, 'a boolean cut gives a closed mesh');
    my ($vol) = $out =~ m/^volume (\d+)$/m;
    ok(defined $vol && $vol > 3480 && $vol < 3520, "its volume: 4000 mm3 less the hole's 503 (".($vol // 'none').")");
    ok(-s "$ws/part.stl" && -s "$ws/part.glb", 'an STL and a GLB saved in the workspace');
}

done_testing();
