#!/usr/bin/perl
# the health panel's figures (health.pm, ui.pm's /health/now, /health/history, /health/crashes) against a stub inference server
# (t/lib/FakeHealth.pm, forked): the cache shared by the pages (one request for three pages; history every 10 s), the operator rule
# both ways (the local operator and the aicli-operator role see the models and the activity; everybody else gets activity null and
# no models), a forged role header, a server with no health route (404), a server that hangs (the loop answers other requests, the
# late answer is the last figures with their age), and no local server (available false, and the chat endpoint's tunnel).
use strict; use warnings;

use Test::More;
use FindBin;
use IO::Socket::IP ();
use POSIX ();
use File::Temp ();
use Time::HiRes ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
my $NGINX = "$FindBin::Bin/../nginx/nginx.conf.template"; # the repository's, before any test changes the directory
no warnings 'once';

$::DEBUG = 0;

use ai;
use ui;
use health;
use TestAI;
use FakeHealth;

my $tmp = TestAI::setup();
delete local @ENV{qw(AI_PROXY HTTPS_PROXY HTTP_PROXY https_proxy http_proxy)};

my $TOKEN = '0123456789abcdef0123456789abcdef';
my $GATE  = 'gate-secret-for-the-test';
my $ACCT  = '0123456789abcdef0123456789abcdef'; # a login's account ID (32 hex, as auth.pl gives it)
my $log   = "$tmp/health.log";

$::ORIG_ENV{AI_GATE_SECRET} = $GATE; # ui::start takes the gate's secret from here: nginx's header then counts
$health::TIMEOUT = 1;                # a late server answers the page after one second in these tests

# the pages' requests: each is a child of this process that asks the web interface and writes the whole answer to a file.
# The loop runs meanwhile, so the answers come as the interface makes them. Returns the answers, in order.
my $port;
sub ask_all {
    my (@reqs) = @_;
    my (@kids, @files);
    my $n = 0;
    for my $r (@reqs) {
        my ($path, %o) = @$r;
        my $file = "$tmp/answer".(++$n).".txt";
        push @files, $file;
        my $pid = fork() // die "fork: $!\n";
        if (!$pid) {
            my $c = IO::Socket::IP->new(PeerHost => '127.0.0.1', PeerPort => $port, Timeout => 10);
            POSIX::_exit(2) unless $c;
            my $head = "GET $path HTTP/1.1\r\nHost: 127.0.0.1:$port\r\n";
            $head .= "Cookie: aicli_token=$o{cookie}\r\n" if defined $o{cookie};
            $head .= "X-Aicli-Gate: $o{gate}\r\n" if defined $o{gate};
            $head .= "X-Aicli-Account: $o{account}\r\n" if defined $o{account};
            $head .= "X-Aicli-Roles: $o{roles}\r\n" if defined $o{roles};
            $head .= "Connection: close\r\n\r\n";
            print {$c} $head;
            my $all = do { local $/; <$c> } // '';
            open(my $fh, '>', $file) or POSIX::_exit(3);
            print {$fh} $all;
            close($fh);
            POSIX::_exit(0);
        }
        push @kids, $pid;
    }
    my %left = map {$_ => 1} @kids;
    loop::run(sub {
        for my $k (keys %left) {
            delete $left{$k} if waitpid($k, POSIX::WNOHANG()) != 0;
        }
        !%left;
    });
    return map { my $t = ''; if (open(my $fh, '<', $_)) { local $/; $t = <$fh> // ''; close($fh) } $t } @files;
}

sub status_of { my ($r) = @_; return ($r =~ m{^HTTP/1\.1 (\d+) }) ? $1 : undef }
sub body_of   { my ($r) = @_; my ($h, $b) = split /\r\n\r\n/, $r, 2; return $b // '' }
sub json_of   { my ($r) = @_; my $d = eval {$::JSON->decode(body_of($r))}; return ref $d ? $d : {} }
sub count_log { my ($what) = @_; open(my $fh, '<', $log) or return 0; my $n = grep {/\A\Q$what\E\z/} map {chomp; $_} <$fh>; close($fh); return $n }
sub wait_for { my ($secs) = @_; my $up = 0; loop::timer($secs, sub { $up = 1 }); loop::run(sub { $up }) }

# the server's own answer for the operator tests: the local operator is a token and no account header; a login is the gate's
# header with its account; an operator login has the role too (nginx's header, as auth.pl gives it)
my $LOCAL = {cookie => $TOKEN};
my $USER  = {gate => $GATE, account => $ACCT, roles => ''};
my $OPER  = {gate => $GATE, account => $ACCT, roles => 'aicli-operator'};

# a fresh server of the interface (new caches), pointed at a stub
sub fresh {
    my (%stub) = @_;
    unlink $log;
    %health::cache = ();
    my $stub_port = FakeHealth::start(log => $log, %stub);
    $ai::MAIN_ENDPOINT = "http://127.0.0.1:$stub_port";
    $port = ui::start(port => 0, bind => '127.0.0.1', token => $TOKEN);
    return $stub_port;
}
sub done_with_server { ui::stop(); FakeHealth::stop(); }

# --- the routes need a login; a forged role header is not a login -------------------------------------

{
    fresh();
    my ($none, $forged_wrong_gate, $forged_no_gate) = ask_all(
        ['/health/now', cookie => undef],
        ['/health/now', gate => 'wrong', roles => 'aicli-operator', account => $ACCT],
        ['/health/now', roles => 'aicli-operator', account => $ACCT],
    );
    is(status_of($none), 401, 'no login: the figures are refused');
    is(status_of($forged_wrong_gate), 401, 'a forged X-Aicli-Roles with a wrong gate secret is not a login');
    is(status_of($forged_no_gate), 401, 'a forged X-Aicli-Roles without the gate is not a login');
    is(count_log('GET /v1/health/now'), 0, 'refused requests do not reach the inference server');
    done_with_server();
}

# --- caching: three pages, one request; history every 10 s; the range is checked -----------------------

{
    fresh();
    my @a = ask_all(['/health/now', %$LOCAL], ['/health/now', %$LOCAL], ['/health/now', %$LOCAL]);
    is(scalar(grep {status_of($_) == 200} @a), 3, 'three pages get their answer');
    is(count_log('GET /v1/health/now'), 1, 'three pages asking at once: one request to the server');
    my @b = ask_all(['/health/now', %$LOCAL]);
    is(count_log('GET /v1/health/now'), 1, 'a page asking within a second is answered from the cache');
    ok(json_of($b[0])->{available} ? 1 : 0, 'the cached figures are available');
    cmp_ok(json_of($b[0])->{age}, '>=', 0, 'the figures carry their age');
    wait_for(1.2);
    ask_all(['/health/now', %$LOCAL]);
    is(count_log('GET /v1/health/now'), 2, 'a page asking a second later asks the server again');

    ask_all(['/health/history?range=day', %$LOCAL], ['/health/history?range=day', %$LOCAL]);
    is(count_log('GET /v1/health/history'), 1, 'history: two pages, one request');
    wait_for(1.5);
    ask_all(['/health/history?range=day', %$LOCAL]);
    is(count_log('GET /v1/health/history'), 1, 'history is not asked again within 10 s');
    my ($bad) = ask_all(['/health/history?range=year', %$LOCAL]);
    is(status_of($bad), 400, 'an unknown range is refused');
    my ($crash) = ask_all(['/health/crashes', %$LOCAL]);
    is(status_of($crash), 200, 'the crashes are answered');
    is(count_log('GET /v1/health/crashes'), 1, 'the crashes are asked once');
    done_with_server();
}

# the history's step: the 10 minutes asked with step 1, day with 60, week with 600, each as the server answers them
{
    fresh();
    my ($ten, $day, $week) = ask_all(
        ['/health/history?range=10m', %$LOCAL], ['/health/history?range=day', %$LOCAL], ['/health/history?range=week', %$LOCAL],
    );
    my ($t10, $tday, $tweek) = map { json_of($_) } ($ten, $day, $week);
    is($t10->{step}, 1, 'the 10 minutes are asked with step 1');
    is($tday->{step}, 60, 'day is asked with step 60');
    is($tweek->{step}, 600, 'week is asked with step 600');
    ok(scalar(@{$tweek->{rows}}) > 0, 'the week has rows');
    is(scalar(@{$tweek->{min}}), scalar(@{$tweek->{rows}}), 'the min band has a row for each mean row');
    done_with_server();
}

# --- the operator rule: both ways, and the models only for the operator ----------------------------------

{
    fresh();
    my ($local, $user, $oper) = ask_all(
        ['/health/history?range=day', %$LOCAL], ['/health/history?range=day', %$USER], ['/health/history?range=day', %$OPER],
    );
    my ($dl, $du, $do) = map { json_of($_) } ($local, $user, $oper);
    ok(exists $dl->{models}, 'the local operator gets the models');
    is($dl->{models}[0]{activity}, 'gemma-4-26B', 'the local operator gets the names of the models (the history: no phase, no step)');
    my $act_col = (grep { $dl->{fields}[$_] eq 'activity' } 0 .. $#{$dl->{fields}})[0];
    is($dl->{rows}[0][$act_col], 'gemma-4-26B decode', 'the local operator gets the activity in the rows');
    ok(!exists $du->{models}, 'a login without the role gets no models');
    is($du->{rows}[0][$act_col], undef, 'a login without the role gets the activity null');
    is(scalar(grep { defined $_->[$act_col] } @{$du->{rows}}), 0, 'a login without the role: no activity in any row');
    is(scalar(grep { defined $_->[$act_col] } @{$du->{min}}), 0, 'a login without the role: no activity in the min band either');
    ok(exists $do->{models}, 'a login with the aicli-operator role gets the models');
    is($do->{rows}[0][$act_col], 'gemma-4-26B decode', 'a login with the aicli-operator role gets the activity');
    my ($cnow_user, $cnow_oper) = ask_all(['/health/now', %$USER], ['/health/now', %$OPER]);
    is(json_of($cnow_user)->{now}[$act_col], undef, 'now: the login without the role gets activity null');
    is(json_of($cnow_oper)->{now}[$act_col], 'gemma-4-26B decode', 'now: the operator gets the activity');
    my ($cr_user) = ask_all(['/health/crashes', %$USER]);
    my $c = json_of($cr_user)->{crashes}[0];
    ok(defined $c, 'the crash is listed');
    is($c->{activity}, undef, 'the crash: no activity for a login without the role');
    my $lfi = (grep { $c->{last}{fields}[$_] eq 'activity' } 0 .. $#{$c->{last}{fields}})[0];
    is($c->{last}{rows}[0][$lfi], undef, 'the crash: no activity in its last 10 s either');
    done_with_server();
}

# --- a server with no health route (404): available false, the reason --------------------------------

{
    fresh(mode => '404');
    my ($r) = ask_all(['/health/now', %$LOCAL]);
    is(status_of($r), 200, 'a 404 is answered as available false, not as an error');
    my $d = json_of($r);
    is($d->{available} ? 1 : 0, 0, 'no health route: available is false');
    ok($d->{none}, 'no health route: none, the page hides the entry');
    like($d->{why}, qr/no health route/, 'no health route: the reason says so');
    done_with_server();
}

# --- no local server (the chat has no endpoint, or a tunnel's): available false, no request made ----------

{
    unlink $log;
    %health::cache = ();
    $ai::MAIN_ENDPOINT = undef;
    $port = ui::start(port => 0, bind => '127.0.0.1', token => $TOKEN);
    my ($r) = ask_all(['/health/now', %$LOCAL]);
    my $d = json_of($r);
    is($d->{available} ? 1 : 0, 0, 'no endpoint: available is false');
    like($d->{why}, qr/no inference server/, 'no endpoint: the reason says so');
    $ai::MAIN_ENDPOINT = 'tunnel:';
    %health::cache = ();
    my ($t) = ask_all(['/health/now', %$LOCAL]);
    is(json_of($t)->{available} ? 1 : 0, 0, 'a tunnel endpoint (a chat on a device): available is false');
    ui::stop();
}

# --- a server that hangs: the loop answers the others; the late page gets the last figures with their age ------

{
    fresh(hang_now_after => 1);
    my ($first) = ask_all(['/health/now', %$LOCAL]);
    is(json_of($first)->{available} ? 1 : 0, 1, 'before the hang: the figures are there');
    wait_for(1.2);   # the cache is old enough: the next ask goes to the server, which hangs
    my $t0 = Time::HiRes::time();
    my ($late, $crash) = ask_all(['/health/now', %$LOCAL], ['/health/crashes', %$LOCAL]);
    my $took = Time::HiRes::time() - $t0;
    my $dl = json_of($late);
    is(status_of($late), 200, 'a late server: the page is answered');
    is($dl->{available} ? 1 : 0, 1, 'a late server: the figures of before are still shown');
    cmp_ok($dl->{age}, '>=', 1, 'a late server: the figures carry their age (they are old)');
    is(status_of($crash), 200, 'a hanging server does not stop another route of the interface');
    cmp_ok($took, '<', 10, 'the answers came within the timeouts, the loop was not blocked');
    done_with_server();
}

# a server that hangs from its first request: the page gets an answer (no figures yet) at the timeout
{
    fresh(hang_now_after => 0);
    my $t0 = Time::HiRes::time();
    my ($r) = ask_all(['/health/now', %$LOCAL]);
    my $took = Time::HiRes::time() - $t0;
    is(json_of($r)->{available} ? 1 : 0, 0, 'a server that never answers: available false, no figures yet');
    ok(!json_of($r)->{none}, 'a server that never answers: the entry stays');
    unlike(json_of($r)->{why} // '', qr/127\.0\.0\.1|localhost|http:/, 'the reason does not name the server\'s address');
    like(json_of($r)->{why} // '', qr/did not answer/, 'a server that never answers: the reason says so');
    cmp_ok($took, '<', 5, 'a server that never answers: the answer comes at the timeout');
    done_with_server();
}

# --- nginx passes the roles on, and only from the login (the template, a grep) -------------------------

{
    open(my $fh, '<', $NGINX) or die "$NGINX: $!";
    my $t = do { local $/; <$fh> };
    close($fh);
    like($t, qr/auth_request_set \$aicli_roles \$upstream_http_x_roles;/, 'nginx takes the roles of the login from /auth/verify');
    like($t, qr/proxy_set_header X-Aicli-Roles \$aicli_roles;/, 'nginx sends the roles to the agent (a client cannot send its own)');
}

done_testing();
