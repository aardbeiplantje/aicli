package health;
# The health panel's figures: the inference server's health routes (GET /v1/health/now, /v1/health/history, /v1/health/crashes),
# asked for the logged-in pages through the web interface (ui.pm's /health/now, /health/history, /health/crashes). One cache is
# shared by all pages: now is asked at most once a second, a history every 10 seconds, the crashes once a minute, and only while
# some page asks. A request that waits for the server waits on the loop (loop::http, a timeout of $TIMEOUT seconds, and a timer
# that answers the waiter with the last figures and their age when the server is late). The server is the chat endpoint's
# (ai::MAIN_ENDPOINT); with none (or a tunnel's), or a server with no health route (404), the answer is available false, with
# the reason, and none true: the page hides the panel's menu entry. A server that is only late or away has no none: the entry stays.
# What the server says about the models that run (the activity text) goes out to the operator only: the local operator, or a login
# whose roles have aicli-operator. The rest get the rows with activity null and no "models", cut here, not in the page.

use strict; use warnings;
no warnings 'once';

use Time::HiRes ();
use POSIX ();
use JSON::XS ();

our $TIMEOUT    = 5;     # seconds a request waits for the server's answer (and the page's late time)
our $NOW_EVERY  = 1;     # seconds between two asks of the server for the figures now
our %HIST_EVERY = ('10m' => 10, day => 60, week => 300); # seconds between two asks for one range's history (a week costs the server about 70 ms)
our $CRASH_EVERY = 60;   # seconds between two asks for the crashes
our $MAX_ROWS   = 3000;  # the most rows a history asks for (the server raises the step to fit)
our %RANGE = (            # span in seconds and the step of the buckets (the page's buttons)
    '10m'  => {span => 600,    step => 1},
    'day'  => {span => 86400,  step => 60},
    'week' => {span => 604800, step => 600},
);

our $LIVE_LEASE = 45;    # seconds a page's lease lasts after its ask (the page asks every 30 s while its tab is visible)
our $LIVE_STEP  = 0.5;   # seconds of one bucket of the live line
our $LIVE_KEEP  = 20;    # buckets the live line keeps and gives at once (10 s)
our $LIVE_EVERY = 1;     # seconds between two asks of the server for samples while a lease holds
our $LIVE_FIRST = 10;    # seconds of samples the first ask takes (and after a gap longer than this)

our %cache; # key => {data, pub, at, why, started, busy, waiters => [...]}; keys: now, crashes, history:RANGE
our %lease; # the live line: key (the account, '' for the local operator) => the time its lease ends
our %live = (busy => 0, timer => 0, last => undef, cur => undef, ring => [], waiters => [], why => undef, none => 0);

sub valid_range { my ($r) = @_; return defined $r && exists $RANGE{$r} ? 1 : 0 }

# the server's address, or undef when there is none to ask (no chat endpoint, or a tunnel: a chat on a device)
sub base {
    my $e = $ai::MAIN_ENDPOINT;
    return undef unless defined $e and length $e and $e !~ m{\Atunnel:}i;
    $e =~ s{/+\z}{};
    return $e;
}

sub _entry {
    my ($key) = @_;
    return $cache{$key} //= {data => undef, pub => undef, at => undef, why => undef, started => 0, busy => 0, waiters => []};
}

# a request of the page: answered now from the cache when it is fresh enough, else when the server answers (or the timeout)
sub request {
    my ($cn, $what, $range, $operator) = @_;
    my $key = $what eq 'history' ? "history:$range" : $what;
    my $every = $what eq 'now' ? $NOW_EVERY : $what eq 'history' ? $HIST_EVERY{$range} : $CRASH_EVERY;
    return ui::_json($cn, 200, {available => \0, none => \1, why => 'no inference server to ask: the chat has no endpoint (AI_LOCAL_SERVER)'})
        unless defined base();
    my $e = _entry($key);
    my $now = Time::HiRes::time();
    if (!$e->{busy} and $now - $e->{started} >= $every) {
        _fetch($key, $what, $range);
    }
    # not asked for now (the figures are fresh enough): answered from the cache. The fetch may have answered at once (then busy is off)
    return _send($cn, $key, $operator) unless $e->{busy};
    my $w = {cn => $cn, key => $key, operator => $operator, done => 0};
    push @{$e->{waiters}}, $w;
    loop::timer($TIMEOUT, sub {
        return if $w->{done};
        $w->{done} = 1;
        @{$e->{waiters}} = grep {$_ != $w} @{$e->{waiters}};
        _send($cn, $key, $operator);
    });
    return;
}

# GET and POST /health/share, for the operator (ui.pm checks it): the percentage of the GPU the inference server may use (its
# /v1/gpu/share), asked, or set when $percent is given. Not cached. available false: a server without the route (404) or started
# without its library (503), or one that does not answer: the page hides the slider, or says why a change did not take.
sub share {
    my ($cn, $percent) = @_;
    my $base = base();
    return ui::_json($cn, 200, {available => \0, why => 'no inference server to ask'}) unless defined $base;
    loop::http(
        (defined $percent ? (method => 'post', data => $::JSON->encode({percent => 0 + $percent}), headers => ['Content-Type: application/json'])
                          : (method => 'get')),
        url => "$base/v1/gpu/share", timeout => 30, connect_timeout => 2, # (a picture's step can hold the answer for many seconds)
        proxy => '',
        on_done => sub {
            my ($req) = @_;
            return if !$cn or $cn->{closed};
            my $code = $req->{code} // 0;
            my $d = eval {$::JSON->decode($req->{body} // '')};
            return ui::_json($cn, 200, {available => \1, percent => $d->{percent}})
                if $code == 200 and ref $d eq 'HASH' and defined $d->{percent};
            my $why = ref $d eq 'HASH' && ref $d->{error} eq 'HASH' ? $d->{error}{message} : undef;
            $why //= $code ? "the inference server answered $code" : 'the inference server did not answer: '.($req->{error} // 'no answer');
            return ui::_json($cn, 200, {available => \0, why => $why});
        },
    );
    return;
}

sub _fetch {
    my ($key, $what, $range) = @_;
    my $e = _entry($key);
    my $base = base() or return;
    my $url = "$base/v1/health/now";
    if ($what eq 'history') {
        my $t = Time::HiRes::time();
        my $r = $RANGE{$range};
        $url = sprintf('%s/v1/health/history?since=%.3f&until=%.3f&step=%d&max=%d', $base, $t - $r->{span}, $t, $r->{step}, $MAX_ROWS);
    } elsif ($what eq 'crashes') {
        $url = "$base/v1/health/crashes";
    }
    $e->{started} = Time::HiRes::time();
    $e->{busy} = 1;
    loop::http(
        method => 'get', url => $url, timeout => $TIMEOUT, connect_timeout => 2,
        proxy => '', # the server is local: no proxy
        on_done => sub {
            my ($req) = @_;
            _fetched($key, $base, $req);
        },
    );
    return;
}

sub _fetched {
    my ($key, $base, $req) = @_;
    my $e = _entry($key);
    $e->{busy} = 0;
    my $code = $req->{code} // 0;
    $e->{none} = 0;
    my $d = $code == 200 ? eval {$::JSON->decode($req->{body} // '')} : undef;
    if (ref $d eq 'HASH') {
        $e->{data} = $d;
        $e->{pub}  = _public($d);
        $e->{at}   = Time::HiRes::time();
        $e->{why}  = undef;
    } elsif ($code == 404) {
        $e->{data} = $e->{pub} = undef;
        $e->{none} = 1;
        $e->{why}  = "the inference server has no health route: it is not rocm-inference";
    } elsif ($code) {
        $e->{why} = "the inference server answered $code";
    } else {
        $e->{why} = "the inference server did not answer: ".($req->{error} // 'no answer');
    }
    my @waiting = grep {!$_->{done}} @{$e->{waiters}};
    $e->{waiters} = [];
    for my $w (@waiting) {
        $w->{done} = 1;
        _send($w->{cn}, $w->{key}, $w->{operator});
    }
    return;
}

# the figures for the pages that may not see the models: a copy with the activity column null, no models, no crash activity
sub _public {
    my ($d) = @_;
    my $copy = $::JSON->decode($::JSON->encode($d));
    delete $copy->{models};
    my $fi = _index($copy->{fields}, 'activity');
    if (defined $fi) {
        _blank($copy->{now}, $fi) if ref $copy->{now} eq 'ARRAY';
        _blank($_, $fi) for grep {ref eq 'ARRAY'} map {ref $copy->{$_} eq 'ARRAY' ? @{$copy->{$_}} : ()} qw(rows min max);
    }
    for my $c (ref $copy->{crashes} eq 'ARRAY' ? @{$copy->{crashes}} : ()) {
        next unless ref $c eq 'HASH';
        $c->{activity} = undef if exists $c->{activity};
        my $l = $c->{last};
        next unless ref $l eq 'HASH' and ref $l->{rows} eq 'ARRAY';
        my $li = _index($l->{fields}, 'activity');
        next unless defined $li;
        _blank($_, $li) for grep {ref eq 'ARRAY'} @{$l->{rows}};
    }
    return $copy;
}

# a row's column (undef when the field list has none)
sub _index {
    my ($fields, $name) = @_;
    return undef unless ref $fields eq 'ARRAY';
    for my $i (0 .. $#$fields) { return $i if defined $fields->[$i] and $fields->[$i] eq $name }
    return undef;
}

# a row (an array of values, or a list of rows: the rows of a history are rows of rows, a single row is not) with one column null
sub _blank {
    my ($row, $i) = @_;
    return unless ref $row eq 'ARRAY';
    # a list of rows (each an array): blank the column in each; a single row has plain values
    if (@$row and ref $row->[0] eq 'ARRAY') { _blank($_, $i) for @$row; return }
    $row->[$i] = undef if $i <= $#$row;
    return;
}

# what goes to a page: the figures (their age in seconds, and the last failure while the figures are old), or available false
sub _send {
    my ($cn, $key, $operator) = @_;
    return if !$cn or $cn->{closed};
    my $e = _entry($key);
    if (!defined $e->{pub}) {
        return ui::_json($cn, 200, {available => \0, ($e->{none} ? (none => \1) : ()), why => $e->{why} // 'no answer from the inference server yet'});
    }
    my $src = $operator ? $e->{data} : $e->{pub};
    my $age = Time::HiRes::time() - $e->{at};
    my %out = (%$src, available => \1, age => 0 + sprintf('%.3f', $age));
    $out{why} = $e->{why} if defined $e->{why};
    return ui::_json($cn, 200, \%out);
}


# --- the live line under the message box: the GPU load, temperature and power of the last 10 s ----------------------------

# A page asks GET /health/live (its lease, and the last buckets) when its tab is visible and the line is on, then every 30 s.
# While a lease holds, the server is asked once a second for its raw samples since the last one (one request at a time, the
# first one the last 10 s). The samples make half-second buckets, aligned to the clock; a bucket goes out once it is complete, as
# one event "hw" to the pages with a lease. The event has no id and is not kept (a page that resumes gets what was kept, as
# before). No lease: no timer and no request.

sub _lease_key { my ($acct) = @_; return defined $acct ? $acct : '' }

# does a lease hold for a key now (the expired leases are dropped)
sub _holds {
    my ($key) = @_;
    _holds_any();
    return exists $lease{$key} ? 1 : 0;
}
sub _holds_any {
    my $now = Time::HiRes::time();
    delete $lease{$_} for grep {$lease{$_} <= $now} keys %lease;
    return %lease ? 1 : 0;
}

# GET /health/live: the page's lease, then its answer with the last buckets (the server is asked now)
sub live {
    my ($cn, $acct) = @_;
    return ui::_json($cn, 200, {available => \0, none => \1, why => 'no inference server to ask: the chat has no endpoint (AI_LOCAL_SERVER)'})
        unless defined base();
    $lease{_lease_key($acct)} = Time::HiRes::time() + $LIVE_LEASE;
    _start();
    return _live_send($cn) unless _poll();
    my $w = {cn => $cn, done => 0};
    push @{$live{waiters}}, $w;
    loop::timer($TIMEOUT, sub {
        return if $w->{done};
        $w->{done} = 1;
        @{$live{waiters}} = grep {$_ != $w} @{$live{waiters}};
        _live_send($cn);
    });
    return;
}

# the timer of the samples: one at a time, and only while some lease holds
sub _start {
    return if $live{timer};
    $live{timer} = 1;
    loop::timer($LIVE_EVERY, \&_tick);
    return;
}
sub _tick {
    $live{timer} = 0;
    return unless _holds_any();
    _poll() unless $live{busy};
    _start();
    return;
}

# asks the server for the samples since the last one; 0 when there is no server to ask
sub _poll {
    my $base = base();
    if (!defined $base) {
        $live{why} = 'no inference server to ask: the chat has no endpoint (AI_LOCAL_SERVER)';
        return 0;
    }
    return 1 if $live{busy};
    my $now = Time::HiRes::time();
    my $since = defined $live{last} && $live{last} > $now - $LIVE_FIRST ? $live{last} : $now - $LIVE_FIRST;
    $live{busy} = 1;
    loop::http(
        method => 'get', url => sprintf('%s/v1/health/history?step=0&since=%.3f', $base, $since),
        timeout => $TIMEOUT, connect_timeout => 2,
        proxy => '', # the server is local: no proxy
        on_done => sub {
            my ($req) = @_;
            _polled($req);
        },
    );
    return 1;
}

sub _polled {
    my ($req) = @_;
    $live{busy} = 0;
    my $code = $req->{code} // 0;
    my $d = $code == 200 ? eval {$::JSON->decode($req->{body} // '')} : undef;
    if (ref $d eq 'HASH' and ref $d->{rows} eq 'ARRAY') {
        $live{none} = 0;
        $live{why}  = undef;
        _samples($d);
    } elsif ($code == 404) {
        $live{none} = 1;
        $live{why}  = "the inference server has no health route: it is not rocm-inference";
    } elsif ($code) {
        $live{why} = "the inference server answered $code";
    } else {
        $live{why} = "the inference server did not answer: ".($req->{error} // 'no answer');
    }
    my @waiting = grep {!$_->{done}} @{$live{waiters}};
    $live{waiters} = [];
    for my $w (@waiting) {
        $w->{done} = 1;
        _live_send($w->{cn});
    }
    return;
}

# the rows of an answer: the samples after the last one, in order, each into its bucket
sub _samples {
    my ($d) = @_;
    my %at = map {$_ => _index($d->{fields}, $_)} qw(t gpu_busy gpu_c power_w throttle);
    return unless defined $at{t};
    my $num = sub {
        my ($r, $k) = @_;
        my $i = $at{$k};
        return undef unless defined $i;
        my $v = $r->[$i];
        return defined $v && $v =~ m/\A-?[0-9.]+\z/ ? 0 + $v : undef;
    };
    my @rows = sort {$a->[$at{t}] <=> $b->[$at{t}]}
        grep {ref eq 'ARRAY' and defined $_->[$at{t}] and $_->[$at{t}] =~ m/\A[0-9.]+\z/} @{$d->{rows}};
    for my $r (@rows) {
        my $t = 0 + $r->[$at{t}];
        next if defined $live{last} and $t <= $live{last};
        $live{last} = $t;
        _sample({t => $t, load => $num->($r, 'gpu_busy'), gpu_c => $num->($r, 'gpu_c'), power_w => $num->($r, 'power_w'),
            throttle => $num->($r, 'throttle')});
    }
    return;
}

# one sample into its bucket: a bucket that a later sample leaves is complete, and goes out
sub _sample {
    my ($s) = @_;
    my $start = POSIX::floor($s->{t} / $LIVE_STEP) * $LIVE_STEP;
    if (!$live{cur} or $live{cur}{start} != $start) {
        _close();
        $live{cur} = {start => $start, n => {}, sum => {}, thr => 0};
    }
    my $c = $live{cur};
    for my $k (qw(load gpu_c power_w)) {
        next unless defined $s->{$k};
        $c->{sum}{$k} += $s->{$k};
        $c->{n}{$k}++;
    }
    $c->{thr} |= int($s->{throttle} // 0);
    return;
}

# the current bucket is complete: its means (undef for no value: a gap) and the OR of its throttle bits
sub _close {
    my $c = $live{cur} or return;
    $live{cur} = undef;
    my %pt = (t => 0 + sprintf('%.1f', $c->{start}), throttle => $c->{thr});
    for my $k (qw(load gpu_c power_w)) {
        $pt{$k} = $c->{n}{$k} ? 0 + sprintf('%.1f', $c->{sum}{$k} / $c->{n}{$k}) : undef;
    }
    push @{$live{ring}}, \%pt;
    shift @{$live{ring}} while @{$live{ring}} > $LIVE_KEEP;
    _hw_send(\%pt);
    return;
}

# the bucket to the pages with a lease, through the interface's queue; it is not kept for a resumed page
sub _hw_send {
    my ($pt) = @_;
    my $msg = "event: hw\ndata: ".$::JSON->encode($pt)."\n\n";
    for my $c (@{[@ui::clients]}) {
        next unless _holds(_lease_key($c->{account}));
        ui::_queue($c, $msg);
    }
    return;
}

# the answer of the live line: the last buckets, or available false (with the reason; none when there is no health route)
sub _live_send {
    my ($cn) = @_;
    return if !$cn or $cn->{closed};
    if (!@{$live{ring}}) {
        return ui::_json($cn, 200, {available => \0, ($live{none} ? (none => \1) : ()), why => $live{why} // 'no answer from the inference server yet'});
    }
    my %out = (available => \1, points => [@{$live{ring}}], step => 0 + $LIVE_STEP, lease => 0 + $LIVE_LEASE,
        now => 0 + sprintf('%.3f', Time::HiRes::time()));
    $out{why} = $live{why} if defined $live{why};
    return ui::_json($cn, 200, \%out);
}

1;
