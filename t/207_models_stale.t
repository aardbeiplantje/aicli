#!/usr/bin/perl
# The page's model list: the master keeps the list of the last time and sends it to a page as it connects; a list older
# than AI_MODELS_MAX_AGE seconds (60 by default; 0: always; off: never) is asked for again then, so a model copied to the
# server after aicli's start is in the page's list at its next load.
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

TestAI::setup();

local $ui::models;
local $ui::models_at;
delete $::ORIG_ENV{AI_MODELS_MAX_AGE};
is(ui::_models_stale(), 1, 'no list yet: asked for');

$ui::models = ['local/a'];
$ui::models_at = time();
is(ui::_models_stale(), 0, 'a list just asked for is kept');
$ui::models_at = time() - 61;
is(ui::_models_stale(), 1, 'older than 60 s by default: asked for again');

$::ORIG_ENV{AI_MODELS_MAX_AGE} = 600;
is(ui::_models_stale(), 0, 'AI_MODELS_MAX_AGE=600: a list of a minute ago is kept');
$::ORIG_ENV{AI_MODELS_MAX_AGE} = 0;
$ui::models_at = time();
is(ui::_models_stale(), 1, 'AI_MODELS_MAX_AGE=0: asked for every time');
$::ORIG_ENV{AI_MODELS_MAX_AGE} = 'off';
$ui::models_at = time() - 86400;
is(ui::_models_stale(), 0, 'AI_MODELS_MAX_AGE=off: the list of the start stays');
$::ORIG_ENV{AI_MODELS_MAX_AGE} = 'junk';
is(ui::_models_stale(), 1, 'a bad value: 60 s');

# the master's models event (from a worker) keeps the list and stamps its time
delete $::ORIG_ENV{AI_MODELS_MAX_AGE};
$ui::models_at = undef;
local $ui::active = 'w1';
local $ui::worker{w1} = {fh => undef, buf => ''};
{
    no warnings 'redefine';
    local *ui::publish = sub { };
    ui::_worker_event('w1', {event => 'models', data => {list => ['local/a', 'local/b']}});
}
is_deeply($ui::models, ['local/a', 'local/b'], 'the list of the event is kept');
is(ui::_models_stale(), 0, 'and stamped: fresh');

done_testing();
