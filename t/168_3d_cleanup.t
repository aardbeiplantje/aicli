#!/usr/bin/perl
# The end of the chat with a 3D job running in a real service: a fake 3D service (a forked process that answers over HTTP, with
# the real curl and the real event loop) gets the start, a state with its progress, and then the DELETE that jobs::end_local sends:
# the job is cancelled in the service, and the chat's job is cancelled. No mock: this is the path a process takes at its end.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use IO::Socket::IP ();
use JSON::XS ();
use MIME::Base64 ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
use ai;
use TestAI;

my $JID = '3d_000000000000000000000000000000ff';
my $PNG = MIME::Base64::decode_base64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==");

my $dir = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
my $log = "$dir/service.log";
my $srv = IO::Socket::IP->new(LocalHost => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1)
    or die "no listening socket: $@";
my $port = $srv->sockport;

# the service: one request per connection, each written to the log; a job that is never done (its state has a progress)
my $pid = fork();
die "fork: $!" unless defined $pid;
if (!$pid) {
    my $J = JSON::XS->new->canonical(1)->utf8;
    while (my $c = $srv->accept) {
        my $first = <$c> // do { close $c; next };
        my ($method, $path) = $first =~ m{\A(\w+) (\S+)};
        my $len = 0;
        while (defined(my $h = <$c>)) {
            last if $h eq "\r\n";
            $len = $1 if $h =~ m/\AContent-Length:\s*(\d+)/i;
        }
        read($c, my $body, $len) if $len;
        if (open(my $lf, '>>', $log)) { print {$lf} "$method $path\n"; close $lf }
        my $reply = '';
        if ($method eq 'POST' and $path =~ m{/v1/3d/generations\z}) {
            $reply = $J->encode({id => $JID, status => 'in_progress'});
        } elsif ($method eq 'GET' and $path =~ m{/v1/3d/generations/\Q$JID\E\z}) {
            $reply = $J->encode({status => 'in_progress', progress => {stage => 'shape', step => 2, steps => 12}});
        }
        print {$c} "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ".length($reply)
            ."\r\nConnection: close\r\n\r\n$reply";
        close $c;
    }
    POSIX::_exit(0);
}
close $srv; # the parent does not accept

TestAI::setup(AI_TOOL_CALLS => 'native', AI_3D => 1, AI_3D_URL => "http://127.0.0.1:$port/rocm/", AI_3D_POLL => 0.05, AI_RETRIES => 0);
$ai::WORKSPACE = $dir;
chdir($dir);
open(my $ph, '>:raw', "$dir/vase.png") or die $!;
print {$ph} $PNG;
close $ph;

# the job starts: its POST and its states go over HTTP to the service, and the progress reaches the job's record
my ($res, $err) = ai::execute_tool('generate_3d', 'GENERATE_3D_4c9a', ['vase.png', 'real.glb']);
ok(!$err, 'the job is started') or diag($err);
my ($jid) = ($res // '') =~ m/\b(J\d+)\b/;
my $t0 = time;
loop::run(sub { ($jobs::JOB{$jid}{progress} // '') ne '' or time - $t0 > 20 });
is($jobs::JOB{$jid}{progress} // '', 'shape 2 of 12', 'the service answers its state, and the job has its progress');

# the end of the chat: the job is cancelled in the service, and the request is answered before the end is
jobs::end_local();
is($jobs::JOB{$jid}{state}, 'cancelled', 'the job is cancelled');
my @lines = do { open(my $lh, '<', $log) or die "no log: $!"; <$lh> };
chomp @lines;
ok((grep { $_ eq "DELETE /rocm/v1/3d/generations/$JID" } @lines), 'the service got the DELETE for the job')
    or diag("the service saw: @lines");
ok(!-e "$dir/real.glb", 'and no model is written');

kill 'TERM', $pid;
waitpid($pid, 0);

done_testing();
