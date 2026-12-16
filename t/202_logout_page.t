#!/usr/bin/perl
# The logout of the chat page: it goes to the login page with location.replace, so the chat is not kept in the
# history and back after a logout does not show it (t/193 has the same rule for the login page). The logout
# still asks the auth service first (POST /auth/logout, the session is revoked there).
use strict; use warnings;

use Test::More;
use FindBin;

my $root = "$FindBin::Bin/..";

open(my $fh, '<', "$root/ai/ui/index.html") or die "no page: $!";
my $page = do { local $/; <$fh> };
close $fh;

my ($handler) = $page =~ m/getElementById\("logout"\)\.addEventListener\("click", function \(\) \{(.*?)\n  \}\);/s;
ok(defined $handler, "the logout button has its click handler");
$handler //= '';
like($handler, qr{fetch\("/auth/logout", \{ method: "POST", credentials: "same-origin" \}\)},
     "the logout asks the auth service first (POST /auth/logout)");
like($handler, qr{\.then\(function \(\) \{ location\.replace\("/login\.html"\); \}\);},
     "then the login page replaces the chat in the history");
unlike($handler, qr/location\.href/, "the logout does not use location.href (the chat would stay in the history)");

my $entries = () = $page =~ m{location\.href\s*=\s*"/login\.html"}g;
is($entries, 0, "nowhere in the chat page is the login page entered with location.href");

done_testing();
