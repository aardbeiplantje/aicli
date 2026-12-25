package TestAI;
# helpers for the tests: a scratch AI_DIR, output capture, a scripted LLM

use strict; use warnings;

use FindBin;
use File::Temp ();
use JSON::XS ();
use Time::HiRes ();

our $ROOT = "$FindBin::Bin/..";
our $TMP;
our $CAPTURES = 0;
our @REQUESTS;   # what was "sent": {method, url, data, key, headers}
our @SCRIPT;     # what the "LLM" answers, one entry per request

# fresh base dir + session, ai.pm set up like ai.pl does
sub setup {
    my (%env) = @_;
    chdir("/"); # not in the scratch dir of the test before, not in a project
    $TMP = File::Temp::tempdir("aicli_t_XXXXXX", TMPDIR => 1, CLEANUP => 1);
    %::ORIG_ENV = (
        PATH            => $ENV{PATH},
        HOME            => $TMP,
        AI_DIR          => "$TMP/aicli",
        AI_CONFIG       => "$TMP/noconfig",
        AI_LOCAL_SERVER => 'http://127.0.0.1:9/v1/',
        AI_SESSION      => 'test',
        AI_PROMPT_TEMPLATE      => 'coder',
        AI_PROMPT_TEMPLATE_FILE => "$ROOT/ai/coder",
        AI_RETRIES      => 0, # tests that want retries or the usage line ask for it
        AI_MODELS_MAX_AGE => 'off', # no list asked again between the scripted requests; the tests of models_fresh set it
        AI_SHOW_USAGE   => 0,
        AI_THINKING_VIEW => 'text', # the streamed thinking the older tests look at; the spinner has its own tests
        AI_TOOL_DISPLAY => 'full', # and the same for the brief tool display,
        AI_PROJECT_FILE => '', # the project file in the prompt
        AI_GLYPHS       => "unicode", # the status glyphs, whatever the locale of the test run
        AI_TOOL_CALLS   => "text", # the text syntax, the tests script it; native calls have t/86
        # the tools' temp files, each test its own: a count of them is not another test's. Not in $TMP: the prompt names
        # the temp directory, and a test may check that it does not name the test's directories
        TMPDIR          => File::Temp::tempdir("aicli_tmp_XXXXXX", TMPDIR => 1, CLEANUP => 1),
        %env,
    );
    $FindBin::Bin = $ROOT; # where ai.pm looks for the prompt templates
    mkdir "$TMP/aicli" or die $!;
    $::LOOP  = 1;
    $::ABORT = 0;
    ai::chat_setup("$TMP/aicli");
    return $TMP;
}

# run code, return what it printed on STDOUT+STDERR
sub capture(&) {
    my ($code) = @_;
    my $fn = "$TMP/capture.$$.".(++$CAPTURES); # captures can be nested
    STDOUT->flush(); STDERR->flush();
    open(my $oldout, '>&', \*STDOUT) or die $!;
    open(my $olderr, '>&', \*STDERR) or die $!;
    open(STDOUT, '>', $fn) or die $!;
    open(STDERR, '>&', \*STDOUT) or die $!;
    # the file goes at once: it is read back through this handle, so a test that is killed leaves no capture file behind
    open(my $fh, '<', $fn) or die $!;
    unlink $fn or die $!;
    STDOUT->autoflush(1); STDERR->autoflush(1);
    my $ok = eval {$code->(); 1};
    my $err = $@;
    open(STDOUT, '>&', $oldout) or die $!;
    open(STDERR, '>&', $olderr) or die $!;
    die $err unless $ok;
    local $/;
    my $out = <$fh>;
    return $out // '';
}

# one SSE event
sub sse {
    my ($data) = @_;
    return "data: ".(ref($data) ? JSON::XS->new->utf8->canonical->encode($data) : $data)."\n\n";
}

sub content   { sse({choices => [{delta => {content => $_[0]}}]}) }
sub reasoning { sse({choices => [{delta => {reasoning_content => $_[0]}}]}) }
sub done      { sse('[DONE]') }
sub usage     { sse({choices => [], usage => {prompt_tokens => $_[0], completion_tokens => $_[1], total_tokens => $_[0] + $_[1]}}) }

# a failed request: fail($code, $json_body, header => value, ...)
sub fail {
    my ($code, $body, %headers) = @_;
    return sub {
        my ($cb) = @_;
        $cb->(undef, $body) if defined $body;
        $utils::http_code    = $code;
        %utils::http_headers = %headers;
        $utils::http_error   = $code ? "HTTP status $code" : "Couldn't connect to server";
        return;
    };
}

# replace utils::http by the script in @SCRIPT: an entry is a list of raw
# chunks to stream, a sub($callback, $request), or undef for a failed request
sub mock_http {
    @REQUESTS = ();
    @SCRIPT   = @_;
    no warnings 'redefine';
    *utils::http = sub {
        my ($m, $url, $data, $key, $cb, $headers) = @_;
        my $req = {method => $m, url => $url, data => $data, key => $key, headers => $headers};
        push @REQUESTS, $req;
        $utils::http_error = undef;
        $utils::http_code  = 200;
        %utils::http_headers = ();
        die "the LLM script ran out at request ".scalar(@REQUESTS)."\n" unless @SCRIPT;
        my $step = shift @SCRIPT;
        if(!defined $step){
            $utils::http_error = "HTTP status 500";
            $utils::http_code  = 500;
            return;
        }
        return $step->($cb, $req) if ref($step) eq 'CODE';
        foreach my $chunk (@$step){
            my $n = $cb->(undef, $chunk);
            if(($n // 0) != length($chunk)){
                $utils::http_error = "interrupted";
                return;
            }
        }
        return "";
    };
    return;
}

# The LLM of the sub-agents: they talk through loop::http, several at a time,
# so there is no script but a responder: sub($messages, $request) that returns
# the chunks to stream, or {code, body, headers} for a failure, or a number of
# seconds to hang. @AGENT_REQUESTS has what was asked, $MAX_INFLIGHT how many
# requests were open at once.
our (@AGENT_REQUESTS, $INFLIGHT, $MAX_INFLIGHT);
sub mock_agent_http {
    my ($responder, %o) = @_;
    @AGENT_REQUESTS = ();
    ($INFLIGHT, $MAX_INFLIGHT) = (0, 0);
    no warnings 'redefine';
    *loop::http = sub {
        my (%r) = @_;
        my $req = {%r, code => 0, error => undef, headers => {}, body => '', messages => JSON::XS::decode_json($r{data})->{messages}};
        push @AGENT_REQUESTS, $req;
        $INFLIGHT++;
        $MAX_INFLIGHT = $INFLIGHT if $INFLIGHT > $MAX_INFLIGHT;
        my $step = $responder->($req->{messages}, $req);
        loop::timer(ref($step) ? ($o{delay} // 0.02) : $step, sub {
            my ($aborted) = @_;
            $INFLIGHT--;
            if($aborted or !ref($step)){
                $req->{error} = $aborted ? "interrupted" : "Timeout was reached";
            } elsif(ref($step) eq 'HASH'){
                $r{on_data}->(undef, $step->{body}) if defined $step->{body};
                $req->{code}    = $step->{code} // 0;
                $req->{headers} = $step->{headers} // {};
                $req->{error}   = $req->{code} ? "HTTP status $req->{code}" : "Couldn't connect to server";
            } else {
                $r{on_data}->(undef, $_) for @$step;
                $req->{code} = 200;
            }
            $r{on_done}->($req);
        });
        return $req;
    };
    return;
}

# the messages of request number $i (0 based) as sent to the API
# A tool call of a slow tool answers its job's id (package jobs): the loop runs until that job has ended, and the call's
# answer is the job's text, or its error when it failed. Any other answer goes through unchanged.
sub finish_job {
    my ($res, $err) = @_;
    return ($res, $err) if defined $err;
    my ($id) = ($res // '') =~ m/\Ajob (J\d+) started/ or return ($res, $err);
    my $t = Time::HiRes::time();
    loop::run(sub { $jobs::JOB{$id}{state} ne 'running' or Time::HiRes::time() - $t > 20 });
    my $rec = $jobs::JOB{$id} or return (undef, "no job $id");
    return (undef, $rec->{text}) if $rec->{state} eq 'failed' or $rec->{state} eq 'cancelled';
    return ($rec->{text}, undef);
}

sub sent_messages {
    my ($i) = @_;
    return JSON::XS::decode_json($REQUESTS[$i]{data})->{messages};
}

sub roles {
    return join(',', map {$_->{role}} @_);
}

1;
