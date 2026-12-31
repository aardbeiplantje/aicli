package FakeLLM;
# A tiny OpenAI compatible server in a forked child, for end-to-end tests.
# What it answers depends on the last message of the conversation:
#   "fail..."          HTTP 429 with a JSON error
#   "slow..."          starts to think, then hangs
#   "ponder N"        thinks N words, then says N words, slowly
#   "limited <file>"   HTTP 429 with Retry-After: 1 the first time, then fine
#   "agents..."        calls two sub-agents with a "sleep-task"
#   "sleep-task X"     (a sub-agent) calls bash: sleep 2, echo X-done
#   a tool result      the final answer, quoting the result
#   anything else      thinks, then calls the bash tool

use strict; use warnings;

use IO::Socket::INET ();
use JSON::XS ();
use POSIX ();
use Time::HiRes ();

my $pid;
our $N_CTX = 4096;   # the context window the server is told (/props); a test with a long system prompt raises it

sub start {
    my $srv = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => 0, ReuseAddr => 1)
        or die "cannot listen: $!\n";
    my $port = $srv->sockport();
    $pid = fork() // die "fork: $!\n";
    if(!$pid){
        POSIX::setsid();
        $SIG{PIPE} = 'IGNORE';
        # a connection may hang ("slow"): one child per connection
        $SIG{CHLD} = 'IGNORE';
        while(my $c = $srv->accept()){
            my $kid = fork();
            if(defined $kid and !$kid){
                close($srv);
                eval {serve($c)};
                close($c);
                POSIX::_exit(0);
            }
            close($c);
        }
        POSIX::_exit(0);
    }
    close($srv);
    return "http://127.0.0.1:$port";
}

sub stop {
    return unless $pid;
    kill('TERM', -$pid, $pid);
    local $?;   # the exit status of the server is not the test's (END blocks run after Test::Builder's)
    waitpid($pid, 0);
    $pid = undef;
    return;
}

sub sse {
    my ($delta) = @_;
    return "data: ".JSON::XS::encode_json({choices => [{delta => $delta}]})."\n\n";
}

sub serve {
    my ($c) = @_;
    $c->autoflush(1);
    my ($request, %h) = (scalar <$c>);
    while(defined(my $l = <$c>)){
        $l =~ s/\r?\n\z//;
        last unless length($l);
        my ($k, $v) = split m/:\s*/, $l, 2;
        $h{lc $k} = $v;
    }
    my $body = '';
    read($c, $body, $h{'content-length'}) if $h{'content-length'};
    my ($method, $path) = split m/ /, $request // '';

    if($method eq 'GET' and $path eq '/v1/models'){
        return reply($c, 200, 'application/json', '{"object":"list","data":[{"id":"fake-1"},{"id":"fake-2"}]}');
    }
    if($method eq 'GET' and $path eq '/props'){
        return reply($c, 200, 'application/json', '{"default_generation_settings":{"n_ctx":'.$N_CTX.'}}');
    }
    if($method ne 'POST' or $path ne '/v1/chat/completions'){
        return reply($c, 404, 'application/json', '{"error":{"message":"no such endpoint '.$path.'"}}');
    }
    my $req  = JSON::XS::decode_json($body);
    my $msgs = $req->{messages};
    my $last = $msgs->[-1]{content};
    if($last =~ m/^fail/){
        return reply($c, 429, 'application/json', '{"error":{"code":429,"message":"rate limit of the fake"}}');
    }
    if($last =~ m/^limited (\S+)/){
        # rate limited, but only the first time this is asked
        my $marker = "$1.seen";
        if(!-e $marker){
            open(my $fh, '>', $marker);
            return reply($c, 429, 'application/json', '{"error":{"code":429,"message":"rate limit of the fake"}}', "Retry-After: 1");
        }
    }
    print {$c} "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
    my @events;
    my $helper_ev = helper_events($msgs, $last);
    if($helper_ev){
        @events = @$helper_ev;
    } elsif($last =~ m/^slow/){
        print {$c} sse({reasoning_content => "let me think for a long time"});
        sleep 60;
        return;
    } elsif($last =~ m/^ponder (\d+)/){
        # thinks N words, then says N words, one every 10 ms: a long turn (the page checks)
        my $n = $1;
        for my $i (1 .. $n) { print {$c} sse({reasoning_content => "think$i "}); Time::HiRes::sleep(0.01) }
        for my $i (1 .. $n) { print {$c} sse({content => "word$i "}); Time::HiRes::sleep(0.01) }
        print {$c} "data: [DONE]\n\n";
        return;
    } elsif($last =~ m/^agents/){
        # the main agent delegates to two sub-agents
        @events = map {sse({content => $_})} "Two at once.\n",
            "///AGENT_f2a8+EO_9d31\nsleep-task A\nEO_9d31\nAGENT_f2a8\n",
            "///AGENT_f2a8+EO_9d31\nsleep-task B\nEO_9d31\nAGENT_f2a8\n";
    } elsif($last =~ m/^sleep-task (\w+)/){
        # a sub-agent: something that takes a while
        @events = (sse({reasoning_content => "on it"}),
            sse({content => "///BASH_7c48+EO_dfd7\nsleep 2; echo \"$1-done by \$\$\"\nEO_dfd7\nBASH_7c48\n"}));
    } elsif($last =~ m/^write (\S+)/){
        # a bash call that writes the named file (in the chat's directory) and says so
        @events = map {sse({content => $_})} "I will write it.\n",
            "///BASH_7c48+EO_dfd7\nprintf 'written by the chat\\n' > $1 && echo e2e-written-\$((6*7))\nEO_dfd7\nBASH_7c48\n";
    } elsif($last =~ m/RESULT_d170\n(.*?)\n/s){
        @events = map {sse({content => $_})} "The tool said: $1", " (messages: ".scalar(@$msgs),
            ", model: ".($req->{model} // 'none'), ", auth: ".($h{authorization} // 'none').")";
    } else {
        my $call = "I will run it.\n///BASH_7c48+EO_dfd7\necho e2e-\$((6*7))\nEO_dfd7\nBASH_7c48\n";
        @events = ((map {sse({reasoning_content => $_})} "The user wants ", "a command."),
            map {sse({content => $_})} unpack("(a11)*", $call));
    }
    push @events, "data: ".JSON::XS::encode_json({choices => [], usage => {
        prompt_tokens => 100 * @$msgs, completion_tokens => 7, total_tokens => 100 * @$msgs + 7,
    }})."\n\n" if $req->{stream_options} and $req->{stream_options}{include_usage};
    # send it in pieces that don't respect the event boundaries
    foreach my $piece (unpack("(a37)*", join('', @events, "data: [DONE]\n\n"))){
        print {$c} $piece;
        Time::HiRes::sleep(0.005);
    }
    return;
}

# The helpers (t/223): a helper's turn is the one whose last user message is a task of the helper (its marker, see
# helpers.pm); the main chat asks for a helper with "use helper NAME MACHINE: TEXT" (MACHINE none: not named), asks
# the helpers tool with "helpers NAME SEARCH", and answers a job of a helper. The task's first word picks what the helper does:
#   sleep N     bash: sleep N (the helper's turn takes that long)
#   write FILE  bash: writes FILE in the helper's directory
#   clock       the datetime tool (the account's time zone, from the agent's copy of the settings)
#   hang        bash: sleep 30 (for an agent killed during the task)
#   anything    answers at once
# Its report is "REPORT: TASK; output: ...; messages: N": N grows with its history. Returns the events, or undef.
sub helper_events {
    my ($msgs, $last) = @_;
    my ($task_msg) = reverse grep {($_->{role} // '') eq 'user' and ($_->{content} // '') =~ m/\[helper task [0-9a-f]+\]/} @$msgs;
    my $n = scalar @$msgs;
    if($task_msg){
        my ($task) = ($task_msg->{content} =~ m/\nTask:\n(.*)\z/s);
        $task //= '';
        my $line = (split m/\n/, $task)[0] // '';
        if($last =~ m/RESULT_d170\n(.*?)\n/s){
            my $out = $1;
            # "make NAME": the report names the file it made (its Files line brings it back to the chat)
            if($line =~ m/^make (\S+)/){
                my $made = $1;
                return text_events("REPORT: $line; output: $out\nFiles: $made");
            }
            return text_events("REPORT: $line; output: $out; messages: $n");
        }
        return bash_events("sleep $1; echo slept-$1") if $line =~ m/^sleep (\d+)/;
        return bash_events("cat $1") if $line =~ m/^read (\S+)/;
        return bash_events("printf 'made\\n' > $1 && echo made-$1") if $line =~ m/^make (\S+)/;
        return bash_events("printf 'helper wrote\\n' > $1 && echo wrote-$1") if $line =~ m/^write (\S+)/;
        return bash_events("sleep 30; echo late") if $line =~ m/^hang/;
        return bash_events("printf 'x\\n' > $1 && echo \"[aicli file] $1\"") if $line =~ m/^file (\S+)/;
        return datetime_events() if $line =~ m/^clock/;
        return text_events("REPORT: $line; messages: $n");
    }
    # "use helper NAME MACHINE files=PATHS: TEXT": the helper's files (MACHINE none: not named)
    if($last =~ m/^use helper (\S+) (\S+) files=(\S+):[ \t]*(.*)\z/s){
        my ($name, $machine, $files, $task) = ($1, $2, $3, $4);
        $machine = '' if $machine eq 'none';
        return text_events("I will give it to a helper.\n"
            ."///HELPER_3e8a+EO_6a1c+EO_0b7f+EO_d25e+EO_5b9f\n$name\nEO_6a1c[".length($name)."]\n$task\nEO_0b7f[".length($task)."]\n"
            ."$machine\nEO_d25e[".length($machine)."]\n$files\nEO_5b9f[".length($files)."]\nHELPER_3e8a\n");
    }
    if($last =~ m/^use helper (\S+) (.+?):[ \t]*(.*)\z/s){
        my ($name, $machine, $task) = ($1, $2, $3);
        $machine = '' if $machine eq 'none';
        return text_events("I will give it to a helper.\n"
            ."///HELPER_3e8a+EO_6a1c+EO_0b7f+EO_d25e\n$name\nEO_6a1c[".length($name)."]\n$task\nEO_0b7f[".length($task)."]\n"
            ."$machine\nEO_d25e[".length($machine)."]\nHELPER_3e8a\n");
    }
    if($last =~ m/\A\[job (J\d+) \(helper\): (\w+)\]\n(.*)\z/s){
        return text_events("The helper answered ($2): $3");
    }
    if($last =~ m/job J\d+ started \(helper\)/){
        return text_events("The helper works on it.");
    }
    if($last =~ m/\Ahelpers(?:[ \t]+(\S+))?(?:[ \t]+(.*))?\z/s){
        my ($name, $search) = (($1 // ''), ($2 // ''));
        return [map {sse({content => $_})} "I will ask.\n",
            "///HELPERS_c41d+EO_9f02+EO_4b6e\n$name\nEO_9f02[".length($name)."]\n$search\nEO_4b6e[".length($search)."]\nHELPERS_c41d\n"];
    }
    return undef;
}

sub text_events { my ($text) = @_; return [map {sse({content => $_})} unpack("(a11)*", $text)] }

sub bash_events {
    my ($code) = @_;
    return text_events("I will run it.\n///BASH_7c48+EO_dfd7\n$code\nEO_dfd7[".length($code)."]\nBASH_7c48\n");
}

sub datetime_events {
    return text_events("I will look at the clock.\n///DATETIME_4b8e+EO_6d1a+EO_b842+EO_0f9c\n\nEO_6d1a[0]\n\nEO_b842[0]\n\nEO_0f9c[0]\nDATETIME_4b8e\n");
}

sub reply {
    my ($c, $code, $type, $body, @headers) = @_;
    print {$c} join("\r\n", "HTTP/1.1 $code X", "Content-Type: $type", "Content-Length: ".length($body), "Connection: close", @headers, "", $body);
    return;
}

END {
    stop();
}

1;
