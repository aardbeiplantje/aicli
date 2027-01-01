#!/usr/bin/perl
# the web interface's protection: the cookie's name and the old one, the role of the gate (auth.pl), nginx's rules
# (the login not passed on, the limits, the log), and pages without inline code (the security policy).
use strict; use warnings;
use Test::More;
use FindBin;
use File::Temp ();
use Digest::SHA ();
use lib "$FindBin::Bin/lib";
use Page;

my $root = "$FindBin::Bin/..";
require "$root/auth.pl";
my $dir = File::Temp::tempdir("aicli_websec_XXXXXX", TMPDIR => 1, CLEANUP => 1);
local $ENV{AI_AUTH_REVOKED} = "$dir/revoked.json";
local $ENV{AI_AUTH_LIFETIME} = 3600;
my $rsa = Crypt::OpenSSL::RSA->generate_key(2048);
my $now = time();
my ($new, $old) = ('__Host-aicli_jwt', 'aicli_jwt');

sub ask {
    my ($line, @headers) = @_;
    my $r = handle($rsa, parse_request(join("\r\n", "$line HTTP/1.1", @headers, '', '')), $now);
    return ($r->[0], map { $_->[1] } grep { $_->[0] eq 'Set-Cookie' } @{ $r->[1] });
}
# the auth service logs its refusals
open(my $keep, '>&', \*STDERR) or die $!;
open(STDERR, '>', "$dir/log") or die $!;

# --- the cookie ---
{
    my $t = jwt_create($rsa, 'alice', ['aicli-user'], 3600, $now);
    my $other = jwt_create($rsa, 'mallory', ['aicli-user'], 3600, $now);
    my ($s, @c) = ask('GET /auth/verify', "Cookie: $new=$t");
    is("$s @c", '200 ', "the cookie $new is the login, and nothing is set");
    ($s, @c) = ask('GET /auth/verify', "Cookie: $old=$t");
    is($s, 200, "a login of before the new name still works");
    is(scalar(@c), 1, "one cookie is set (nginx passes one on)");
    like($c[0], qr{\A\Q$new\E=\Q$t\E; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=\d+\z}, "the same token, under the new name, without a Domain");
    my $r = handle($rsa, parse_request("GET /auth/verify HTTP/1.1\r\nCookie: $old=$other; $new=$t\r\n\r\n"), $now);
    my %h = map { @$_ } @{ $r->[1] };
    is($h{'X-User'}, 'alice', "with both cookies the new one counts");
    ($s, @c) = ask('GET /auth/verify', "Cookie: $old=$other", "Authorization: Bearer $t");
    is(scalar(@c), 0, "a Bearer token sets no cookie");
    ($s, @c) = ask('POST /auth/logout', "Cookie: $old=$t");
    is_deeply([sort map { m/\A([^;]+;).*Max-Age=0\z/ ? $1 : "?$_" } @c], ["$new=;", "$old=;"], "the logout clears both names");
    is((ask('GET /auth/verify', "Cookie: $old=$t"))[0], 401, "and the session has ended");
}

# --- the role of the gate ---
{
    my $gate = 'GET /auth/verify?role=aicli-user,aicli-operator';
    my %of = (user => ['aicli-user'], operator => ['aicli-operator'], none => [], other => ['aicli-users']);
    my %want = (user => 200, operator => 200, none => 403, other => 403);
    for my $who (sort keys %of) {
        my $t = jwt_create($rsa, 'nobody', $of{$who}, 3600, $now);
        is((ask($gate, "Cookie: $new=$t"))[0], $want{$who}, "roles ($who): $want{$who}");
    }
    is((ask($gate))[0], 401, "no login: 401, not 403");
    my $t = jwt_create($rsa, 'nobody', [], 3600, $now);
    no warnings 'redefine';
    local *main::roles_of = sub { return ('aicli-user') };
    my ($s, @c) = ask($gate, "Cookie: $new=$t");
    is($s, 200, "a role given since the login passes, without a new login");
    my ($t2) = ($c[0] // '') =~ m/\A\Q$new\E=([^;]+)/;
    my ($claims) = jwt_verify($rsa, $t2, $now);
    is_deeply($claims->{roles}, ['aicli-user'], "and the new token has it");
}
open(STDERR, '>&', $keep) or die $!;

# --- nginx ---
{
    my $nginx = Page::slurp("$root/nginx/nginx.conf.template");
    my ($agent) = $nginx =~ m/\n        location \/ \{(.*?)\n        \}/s;
    like($agent, qr/proxy_set_header Cookie "";/, "nginx: the agent does not get the cookie");
    like($agent, qr/proxy_set_header Authorization "";/, "  nor the Authorization header");
    like($agent, qr{error_page 403 /no-role\.html;}, "  an account without the role gets its page");
    like($nginx, qr{/auth/verify\?role=aicli-user,aicli-operator;}, "nginx: the gate asks for the role");
    like($nginx, qr/\n        limit_conn clients \d+;/, "nginx: a limit of connections per client");
    like($nginx, qr/client_header_timeout 15s;/, "nginx: a short time for the headers");
    like($nginx, qr/log_format main '[^']*"\$log_request"/, "nginx: the log has the request without its secrets");
    unlike($nginx, qr/log_format [^;]*\$(?:request|request_uri|args|http_referer)\b/, "  and nothing else with a query");
}

# --- the security policy: no inline code, and the pages have none ---
{
    my $conf = Page::slurp("$root/nginx/security-headers.conf");
    my ($csp) = $conf =~ m/^add_header Content-Security-Policy "([^"]+)" always;/m;
    unlike($csp, qr/unsafe/, "policy: no unsafe-inline or unsafe-eval");
    like($csp, qr/\Q$_\E(?:;|\z)/, "policy: $_") for "object-src 'none'", "base-uri 'none'", "form-action 'self'", "frame-ancestors 'none'", "style-src 'self'";
    for my $page ('index.html', 'login.html', 'no-role.html') {
        my $html = Page::slurp("$root/ai/ui/$page");
        my @inline = $html =~ m{<script(?![^>]*\bsrc=)[^>]*>(.*?)</script>}gs;
        for my $code (@inline) {
            my $hash = Digest::SHA::sha256_base64($code);
            $hash .= '=' while length($hash) % 4;
            ok(index($csp, "'sha256-$hash'") >= 0, "$page: its inline script is the one of the policy ('sha256-$hash')");
        }
        is(scalar(@inline), $page eq 'index.html' ? 1 : 0, "$page: inline scripts (only the import map of index.html)");
        unlike($html, qr{<style|\sstyle=|\son[a-z]+=|javascript:}i, "$page: no inline style or handler");
        for my $f ($html =~ m{(?:src|href)="/([a-z-]+\.(?:js|css))"}g) { ok(-s "$root/ai/ui/$f", "$page: $f is there") }
    }
    my $nginx = Page::slurp("$root/nginx/nginx.conf.template");
    my ($public) = $nginx =~ m/location ~ (\^\S+) \{\n            root/;
    for my $page ('login.html', 'no-role.html') {
        like("/$_", qr/$public/, "$page: $_ needs no login") for Page::slurp("$root/ai/ui/$page") =~ m{(?:src|href)="/([a-z-]+\.(?:js|css))"}g;
    }
    unlike("/$_", qr/$public/, "$_ needs the login") for 'index.html', 'app.js', 'no-role.html';
}

done_testing();
