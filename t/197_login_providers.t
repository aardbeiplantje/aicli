#!/usr/bin/perl
# The login page shows a sign-in button only for the providers set up on the server: auth.pl's
# GET /auth/providers says which ones (no secret, no address), and the page's markup starts with the
# buttons hidden. The route is public (nginx's /auth/ has no login gate).
use strict; use warnings;

use Test::More;
use FindBin;
use Crypt::OpenSSL::RSA ();
use JSON::XS ();

require "$FindBin::Bin/../auth.pl";
no strict 'vars'; no warnings 'once';

my $rsa = Crypt::OpenSSL::RSA->generate_key(2048);
my $NOW = 1_800_000_000;

sub providers_now {
    my $r = handle($rsa, parse_request("GET /auth/providers HTTP/1.1\r\nHost: ai.example.test\r\n\r\n"), $NOW);
    return $r;
}

# --- the route: which sign-ins are set up -------------------------------------------------------
my %cases = (
    'none'   => { google => '', github => '',    want => { google => 0, github => 0 } },
    'google' => { google => 'g-client', github => '', want => { google => 1, github => 0 } },
    'github' => { google => '', github => 'gh-app', want => { google => 0, github => 1 } },
    'both'   => { google => 'g-client', github => 'gh-app', want => { google => 1, github => 1 } },
);
for my $name (sort keys %cases) {
    my $c = $cases{$name};
    local $ENV{AI_AUTH_GOOGLE_CLIENT_ID} = $c->{google};
    local $ENV{AI_AUTH_GOOGLE_SECRET}    = $c->{google} ? 'g-secret' : '';
    local $ENV{AI_AUTH_GOOGLE_REDIRECT}  = $c->{google} ? 'https://ai.example.test/auth/google/callback' : '';
    local $ENV{AI_AUTH_GITHUB_CLIENT_ID} = $c->{github};
    local $ENV{AI_AUTH_GITHUB_SECRET}    = $c->{github} ? 'gh-secret' : '';
    local $ENV{AI_AUTH_GITHUB_REDIRECT}  = $c->{github} ? 'https://ai.example.test/auth/github/callback' : '';

    my $r = providers_now();
    is($r->[0], 200, "providers ($name): answers 200");
    my ($ct) = map { $_->[1] } grep { $_->[0] eq 'Content-Type' } @{ $r->[1] };
    is($ct, 'application/json', "providers ($name): JSON");
    my $got = JSON::XS->new->decode($r->[2]);
    my $want = $c->{want};
    is_deeply({ map { $_ => ($got->{$_} ? 1 : 0) } sort keys %$got }, $want, "providers ($name): set up or not, per sign-in");
    is_deeply([ sort keys %$got ], [ 'github', 'google' ], "providers ($name): only the two sign-ins are listed");
    unlike($r->[2], qr/secret|client|gh-app|g-client/, "providers ($name): no secret and no client ID in the answer");
}

# the answer does not depend on the request's login: no cookie, no gate
{
    my $r = handle($rsa, parse_request("GET /auth/providers HTTP/1.1\r\nHost: ai.example.test\r\n\r\n"), $NOW);
    isnt($r->[0], 401, 'providers: no login needed');
}

# --- the page: the buttons start hidden, the script shows the ones the server sets up -------------
open(my $pfh, '<', "$FindBin::Bin/../ai/ui/login.html") or die "no login page: $!";
my $page = do { local $/; <$pfh> };
close $pfh;

like($page, qr{<div id="or" class="or" hidden>}, 'page: the divider starts hidden');
like($page, qr{<a id="google" class="sso google" href="/auth/google/start" hidden>}, 'page: the Google button starts hidden');
like($page, qr{<a id="github" class="sso github" href="/auth/github/start" hidden>}, 'page: the GitHub button starts hidden');
like($page, qr{fetch\("/auth/providers"}, 'page: asks the server which sign-ins are set up');
like($page, qr{p\[name\] === true}, 'page: shows a button only when the server says it is set up');
like($page, qr{document\.getElementById\("or"\)\.hidden = !any}, 'page: the divider follows the buttons');
like($page, qr{catch\(function \(\) \{ /\* no list: no buttons \*/ \}\)}, 'page: no answer from the server means no buttons');

# --- nginx: /auth/ is public (the page asks it before any login) ---------------------------------
open(my $nfh, '<', "$FindBin::Bin/../nginx/nginx.conf.template") or die "no nginx template: $!";
my $nginx = do { local $/; <$nfh> };
close $nfh;
my ($block) = $nginx =~ m/\n        location \/auth\/ \{(.*?)\n        \}/s;
ok(defined $block, 'nginx: the /auth/ location is there');
unlike($block // '', qr/auth_request/, 'nginx: /auth/ has no login gate, so the page can ask /auth/providers');

done_testing();
