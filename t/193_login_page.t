#!/usr/bin/perl
# The login page and its nginx locations (the two-step login and the throttle): the page has the
# optional code field, which the form sends with the password; it tells a wrong login (401, the code
# cleared) from a wait (429, with its Retry-After); nginx answers the throttle with 429 on the login
# locations. The page is run in a browser by hand (AGENTS.md, "Status": the login through a proxy).
use strict; use warnings;

use Test::More;
use FindBin;

my $root = "$FindBin::Bin/..";

open(my $fh, '<', "$root/ai/ui/login.html") or die "no login page: $!";
my $page = do { local $/; <$fh> };
close $fh;

like($page, qr/<input id="code" name="code" inputmode="numeric" autocomplete="one-time-code" maxlength="6"/,
     "the page has the code field (digits, one-time-code, six characters)");
like($page, qr/<form id="f" method="post" action="\/auth\/login">/, "the form posts to the login (the code goes with it)");

# the login from another device: the code of the app is asked with the ticket, and its messages are
# in the QR box (the form is hidden when the page opens with a ticket)
like($page, qr/<input id="qrcode" inputmode="numeric" autocomplete="one-time-code" maxlength="6"/,
     "the QR box has the code field");
like($page, qr/body: JSON\.stringify\(\{ ticket: qrTicket, code: code \}\)/, "the redeem sends the ticket and the code");
like($page, qr/r\.status === 403/, "a 403 (no second step for the account) has its text");
my ($qrbox) = $page =~ m/(<div id="qrask".*?<\/div>)\s*<form/s;
ok(defined $qrbox && $qrbox =~ m/id="qrerr"/, "the QR box's error line is in the box (not in the hidden form)");
like($page, qr/function waitText\(r\)/, "one function makes the wait text");
my $reads = () = $page =~ m/parseInt\(r\.headers\.get\("Retry-After"\)/g;
is($reads, 1, "Retry-After is read in that one function (the password form and the QR box use it)");
like($page, qr/r\.status === 429/, "a 429 (a wait) has its own text");
like($page, qr/Retry-After/, "and the page reads Retry-After for the wait");
like($page, qr/wrong user, password or code/, "a 401 says wrong user, password or code");
like($page, qr{href="/auth/google/start"}, "the page links to the sign-in with Google");
like($page, qr{href="/auth/github/start"}, "the page links to the sign-in with GitHub");
like($page, qr/document\.getElementById\("code"\)\.value = ""/, "a 401 clears the code (the password stays)");

open(my $nfh, '<', "$root/nginx/nginx.conf.template") or die "no nginx template: $!";
my $nginx = do { local $/; <$nfh> };
close $nfh;
for my $loc ('location = /auth/login {', 'location ~ ^/auth/qr/(peek|redeem)$ {', 'location = /auth/google/callback {',
             'location = /auth/github/callback {') {
    my ($block) = $nginx =~ m/\Q$loc\E(.*?\n        \})/s;
    ok(defined $block, "nginx has the location $loc");
    like($block // '', qr/limit_req zone=login burst=5 nodelay;/, "  limited by the login zone");
    like($block // '', qr/limit_req_status 429;/, "  and the throttle answers 429");
}

done_testing();
