#!/usr/bin/perl
# the reasoning setting (AI_THINKING, /thinking), and long sessions: the first
# request is kept through compactions, each one is recorded, /context shows it
use strict; use warnings;

use Test::More;
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/lib";
no warnings 'once';

$::DEBUG = ($ENV{DEBUG}//"0") == "1"?1:0;

use ai;
use TestAI;

# the setting: a session's file wins over AI_THINKING
{
    TestAI::setup(AI_THINKING => 'off', AI_SUMMARY_CHUNKS => 1);
    is(ai::thinking_setting(), 'off', "setting: AI_THINKING");
    is(ai::thinking_text(), 'off (AI_THINKING)', "setting: where it comes from");
    ai::handle_command("/thinking on");
    is(ai::thinking_setting(), 'on', "setting: the session's file wins");
    is(ai::thinking_text(), 'on (session)', "setting: shown as the session's");
    my $out = TestAI::capture {ai::handle_command("/thinking 4000")};
    is(ai::thinking_setting(), 4000, "setting: a token budget");
    like($out, qr/thinking: 4000 \(session\)/, "setting: /thinking shows it");
    TestAI::capture {ai::handle_command("/thinking default")};
    is(ai::thinking_setting(), 'off', "setting: default takes the session file away");
    my $bad = TestAI::capture {ai::handle_command("/thinking maybe")};
    like($bad, qr/Usage: \/thinking/, "setting: a bad value is refused");
}
{
    TestAI::setup(AI_SUMMARY_CHUNKS => 1, AI_SUMMARY_CHUNKS => 1);
    is(ai::thinking_setting(), undef, "setting: nothing set is the server's default");
    is(ai::thinking_text(), 'server default (default)', "setting: said as the default");
}

# what the request says
{
    TestAI::setup(AI_LOCAL_SERVER => 'http://127.0.0.1:9/v1/', AI_THINKING => 'off', AI_MODEL => 'm', AI_SUMMARY_CHUNKS => 1);
    my $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    ok(exists $req->{chat_template_kwargs} && !$req->{chat_template_kwargs}{enable_thinking}, "request: thinking off for the server");
    TestAI::setup(AI_LOCAL_SERVER => 'http://127.0.0.1:9/v1/', AI_THINKING => '2500', AI_MODEL => 'm', AI_SUMMARY_CHUNKS => 1);
    $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    is($req->{reasoning_budget}, 2500, "request: the budget as reasoning_budget");
    ok($req->{chat_template_kwargs}{enable_thinking}, "request: and thinking on");
    TestAI::setup(AI_LOCAL_SERVER => 'http://127.0.0.1:9/v1/', AI_MODEL => 'm', AI_SUMMARY_CHUNKS => 1);
    $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    ok(!exists $req->{chat_template_kwargs}, "request: no thinking setting sent when not set");
    is($req->{reasoning_budget}, 2048, "request: a local server is capped at 2048 tokens when not set");

    TestAI::setup(AI_API_KEY => 'nvapi-x', AI_LOCAL_SERVER => undef, AI_MODEL => 'nemo', AI_SUMMARY_CHUNKS => 1);
    $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    ok($req->{chat_template_kwargs}{enable_thinking}, "request: nvidia keeps thinking on by default");
    is($req->{max_tokens}, 16384, "request: nvidia answers up to 16384 tokens");
    TestAI::setup(AI_API_KEY => 'nvapi-x', AI_LOCAL_SERVER => undef, AI_TOKENS => 2000, AI_MODEL => 'nemo', AI_SUMMARY_CHUNKS => 1);
    $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    is($req->{max_tokens}, 2000, "request: nvidia takes AI_TOKENS");

    TestAI::setup(AI_API_KEY => 'sk-proj-x', AI_LOCAL_SERVER => undef, AI_THINKING => 'off', AI_MODEL => 'gpt', AI_SUMMARY_CHUNKS => 1);
    $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    ok(!exists $req->{chat_template_kwargs} && !exists $req->{reasoning_budget}, "request: openai is not sent the server's options");
}

# a level (the page's menu, /thinking, the model's thinking tool): the request's reasoning_effort
{
    TestAI::setup(AI_LOCAL_SERVER => 'http://127.0.0.1:9/v1/', AI_MODEL => 'm', AI_SUMMARY_CHUNKS => 1);
    my @got;
    local $ai::EVENT_SINK = sub { push @got, [@_] };
    is(ai::thinking_session(), '', "level: no setting of the session is ''");
    my $out = TestAI::capture {ai::handle_command("/thinking Medium")};
    like($out, qr/thinking: medium \(session\)/, "level: /thinking takes a level");
    is(ai::thinking_setting(), 'medium', "level: the setting");
    is(ai::thinking_session(), 'medium', "level: the session's own");
    is_deeply($got[-1], ['thinking', {level => 'medium'}], "level: the page hears of it");
    my $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    is($req->{reasoning_effort}, 'medium', "level: sent as reasoning_effort");
    ok($req->{chat_template_kwargs}{enable_thinking}, "level: with thinking on");
    ok(!exists $req->{reasoning_budget}, "level: no budget of tokens beside it");
    is(ai::set_thinking('off'), 'off', "level: set_thinking gives the setting");
    $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    ok(!exists $req->{reasoning_effort} && !$req->{chat_template_kwargs}{enable_thinking}, "level: off is no level, thinking off");
    is(ai::set_thinking('1500'), 1500, "level: a budget of tokens too");
    is_deeply($got[-1], ['thinking', {level => 1500}], "level: the page hears of the budget");
    is(ai::set_thinking('default'), undef, "level: default is the configured one again");
    ok(!-e "$ai::AI_SESSION_DIR/thinking", "level: default takes the session's file away");
    is_deeply($got[-1], ['thinking', {level => ''}], "level: the page hears of the default as ''");
    my $n = @got;
    my $err = eval {ai::set_thinking('lots'); 1} ? '' : $@;
    like($err, qr/^thinking: on, off, low/, "level: anything else is refused");
    is(scalar(@got), $n, "level: nothing sent for a refusal");
    {
        local $ai::AI_SESSION_DIR = undef;
        $err = eval {ai::set_thinking('low'); 1} ? '' : $@;
        like($err, qr/no session/, "level: no session, nothing to keep it in");
    }
}
# the account's setting (the page's settings): after the session's own, before AI_THINKING; read at each request
{
    TestAI::setup(AI_LOCAL_SERVER => 'http://127.0.0.1:9/v1/', AI_MODEL => 'm', AI_THINKING => 'off', AI_SUMMARY_CHUNKS => 1);
    my $root = "$TestAI::TMP/root";
    mkdir $_ or die "$_: $!" for $root, "$root/acct", "$root/acct/proj";
    local $ai::ROOT = $root;
    local $ai::WORKSPACE = "$root/acct/proj";
    local $ai::EVENT_SINK = sub {};
    is(ai::thinking_text(), 'off (AI_THINKING)', "account: none kept, AI_THINKING");
    ok(ai::locale_set('acct', {thinking => 'low'}), "account: kept in its settings");
    is(ai::thinking_setting(), 'low', "account: its setting wins over AI_THINKING");
    is(ai::thinking_text(), 'low (account)', "account: said as the account's");
    is(ai::thinking_session(), '', "account: it is not the session's own");
    my $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    is($req->{reasoning_effort}, 'low', "account: the request has it");
    ai::set_thinking('high');
    is(ai::thinking_setting(), 'high', "account: the session's own wins over it");
    ai::set_thinking('default');
    is(ai::thinking_setting(), 'low', "account: the session's default is the account's again");
    ai::locale_set('acct', {thinking => '3000'});
    is(ai::thinking_setting(), 3000, "account: a change is read at the next request");
    ai::locale_set('acct', {thinking => ''});
    is(ai::thinking_setting(), 'off', "account: empty is AI_THINKING again");
    ai::locale_set('acct', {thinking => 'low'});
    {
        # a worker's copy (read before its sandbox closed, changed by the master) wins over the settings file
        local $ai::ACCOUNT = {settings => {%ai::LOCALE_DEFAULT, thinking => 'medium'}};
        is(ai::thinking_setting(), 'medium', "account: a worker's copy");
        local $ai::ACCOUNT = {settings => {%ai::LOCALE_DEFAULT}};
        is(ai::thinking_setting(), 'off', "account: a worker's copy of none: AI_THINKING, the file is not read");
    }
    local $ai::WORKSPACE = $root;
    is(ai::thinking_setting(), 'off', "account: a session at the root has no account");
}

# the providers: openai takes reasoning_effort as it is, openrouter in its reasoning object
{
    TestAI::setup(AI_API_KEY => 'sk-proj-x', AI_LOCAL_SERVER => undef, AI_THINKING => 'high', AI_MODEL => 'gpt', AI_SUMMARY_CHUNKS => 1);
    my $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    is($req->{reasoning_effort}, 'high', "level: openai is sent reasoning_effort");
    ok(!exists $req->{chat_template_kwargs}, "level: and not the server's options");
    TestAI::setup(AI_API_KEY => 'sk-or-x', AI_LOCAL_SERVER => undef, AI_THINKING => 'low', AI_MODEL => 'x/y', AI_SUMMARY_CHUNKS => 1);
    $req = $::JSON->decode(ai::build_request([{role => 'user', content => 'hi'}]));
    is_deeply($req->{reasoning}, {effort => 'low'}, "level: openrouter is sent its reasoning object");
    ok(!exists $req->{reasoning_effort}, "level: and not reasoning_effort");
}
# the model's thinking tool: the session's setting, not for a sub-agent
{
    TestAI::setup(AI_LOCAL_SERVER => 'http://127.0.0.1:9/v1/', AI_MODEL => 'm', AI_TOOL_CALLS => 'native', AI_SUMMARY_CHUNKS => 1);
    my %names = map {($_->{function}{name} => 1)} @{tools::native_list()};
    ok($names{thinking}, "tool: offered in the terminal");
    my @got;
    local $ai::EVENT_SINK = sub { push @got, [@_] };
    %names = map {($_->{function}{name} => 1)} @{tools::native_list()};
    ok($names{thinking}, "tool: offered in the web interface");
    is(tools::thinking_4b1e(['High']), "thinking is now high, from your next request on\n", "tool: a level, in any case");
    is(ai::thinking_setting(), 'high', "tool: the session's setting");
    is_deeply($got[-1], ['thinking', {level => 'high'}], "tool: the page hears of it");
    like(tools::thinking_4b1e(['default']), qr/^thinking is now the default \(/, "tool: default");
    is(ai::thinking_session(), '', "tool: default takes the session's own away");
    my $n = @got;
    my $err = eval {tools::thinking_4b1e(['4000']); 1} ? '' : $@;
    like($err, qr/the level is one of/, "tool: a budget of tokens is not one of its levels");
    $err = eval {tools::thinking_4b1e(['on']); 1} ? '' : $@;
    like($err, qr/the level is one of/, "tool: nor is on");
    is(scalar(@got), $n, "tool: nothing sent for a refusal");
    {
        local $ai::IN_AGENT = 1;
        my %sub = map {($_->{function}{name} => 1)} @{tools::native_list(exclude => ['agent', 'image'])};
        ok(!$sub{thinking}, "tool: a sub-agent does not have it");
    }
}

# a long session: compactions keep the first request, are recorded, /context shows them
{
    TestAI::setup(AI_CONTEXT_TOKENS => 3000, AI_CONTEXT_SUMMARY => 1, AI_SUMMARY_CHUNKS => 1);
    ai::append_messages({role => 'user', content => "FIRST: build the parser ".("x" x 300)});
    for my $i (1 .. 12){
        ai::append_messages({role => 'assistant', content => "step $i ".("y" x 400)},
                            {role => 'user', content => "go on $i ".("z" x 400)});
    }
    TestAI::mock_http([TestAI::content("the summary"), TestAI::done()]);
    my $out = TestAI::capture {ai::compact_context(summarize => 1)};
    like($out, qr/context: summarized \d+ older messages/, "long: compacted");
    my @msgs = ai::load_messages();
    like($msgs[1]{content}, qr/The first request of the user, word for word:\nFIRST: build the parser/, "long: the first request is in the note");
    like($msgs[1]{content}, qr/\nthe summary\n/, "long: and the summary");
    ok(-f "$TestAI::TMP/aicli/sessions/test/first_request" || -f "$ai::AI_SESSION_DIR/first_request", "long: the first request is kept in the session");
    my @rec = map {$::JSON->decode($_)} grep {m/\S/} split /\n/, ai::slurp("$ai::AI_SESSION_DIR/compactions") // '';
    is(scalar(@rec), 1, "long: the compaction is recorded");
    is($rec[0]{messages}[0], 26, "long: messages before (the system prompt and 25 more)");
    ok($rec[0]{messages}[1] < $rec[0]{messages}[0], "long: fewer after");

    my $ctx = TestAI::capture {ai::handle_command("/context")};
    like($ctx, qr/compactions: 1/, "/context: the count of compactions");
    like($ctx, qr/last: .*summarized/, "/context: the last one");
    like($ctx, qr/thinking:\s+server default/, "/context: the thinking setting");
    my $sum = TestAI::capture {ai::handle_command("/context summary")};
    like($sum, qr/the summary/, "/context summary: the last summary");

    # a second compaction keeps the same first request
    ai::append_messages({role => 'assistant', content => "more ".("q" x 400)}, {role => 'user', content => "more ".("w" x 400)}) for 1 .. 10;
    TestAI::mock_http([TestAI::content("second summary"), TestAI::done()]);
    TestAI::capture {ai::compact_context(summarize => 1)};
    @msgs = ai::load_messages();
    like($msgs[1]{content}, qr/FIRST: build the parser/, "long: still there after a second compaction");

    # a new conversation has a new first request
    ai::handle_command("/clear");
    ok(!-f "$ai::AI_SESSION_DIR/first_request", "clear: the first request of the old one is gone");
}

# FastFlowLM (the NPU): one request at a time, so one sub-agent; native tool calls stay the default
{
    TestAI::setup(AI_LOCAL_SERVER => 'http://localhost:8001/v1', AI_PROVIDER => 'flm', AI_MODEL => 'qwen3:4b', AI_TOOL_CALLS => "native", AI_SUMMARY_CHUNKS => 1);
    is(ai::max_agents(), 4, "flm: the limit is the same as elsewhere; there are no sub-agents on FLM");
    ok(!tools::available('agent'), "flm: no agent tool");
    is(ai::default_tokens(), 8192, "flm: a shorter answer limit by default");
    ok(ai::native_calls(), "flm: native tool calls by default");
    TestAI::setup(AI_LOCAL_SERVER => 'http://localhost:8001/v1', AI_PROVIDER => 'flm', AI_TOOL_CALLS => 'text', AI_SUMMARY_CHUNKS => 1);
    ok(!ai::native_calls(), "flm: AI_TOOL_CALLS=text still works");
    TestAI::setup(AI_LOCAL_SERVER => 'http://127.0.0.1:9/v1/', AI_SUMMARY_CHUNKS => 1);
    is(ai::max_agents(), 4, "other providers: four");
    ok(tools::available('agent'), "other providers: the agent tool is there");
    is(ai::default_tokens(), 100_000, "other providers: the long limit");
}

# a long older part is summarized in pieces, each one carrying the summary so far
sub long_history {
    ai::append_messages({role => 'user', content => "FIRST: build the parser ".("x" x 1500)});
    for my $i (1 .. 12){
        ai::append_messages({role => 'assistant', content => "step $i ".("y" x 1500)},
                            {role => 'user', content => "go on $i ".("z" x 1500)});
    }
}
{
    TestAI::setup(AI_CONTEXT_TOKENS => 3000, AI_CONTEXT_SUMMARY => 1, AI_SUMMARY_CHUNKS => 3);
    long_history();
    TestAI::mock_http([TestAI::content("S1 the parser"), TestAI::done()],
                      [TestAI::content("S2 more work"), TestAI::done()],
                      [TestAI::content("S3 the end"), TestAI::done()]);
    TestAI::capture {ai::compact_context(summarize => 1)};
    is(scalar(@TestAI::REQUESTS), 3, "pieces: one request per piece, at most AI_SUMMARY_CHUNKS");
    like(TestAI::sent_messages(1)->[1]{content}, qr/The summary of the conversation so far:\nS1 the parser/, "pieces: the second carries the first summary");
    like(TestAI::sent_messages(2)->[1]{content}, qr/The summary of the conversation so far:\nS2 more work/, "pieces: the third carries the second");
    like(TestAI::sent_messages(2)->[1]{content}, qr/Update the summary above/, "pieces: asked to update, not to start over");
    my @msgs = ai::load_messages();
    like($msgs[1]{content}, qr/\nS3 the end\n/, "pieces: the last summary is the one kept");
}
{
    TestAI::setup(AI_CONTEXT_TOKENS => 3000, AI_CONTEXT_SUMMARY => 1, AI_SUMMARY_CHUNKS => 3, AI_RETRIES => 0);
    long_history();
    TestAI::mock_http([TestAI::content("S1 kept"), TestAI::done()], undef, undef);
    TestAI::capture {ai::compact_context(summarize => 1)};
    my @msgs = ai::load_messages();
    like($msgs[1]{content}, qr/\nS1 kept\n/, "pieces: a piece that fails keeps the summary so far");
    is(scalar(@TestAI::REQUESTS), 2, "pieces: nothing more is asked after the failure");
}

# automatic compaction: after the answer that takes the conversation over the
# threshold, not when the next message is sent; not for -p, not when switched off
sub small_history {
    for my $i (1 .. 4){
        ai::append_messages({role => 'user', content => "question $i ".("q" x 800)},
                            {role => 'assistant', content => "answer $i ".("a" x 800)});
    }
}
{
    TestAI::setup(AI_PROMPT_TEMPLATE => "default", AI_CONTEXT_TOKENS => 3000, AI_CONTEXT_SUMMARY => 1, AI_SUMMARY_CHUNKS => 1);
    small_history();
    TestAI::mock_http([TestAI::content("BIG ANSWER ".("b" x 3000)), TestAI::done()],
                      [TestAI::content("SUMMARY NOW"), TestAI::done()]);
    my $out = TestAI::capture {ai::chat_completion("one more thing")};
    my $at_answer = index($out, "BIG ANSWER");
    my $at_compact = index($out, "[context: summarized");
    ok($at_compact > $at_answer && $at_answer >= 0, "auto: compacted after the answer that went over");
    is(scalar(@TestAI::REQUESTS), 2, "auto: one request for the answer, one for the summary");
    like($TestAI::REQUESTS[0]{data}, qr/one more thing/, "auto: the first request is the answer, not a summary before it");
    like((ai::load_messages())[1]{content}, qr/SUMMARY NOW/, "auto: the summary is in the conversation");
}
{
    TestAI::setup(AI_PROMPT_TEMPLATE => "default", AI_CONTEXT_TOKENS => 3000, AI_CONTEXT_SUMMARY => 1, AI_SUMMARY_CHUNKS => 1, AI_AUTO_COMPACT => 0);
    small_history();
    TestAI::mock_http([TestAI::content("BIG ANSWER ".("b" x 3000)), TestAI::done()]);
    my $out = TestAI::capture {ai::chat_completion("one more thing")};
    unlike($out, qr/\[context: summarized/, "auto: AI_AUTO_COMPACT=0 leaves it");
}
{
    TestAI::setup(AI_PROMPT_TEMPLATE => "default", AI_CONTEXT_TOKENS => 3000, AI_CONTEXT_SUMMARY => 1, AI_SUMMARY_CHUNKS => 1);
    small_history();
    TestAI::mock_http([TestAI::content("BIG ANSWER ".("b" x 3000)), TestAI::done()]);
    my $out = do { local $ai::ONE_SHOT = 1; TestAI::capture {ai::chat_completion("one more thing")} };
    unlike($out, qr/\[context: summarized/, "auto: not after -p (one request and out)");
}

done_testing();
