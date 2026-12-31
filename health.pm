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

our %cache; # key => {data, pub, at, why, started, busy, waiters => [...]}; keys: now, crashes, history:RANGE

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

1;
