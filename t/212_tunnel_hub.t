#!/usr/bin/perl
# the tunnel of the broker (remote_hub.pm, "The tunnel"), with no sockets: an agent's model request
# is queued, a host of its account takes it on a held poll, the host's pieces are read back by the
# agent from its byte offset, the end, a cancel, and the times (no host, a silent host, a read held)
use strict; use warnings;

use Test::More;
use FindBin;
use MIME::Base64 ();
use Digest::SHA ();
use JSON::XS ();
use lib "$FindBin::Bin/..";

use remote_hub;

my $J = JSON::XS->new->canonical(1)->utf8;

my %TOKEN = (
    chat  => 'chat-token-0123456789abcdef',   # an agent of acme that runs a chat
    host  => 'host-token-0123456789abcdef',   # acme's host (tag tunnel): it has the key
    other => 'other-token-0123456789abcdef',  # an agent of another account
    plain => 'plain-token-0123456789abcdef',  # an agent of acme with no tunnel tag
);
sub hash_of { return Digest::SHA::sha256_hex($_[0]) }
sub bearer { my ($n) = @_; return "Bearer $TOKEN{$n}" }

sub hub {
    return remote_hub->new(agents => {
        chat  => {tags => ['chat'], token_sha256 => hash_of($TOKEN{chat}), user => 'acme'},
        host  => {tags => ['tunnel'], token_sha256 => hash_of($TOKEN{host}), user => 'acme'},
        other => {tags => ['tunnel'], token_sha256 => hash_of($TOKEN{other}), user => 'globex'},
        plain => {tags => ['zigbee'], token_sha256 => hash_of($TOKEN{plain}), user => 'acme'},
    });
}

# a connection: what it was answered, in order
sub conn { my @got; return {got => \@got, send => sub { push @got, [@_] }} }

sub req {
    my ($who, $method, $path, $body) = @_;
    return {method => $method, path => $path, headers => {authorization => bearer($who)}, body => $body // ''};
}
sub post_request {
    my ($who, $body) = @_;
    return req($who, 'POST', '/agents/tunnel', $J->encode($body));
}
sub valid_request {
    return {method => 'POST', path => '/v1/chat/completions',
        headers => {'content-type' => 'application/json', 'accept' => 'text/event-stream',
            'anthropic-version' => '2023-06-01', authorization => 'Bearer not-for-the-host'},
        body => '{"model":"m","stream":true}'};
}
sub data_piece { my ($text) = @_; return $J->encode({data => MIME::Base64::encode_base64($text, '')}) }
sub read_at { my ($who, $id, $from) = @_; return req($who, 'GET', "/agents/tunnel/$id?from=$from") }
sub decode_answer { my ($c) = @_; my $a = $c->{got}[-1] or return undef; return $a->[0] == 200 ? $J->decode($a->[1]) : undef }

# no host of the account is connected: the request is refused now
{
    my $h = hub();
    my $c = conn();
    $h->http(post_request('chat', valid_request()), $c->{send}, 100);
    is($c->{got}[0][0], 503, "no host connected: the request is refused with 503");
    like($c->{got}[0][1], qr/no host/, "and says so");
}

# the happy path: a host takes the request on its held poll, the pieces come back, the end
{
    my $h = hub();
    my $host = conn();
    $h->http(req('host', 'GET', '/agents/tunnel/poll'), $host->{send}, 100);
    ok(!@{$host->{got}}, "the host's poll is held");

    my $c = conn();
    $h->http(post_request('chat', valid_request()), $c->{send}, 101);
    is($c->{got}[0][0], 200, "a model request from a chat is taken");
    my $id = $J->decode($c->{got}[0][1])->{id};
    like($id, qr/\A[0-9a-f]{24}\z/, "with a request id");

    is($host->{got}[0][0], 200, "the host's held poll gets the request");
    my $job = $J->decode($host->{got}[0][1]);
    is($job->{id}, $id, "the same id");
    is($job->{method}, 'POST', "the method");
    is($job->{path}, '/v1/chat/completions', "the path");
    is($job->{body}, '{"model":"m","stream":true}', "the body as sent");
    is_deeply($job->{headers}, {'content-type' => 'application/json', accept => 'text/event-stream',
        'anthropic-version' => '2023-06-01'}, "the headers the host may use; the agent's authorization is not passed on");

    my $r = conn();
    $h->http(read_at('chat', $id, 0), $r->{send}, 102);
    ok(!@{$r->{got}}, "a read with nothing yet is held");

    $h->http(req('host', 'POST', "/agents/tunnel/$id/data", data_piece("hello ")), $host->{send}, 103);
    is($host->{got}[-1][0], 200, "the host's piece is taken");
    is(decode_answer($r)->{next}, 6, "the held read gets the piece, with its end");
    is(MIME::Base64::decode_base64(decode_answer($r)->{data}), "hello ", "the first piece");
    ok(!decode_answer($r)->{done}, "not the end yet");

    # the agent reads from where it had: the next piece only
    my $r2 = conn();
    $h->http(read_at('chat', $id, 6), $r2->{send}, 104);
    ok(!@{$r2->{got}}, "a read from the end of what there is waits");
    $h->http(req('host', 'POST', "/agents/tunnel/$id/data", data_piece("world")), $host->{send}, 105);
    is(MIME::Base64::decode_base64(decode_answer($r2)->{data}), "world", "the next piece from the offset");

    # a read that comes late gets everything from its offset at once
    my $late = conn();
    $h->http(read_at('chat', $id, 0), $late->{send}, 106);
    is(MIME::Base64::decode_base64(decode_answer($late)->{data}), "hello world", "a late read from 0 gets it all");
    is(decode_answer($late)->{next}, 11, "and the byte count");

    my $done = $J->encode({done => 1, status => 200, headers => {'retry-after' => '3', 'x-other' => 'no'}});
    $h->http(req('host', 'POST', "/agents/tunnel/$id/data", $done), $host->{send}, 107);
    is($host->{got}[-1][0], 200, "the end is taken");
    my $end = conn();
    $h->http(read_at('chat', $id, 11), $end->{send}, 108);
    my $e = decode_answer($end);
    ok($e->{done}, "the read gets the end");
    is($e->{status}, 200, "with the provider's status");
    is_deeply($e->{headers}, {'retry-after' => '3'}, "the headers the agent needs, and no other");
    is($e->{data}, '', "no more data");
    my $gone = conn();
    $h->http(read_at('chat', $id, 11), $gone->{send}, 109);
    is($gone->{got}[0][0], 404, "the request is gone once its end was read");
}

# the host's own posts are checked: another host, a request that is over
{
    my $h = hub();
    my $host = conn();
    $h->http(req('host', 'GET', '/agents/tunnel/poll'), $host->{send}, 100);
    my $c = conn();
    $h->http(post_request('chat', valid_request()), $c->{send}, 101);
    my $id = $J->decode($c->{got}[0][1])->{id};
    my $other = conn();
    $h->http(req('other', 'POST', "/agents/tunnel/$id/data", data_piece("x")), $other->{send}, 102);
    is($other->{got}[0][0], 410, "a host that did not take the request: 410");
    my $plain = conn();
    $h->http(req('plain', 'GET', "/agents/tunnel/$id?from=0"), $plain->{send}, 102);
    is($plain->{got}[0][0], 404, "an agent that did not make the request cannot read it");
    $h->http(req('host', 'POST', "/agents/tunnel/$id/data", '{"data":"!!"}'), $host->{send}, 102);
    is($host->{got}[-1][0], 400, "a piece that is not base64 is refused");
}

# requests that are refused, before any host is asked
{
    my $h = hub();
    my $host = conn();
    $h->http(req('host', 'GET', '/agents/tunnel/poll'), $host->{send}, 100);
    my $check = sub {
        my ($body, $what, $code) = @_;
        my $c = conn();
        $h->http(post_request('chat', $body), $c->{send}, 101);
        is($c->{got}[0][0], $code, $what);
    };
    $check->({%{valid_request()}, path => '/etc/passwd'}, "a path that is not /v1/: 400", 400);
    $check->({%{valid_request()}, path => '/v1/../etc'}, "a path with .. : 400", 400);
    $check->({%{valid_request()}, method => 'PUT'}, "a method that is not GET or POST: 400", 400);
    $check->({%{valid_request()}, body => ['not', 'a', 'string']}, "a body that is not a string: 400", 400);
    $check->({%{valid_request()}, body => 'x' x ($remote_hub::TUNNEL_BODY + 1)}, "a body too big: 413", 413);
    my $c = conn();
    $h->http({method => 'POST', path => '/agents/tunnel', headers => {authorization => bearer('host')},
        body => $J->encode(valid_request())}, $c->{send}, 101);
    is($c->{got}[0][0], 200, "a host may make a request too (the same account)");
    my $p = conn();
    $h->http(req('plain', 'GET', '/agents/tunnel/poll'), $p->{send}, 101);
    is($p->{got}[0][0], 403, "an agent with no tunnel tag cannot take requests");
    # another account's request is never given to acme's host: its held poll gets nothing
    $h->http(req('host', 'GET', '/agents/tunnel/poll'), $host->{send}, 102);
    my $before = @{$host->{got}};
    my $o = conn();
    $h->http(req('other', 'POST', '/agents/tunnel', $J->encode(valid_request())), $o->{send}, 103);
    is($o->{got}[0][0], 200, "globex's request is queued for its own host (the other agent itself)");
    is(scalar @{$host->{got}}, $before, "acme's host is not given globex's request");
}

# a cancel by the agent: the host's next piece is refused with 410, and the reader gets the end
{
    my $h = hub();
    my $host = conn();
    $h->http(req('host', 'GET', '/agents/tunnel/poll'), $host->{send}, 100);
    my $c = conn();
    $h->http(post_request('chat', valid_request()), $c->{send}, 101);
    my $id = $J->decode($c->{got}[0][1])->{id};
    my $r = conn();
    $h->http(read_at('chat', $id, 0), $r->{send}, 102);
    my $cancel = conn();
    $h->http(req('chat', 'DELETE', "/agents/tunnel/$id"), $cancel->{send}, 103);
    is($cancel->{got}[0][0], 200, "the agent cancels its request");
    my $e = decode_answer($r);
    ok($e->{done}, "the reader gets the end");
    is($e->{error}, 'cancelled by the agent', "with the reason");
    # the host learns of it on its poll (its provider may be silent): {"cancel": [ids]}
    my $hc = conn();
    $h->http(req('host', 'GET', '/agents/tunnel/poll'), $hc->{send}, 104);
    is($hc->{got}[0][0], 200, "the host's next poll is answered at once");
    is_deeply($J->decode($hc->{got}[0][1]), {cancel => [$id]}, "with the cancelled request");
    $h->http(req('host', 'POST', "/agents/tunnel/$id/data", data_piece("late")), $host->{send}, 104);
    is($host->{got}[-1][0], 410, "a piece of it is refused with 410");
}

# the times: a request no host takes, a host that goes silent, a held read that ends
{
    my $h = hub();
    $h->{seen}{host} = 100;   # the host was polled, but has no poll held now
    my $c = conn();
    $h->http(post_request('chat', valid_request()), $c->{send}, 100);
    is($c->{got}[0][0], 200, "the host was seen lately: the request is queued");
    my $id = $J->decode($c->{got}[0][1])->{id};
    my $r = conn();
    $h->http(read_at('chat', $id, 0), $r->{send}, 150);
    $h->tick(100 + $remote_hub::TUNNEL_WAIT - 1);
    ok(!@{$r->{got}}, "before the wait is over, nothing");
    $h->tick(100 + $remote_hub::TUNNEL_WAIT);
    like(decode_answer($r)->{error} // '', qr/no host took the request/, "a request no host took ends in a minute");
    ok(decode_answer($r)->{done}, "as an end");
}
{
    my $h = hub();
    my $host = conn();
    $h->http(req('host', 'GET', '/agents/tunnel/poll'), $host->{send}, 100);
    my $c = conn();
    $h->http(post_request('chat', valid_request()), $c->{send}, 100);
    my $id = $J->decode($c->{got}[0][1])->{id};
    my $r = conn();
    $h->http(read_at('chat', $id, 0), $r->{send}, 100);
    $h->tick(100 + $remote_hub::POLL_WAIT);
    is($r->{got}[-1][0], 204, "a held read ends with 204 when nothing came: the agent asks again");
    # the agent's reads do not keep a silent host alive: only the host's own pieces do
    my $silent = conn();
    $h->http(read_at('chat', $id, 0), $silent->{send}, 100 + $remote_hub::TUNNEL_IDLE - 1);
    $h->tick(100 + $remote_hub::TUNNEL_IDLE);
    like(decode_answer($silent)->{error} // '', qr/did not answer/, "a host silent for two minutes ends the request");
}

# the answer is capped, and an answer nobody reads is dropped in time
{
    my $h = hub();
    my $host = conn();
    $h->http(req('host', 'GET', '/agents/tunnel/poll'), $host->{send}, 100);
    my $c = conn();
    $h->http(post_request('chat', valid_request()), $c->{send}, 100);
    my $id = $J->decode($c->{got}[0][1])->{id};
    local $remote_hub::TUNNEL_MAX = 10;
    my $big = conn();
    $h->http(req('host', 'POST', "/agents/tunnel/$id/data", data_piece("x" x 11)), $big->{send}, 101);
    is($big->{got}[-1][0], 413, "an answer past the cap is refused with 413");
    my $r = conn();
    $h->http(read_at('chat', $id, 0), $r->{send}, 102);
    like(decode_answer($r)->{error} // '', qr/too big/, "and the agent is told why");
    # an ended request that nobody reads is dropped once its keep time is over
    my $c2 = conn();
    my $hp = conn();
    $h->http(req('host', 'GET', '/agents/tunnel/poll'), $hp->{send}, 200);
    $h->http(post_request('chat', valid_request()), $c2->{send}, 200);
    my $id2 = $J->decode($c2->{got}[0][1])->{id};
    $h->http(req('host', 'POST', "/agents/tunnel/$id2/data", $J->encode({done => 1, status => 200})), $hp->{send}, 201);
    ok(exists $h->{tunnels}{$id2}, "an ended request is kept for its agent");
    $h->tick(201 + $remote_hub::TUNNEL_KEEP - 1);
    ok(exists $h->{tunnels}{$id2}, "until its keep time is over");
    $h->tick(201 + $remote_hub::TUNNEL_KEEP);
    ok(!exists $h->{tunnels}{$id2}, "and then it is dropped");
}

done_testing();
