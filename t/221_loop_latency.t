#!/usr/bin/perl
# a request starts at once also when the curl module cannot say how long to wait (WWW::Curl has no timeout(): the
# images use it). Net::Curl is made to say nothing too, so the test means the same with either
use strict; use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/..";
use IO::Socket::INET ();
use POSIX ();
use Time::HiRes ();
use utils ();

{ no warnings qw(redefine once); *Net::Curl::Multi::timeout = sub { return -1 } if $curl::FAMILY eq 'Net::Curl' }

my $srv = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5) or die "listen: $!";
my $port = $srv->sockport;
my $pid = fork() // die "fork: $!";
if (!$pid) {
    while (my $c = $srv->accept) {
        while (my $l = <$c>) { last if $l =~ m/^\r?\n/ }
        print {$c} "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
        close($c);
    }
    POSIX::_exit(0);
}
END { if ($pid) { local $?; kill('TERM', $pid); waitpid($pid, 0) } }

# ten requests, each started when the one before is done, as the tunnel's reads are: 2 s when each waits 0.2 s
my ($n, $bad, $next) = (0, 0);
$next = sub {
    loop::http(url => "http://127.0.0.1:$port/", proxy => '', on_done => sub {
        $bad++ if $_[0]{code} != 200 or $_[0]{body} ne 'ok';
        $next->() if ++$n < 10;
    });
};
my $t0 = Time::HiRes::time();
$next->();
loop::run(sub { $n >= 10 });
my $took = Time::HiRes::time() - $t0;
is($bad, 0, "ten requests are answered");
cmp_ok($took, '<', 0.8, sprintf("and none waits before it starts (%.0f ms in all)", $took * 1000));
# the loop still sleeps when it has nothing new: a wait takes no processor time
my ($cpu0) = times();
utils::wait_abortable(0.5);
my ($cpu1) = times();
cmp_ok($cpu1 - $cpu0, '<', 0.2, "an idle wait does not spin");
done_testing();
