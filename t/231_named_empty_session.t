#!/usr/bin/perl
# a session that was given a name is in the list from the start, with nothing said in it, and it stays when the program ends:
# its name is taken, so it must be seen. An empty one with a made-up name is in neither
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = 0;
$::UI = 1;
use ai;
use ui;
use TestAI;

my $tmp = TestAI::setup();
my $listed = sub { my ($n) = @_; return scalar grep {$_->{name} eq $n} @{ai::session_choices()} };
my $auto = 'session-2A3FD0F6-DE25-11F1-8599-C582898A76D7';

is(ui::_create_session($ai::AI_SESSION, 'my-topic'), 1, 'the model makes a session with a name');
is(ui::_create_session($ai::AI_SESSION, $auto), 1, 'and one with a made-up name');
is(ui::_create_session($ai::AI_SESSION, 'my-topic'), 0, 'the name is taken');
ok(ai::session_info('my-topic')->{empty}, 'nothing was said in it');
is($listed->('my-topic'), 1, 'the named one is listed, though it is empty and not the open one');
is($listed->($auto), 0, 'the empty one with a made-up name is not');
is(scalar(grep {$_->{name} eq 'my-topic'} @{ui::_sessions_data(undef)->{list}}), 1, "the page's list has it");

ai::drop_empty_sessions();
ok(-d "$ai::SESSIONS_DIR/my-topic", 'the named one is kept at the end');
ok(!-d "$ai::SESSIONS_DIR/$auto", 'the made-up one goes');

done_testing();
