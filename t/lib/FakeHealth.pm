package FakeHealth;
# An inference server's health routes, in a forked child, for the health panel (health.pm): GET /v1/health/now, /v1/health/history
# and /v1/health/crashes answer the contract (ARCHITECTURE/contract: the fields in order, the rows, the min and max, the models, the
# crashes) with invented but plausible figures. Each connection is a child of its own, so a request that hangs does not hold the
# others. Every request is logged (a line "GET PATH") in the log file, so a test counts what reached the server.
# Options: log => FILE; mode => 'ok' (the default), '404' (no health route at all: every path answers 404), 'hang_now_after' => N
# (the now route answers N times, then hangs: the connection is kept open for 30 s), gpu_busy => N (the load of every sample is N;
# 'none' for no value: for the live line's tests).

use strict; use warnings;

use IO::Socket::INET ();
use JSON::XS ();
use POSIX ();
use Time::HiRes ();

our @FIELDS = qw(t cpu_c gpu_c soc_c power_w gpu_w cores_w gpu_busy gpu_mhz mem_mhz cpu_busy mem_avail mem_total gtt_used throttle ssd_c read_ms activity);
my $JSON = JSON::XS->new->canonical;
my $pid;

# start(%o): the port of the server (on 127.0.0.1)
sub start {
    my (%o) = @_;
    my $srv = IO::Socket::INET->new(Listen => 16, LocalAddr => '127.0.0.1', LocalPort => 0, ReuseAddr => 1)
        or die "cannot listen: $!\n";
    my $port = $srv->sockport();
    $pid = fork() // die "fork: $!\n";
    if (!$pid) {
        POSIX::setsid();
        $SIG{PIPE} = 'IGNORE';
        $SIG{CHLD} = 'IGNORE';
        while (my $c = $srv->accept()) {
            my $kid = fork();
            if (defined $kid and !$kid) {
                close($srv);
                eval {serve($c, \%o)};
                close($c);
                POSIX::_exit(0);
            }
            close($c);
        }
        POSIX::_exit(0);
    }
    close($srv);
    return $port;
}

sub stop {
    return unless $pid;
    kill('TERM', -$pid, $pid);
    waitpid($pid, 0);
    $pid = undef;
    return;
}

sub _log {
    my ($file, $line) = @_;
    return unless defined $file;
    open(my $fh, '>>', $file) or return;
    print {$fh} "$line\n";
    close($fh);
    return;
}

sub _count {
    my ($file, $what) = @_;
    return 0 unless defined $file and open(my $fh, '<', $file);
    my $n = grep {/\A\Q$what\E\z/} map {chomp; $_} <$fh>;
    close($fh);
    return $n;
}

sub serve {
    my ($c, $o) = @_;
    my $line = <$c>;
    return unless defined $line;
    my ($method, $path) = $line =~ m{\A(\S+)\s+(\S+)};
    my $len = 0;
    while (defined(my $h = <$c>)) { last if $h =~ m/\A\r?\n\z/; $len = $1 if $h =~ m/\AContent-Length:\s*(\d+)/i }
    my $in = '';
    read($c, $in, $len) if $len;
    my ($p, $q) = split /\?/, ($path // '/'), 2;
    $q //= '';
    my %a = map { my ($k, $v) = split /=/, $_, 2; ($k => $v // '') } split /&/, $q;
    _log($o->{log}, "$method $p");
    my ($code, $body) = (200, '');
    if (($o->{mode} // 'ok') eq '404') {
        ($code, $body) = (404, "not found\n");
    } elsif ($p eq '/v1/health/now') {
        if (defined $o->{hang_now_after} and _count($o->{log}, 'GET /v1/health/now') > $o->{hang_now_after}) {
            sleep 30; # the request is late: the server keeps the connection and says nothing
            return;
        }
        $body = $JSON->encode(_now($o));
    } elsif ($p eq '/v1/health/history') {
        my $until = $a{until} // Time::HiRes::time();
        # step 0: the raw samples (5 a second) from the given time up to now (the live line's asks)
        $body = $JSON->encode(defined $a{step} && $a{step} eq '0'
            ? _raw($a{since} // 0, $until, $o)
            : _history($a{since} // 0, $until, $a{step} // 0, $o));
    } elsif ($p eq '/v1/gpu/share') {
        # the share is kept in a file beside the log (a child process answers each request); share => 'off': started without the library
        my $f = "$o->{log}.share";
        if (($o->{share} // '') eq 'off') {
            ($code, $body) = (503, $JSON->encode({error => {message => 'the GPU share cannot be set'}}));
        } else {
            if ($method eq 'POST') { open(my $w, '>', $f) or die "$f: $!\n"; print {$w} $JSON->decode($in)->{percent}; close($w) }
            my $v = 100;
            if (open(my $r, '<', $f)) { $v = <$r>; close($r) }
            $body = $JSON->encode({object => 'gpu.share', percent => 0 + $v});
        }
    } elsif ($p eq '/v1/health/crashes') {
        $body = $JSON->encode(_crashes());
    } else {
        ($code, $body) = (404, "not found\n");
    }
    print {$c} "HTTP/1.1 $code ".($code == 200 ? 'OK' : 'Not Found')."\r\nContent-Type: application/json\r\n"
        ."Content-Length: ".length($body)."\r\nConnection: close\r\n\r\n$body";
    return;
}

# the figures of one sample at time t: a daily swing (about 13751 s a radian: one cycle a day), a throttle episode of 40 s every
# 90 min
sub _row {
    my ($t, $o) = @_;
    $o //= {};
    my $busy = !defined $o->{gpu_busy} ? sprintf('%.1f', 35 + 25 * sin($t / 13751)) + 0
        : $o->{gpu_busy} eq 'none' ? undef
        : $o->{gpu_busy} eq 'wave' ? sprintf('%.1f', 50 + 45 * sin($t / 2)) + 0 # a load that moves within seconds
        : $o->{gpu_busy} + 0;
    # 8 is the power limit (normal under load); every third episode also has 1 + 16: prochot and the core's heat
    my $thr = 0 + ((int($t / 900) % 6 == 2 && int($t) % 900 < 40) ? (8 | (int($t / 5400) % 3 == 0 ? 17 : 0)) : 0);
    return [
        sprintf('%.3f', $t) + 0,
        sprintf('%.1f', 58 + 5 * sin($t / 13751)) + 0,                       # cpu_c
        sprintf('%.1f', 61 + 7 * sin($t / 13751)) + 0,                       # gpu_c
        sprintf('%.1f', 44.5 + 1.5 * sin($t / 4000)) + 0,                    # soc_c
        sprintf('%.1f', 80 + 16 * sin($t / 13751)) + 0,                      # power_w
        sprintf('%.1f', 52 + 14 * sin($t / 13751)) + 0,                      # gpu_w
        sprintf('%.1f', 18 + 3 * sin($t / 1600)) + 0,                        # cores_w
        $busy,                                                               # gpu_busy
        2900 + int(400 * sin($t / 1500)),                                    # gpu_mhz
        1000,                                                                # mem_mhz
        sprintf('%.1f', 14 + 10 * sin($t / 1200)) + 0,                       # cpu_busy
        0 + sprintf('%d', 96_000_000_000 - 2_000_000_000 * sin($t / 4000)),  # mem_avail
        137_438_953_472,                                                     # mem_total
        0 + sprintf('%d', 9_000_000_000 + 1_000_000_000 * sin($t / 5000)),   # gtt_used
        $thr,                                                                # throttle
        sprintf('%.1f', 38 + 2 * sin($t / 1300)) + 0,                        # ssd_c
        3 + int(2 * sin($t / 90) + 2),                                       # read_ms
        'gemma-4-26B decode',                                                # activity
    ];
}

sub _now {
    my ($o) = @_;
    my $t = Time::HiRes::time();
    return {
        object => 'health', fields => [@FIELDS], now => _row($t, $o), rate_hz => 5,
        saving => \1, saving_note => 'the figures go to the disk every 10 s', boot => 'bootfake01', since => $t - 3600,
    };
}

# rows per bucket: a mean, and min and max; a gap of 40 s where the machine was off (a gap in the line)
# the raw samples from $since to $until, 5 a second, on the 0.2 s grid
sub _raw {
    my ($since, $until, $o) = @_;
    my @rows;
    for (my $t = POSIX::ceil($since * 5) / 5; $t <= $until; $t += 0.2) { push @rows, _row($t, $o) }
    return {object => 'health.history', step => 0, fields => [@FIELDS], rows => \@rows};
}

sub _history {
    my ($since, $until, $step, $o) = @_;
    $step ||= 1;
    my (@rows, @min, @max);
    my $n = int(($until - $since) / $step);
    for my $k (0 .. $n - 1) {
        my $t0 = $since + $k * $step;
        next if $t0 > $until - 1 or ($t0 > $until - 200 and $t0 < $until - 160); # a gap
        push @rows, _row($t0, $o);
        push @min, [map { defined $_ && /\A-?[0-9.]+\z/ ? $_ - 1.5 : $_ } @{$rows[-1]}];
        push @max, [map { defined $_ && /\A-?[0-9.]+\z/ ? $_ + 1.5 : $_ } @{$rows[-1]}];
    }
    return {
        object => 'health.history', step => $step, fields => [@FIELDS], rows => \@rows, min => \@min, max => \@max,
        models => [{from => $since, to => $until, activity => 'gemma-4-26B'}], # the history's names: no phase, no step
    };
}

sub _crashes {
    my $t = Time::HiRes::time() - 7200;
    my @last = map { _row($t - 10 + $_ * 0.2) } 0 .. 49;
    return {
        object => 'health.crashes',
        crashes => [{id => 'c2', t => $t, started => $t + 45, kind => 'machine', activity => 'flux2-dev job step 7/28',
            last => {fields => [@FIELDS], rows => \@last}}],
    };
}

1;
