#!/usr/bin/perl
# the bound project of an agent (remote_agent.pm project_dir): without one the projects are under the
# work directory, with one the bound project IS the work directory and the others are under the fallback.
# And the model's delete and move tools never remove or move the workspace's own directory.
use strict; use warnings;

use Test::More;
use FindBin;
use File::Temp ();
use File::Path ();
use lib "$FindBin::Bin/..";

use ai;
use remote_agent;

my $tmp = File::Temp::tempdir(CLEANUP => 1);

# project_dir: unbound
is(remote_agent::project_dir(project => 'acme/alpha', work => "$tmp/w", fallback => "$tmp/f"), "$tmp/w/acme/alpha",
    "no bound project: account/project under the work directory");

# bound: the bound project is the work directory, the others go under the fallback
is(remote_agent::project_dir(project => 'acme/alpha', bound => 'alpha', work => "$tmp/checkout", fallback => "$tmp/f"),
    "$tmp/checkout", "the bound project is the work directory itself");
is(remote_agent::project_dir(project => 'acme/beta', bound => 'alpha', work => "$tmp/checkout", fallback => "$tmp/f"),
    "$tmp/f/acme/beta", "another project is under AI_DIR/work, not inside the checkout");
is(remote_agent::project_dir(project => 'nosuch', work => "$tmp/w", fallback => "$tmp/f"), undef,
    "a project that is not account/name has no directory");

# the bound agent's constructor: a bound project needs its directory and the fallback
my $ok = eval { remote_agent->new(url => 'https://h/', name => 'a1', work => "$tmp/checkout", token => 'x' x 20,
    project => 'alpha', work_given => 0, fallback => "$tmp/f"); 1 };
ok(!$ok, "a bound project without --work is refused");
like($@, qr/needs its directory/, "and says so");
$ok = eval { remote_agent->new(url => 'https://h/', name => 'a1', work => "$tmp/checkout", token => 'x' x 20,
    project => 'bad/name', work_given => 1, fallback => "$tmp/f"); 1 };
ok(!$ok, "a bad project name is refused");

# the workspace's own directory is not deleted or moved by the tools
my $root = "$tmp/checkout";
File::Path::make_path("$root/sub") or die "make_path: $!";
{
    local $ai::WORKSPACE = $root;
    my $r = eval { tools::delete_5d2a([$root]) };
    ok(!defined $r, "delete of the workspace's directory: refused");
    like($@, qr/the workspace's own directory is not deleted/, "and says so");
    ok(-d $root, "the directory is still there");
    # the target is allowed too, so that only the guard can refuse the move
    local @ai::WORKSPACE_ALLOW = ($tmp);
    $r = eval { tools::move_c7f0([$root, "$tmp/elsewhere"]) };
    like($@, qr/the workspace's own directory is not moved/, "move of the workspace's directory: refused");
    ok(-d $root && !-e "$tmp/elsewhere", "and it stays where it is");
    # an empty directory inside the workspace is still removed as before
    File::Path::make_path("$root/empty") or die "make_path: $!";
    my $e = eval { tools::delete_5d2a(["$root/empty"]) };
    ok(defined $e && !-e "$root/empty", "a directory inside the workspace is deleted as before");
}

done_testing();
