package ai;

use strict; use warnings;

use utils;
use tui;
use md;
use highlight;
use live_speech;

use Cwd ();
use Encode ();
use MIME::Base64 ();
use Errno;
use JSON::XS ();
use Time::HiRes ();
use Time::Local ();
use Digest::SHA ();

BEGIN {
    # canonical: the same data is always the same bytes, in requests and files
    $::JSON //= JSON::XS->new->utf8->canonical->allow_blessed->allow_unknown->allow_nonref->convert_blessed;
}

# Variables/Handles
our ($api_key, $AI_ENDPOINT_URL, $SESSION_MODEL, $provider_name);
our ($MAIN_PROVIDER, $MAIN_ENDPOINT, $MAIN_KEY); # the provider chat_setup chose, its endpoint and key
# the colour themes of the web interface, the names of its page (ai/ui/index.html)
our @THEMES = qw(system light dark amber matrix solarized paper neon msx);
our @ALL_MODELS; # [provider, id] pairs of the last listing of every provider
our ($AI_SESSION_DIR, $HISTORY_FILE, $PROMPT_FILE, $STATUS_FILE, $BASE_DIR, $AI_PROMPT_TEMPLATE, $AI_PROMPT_TEMPLATE_FILE, $AI_SESSION, $SESSIONS_DIR, $AI_PROVIDER, $AI_URL);
our $cmds;
our @MODELS;
our $TUI = tui->new(enabled => 0); # the status line, switched on in chat_loop
our $BUSY = 0;      # a completion/tool turn is running: ctrl-C aborts the turn only
our $EVENT_SINK;    # the web interface (ui.pm): called as ($type, $data) for what the chat shows
sub emit { $EVENT_SINK->(@_) if $EVENT_SINK; return }
# the text for the web page: no terminal colours in it
sub web_text { my $t = to_text($_[0] // ''); $t =~ s/\e\[[0-9;]*m//g; return $t }
our $MAIN_PID = $$;
our %AUTO_SESSION;    # sessions this process made up a name for
our $WORKSPACE;       # the directory the file tools are confined to, undef: no limit
our $ROOT;            # the root of the projects: the directories under it (the workspace at start)
our @WORKSPACE_ALLOW; # more directories they may use

our %PROVIDERS = (
    'cerebras' => {
        url => 'https://api.cerebras.ai',
        key_prefix => 'csk-',
    },
    'openrouter' => {
        url => 'https://openrouter.ai/api',
        key_prefix => 'sk-or-',
    },
    'nvidia' => {
        url => 'https://integrate.api.nvidia.com',
        key_prefix => 'nvapi-',
    },
    'lemonade' => {
        url   => 'http://localhost:8000',
        local => 1, # no API key needed
    },
    'flm' => {
        url   => 'http://localhost:8001', # FastFlowLM, the NPU: one request at a time
        local => 1,
    },
    'openai' => {
        url => 'https://api.openai.com',
        key_prefix => 'sk-',
    },
    'anthropic' => {
        url => 'https://api.anthropic.com', # its own message format, see provider::anthropic
        key_prefix => 'sk-ant-',
    },
);

# tool processes never get to see the API key
push @utils::CHILD_INIT, sub {$api_key = undef};
# and they are confined to the workspace by the kernel, where it can do that
push @utils::CHILD_INIT, \&sandbox_child;

sub chat_setup {
    my ($base_dir) = @_;
    if($::ORIG_ENV{CDIR}){
        chdir($::ORIG_ENV{CDIR})
            or die "Error chdir to CDIR=$::ORIG_ENV{CDIR}: $!\n";
    }

    $BASE_DIR = $base_dir;
    my $cfg_file = $::ORIG_ENV{AI_CONFIG}
        // "$BASE_DIR/config";
    log::info("open config $cfg_file");
    if (-f $cfg_file) {
        open(my $fh, ". $cfg_file; set|")
            or die "Failed to read $cfg_file: $!\n";
        my %envs = map {chomp; split m/=/, $_, 2} grep m/^AI_/, <$fh>;
        while (my ($key, $value) = each %envs) {
            $::ORIG_ENV{$key} //= $value =~ s/^['"]//r =~ s/['"]$//r;
        }
        close $fh;
    }

    $SESSIONS_DIR = "$BASE_DIR/sessions";
    -d $SESSIONS_DIR
        or mkdir $SESSIONS_DIR
        or die "Failed to create $SESSIONS_DIR: $!\n";

    $AI_PROMPT_TEMPLATE = $::ORIG_ENV{AI_PROMPT_TEMPLATE}
        // 'default';
    $AI_PROMPT_TEMPLATE_FILE = $::ORIG_ENV{AI_PROMPT_TEMPLATE_FILE}
        // "$FindBin::Bin/ai/$AI_PROMPT_TEMPLATE";
    $AI_SESSION = $::ORIG_ENV{AI_SESSION};
    # --continue: go on where this directory left off
    $AI_SESSION = last_session()
        if !length($AI_SESSION // '') and $::ORIG_ENV{AI_CONTINUE};
    if(!length($AI_SESSION // '')){
        $AI_SESSION = "session-".new_session_id();
        $AUTO_SESSION{$AI_SESSION} = 1; # ours: removed at the end when nothing was said
    }
    if(!valid_session_name($AI_SESSION)){
        log::error("Invalid session name '$AI_SESSION' (use letters, digits, '.', '_' and '-')");
        exit 1;
    }
    $provider_name = lc($::ORIG_ENV{AI_PROVIDER} // '');
    $api_key = $::ORIG_ENV{AI_API_KEY};

    if ($::ORIG_ENV{AI_LOCAL_SERVER}) {
        # any OpenAI compatible server, e.g. llama.cpp or lemonade
        $AI_ENDPOINT_URL = $::ORIG_ENV{AI_LOCAL_SERVER};
        $AI_PROVIDER = $provider_name || 'local';
    } else {
        # Detect provider by key prefix
        my $detected_provider;
        if (length($api_key // '')) {
            # the longest prefix first: 'sk-ant-' and 'sk-or-' before 'sk-'
            for my $name (sort {length($PROVIDERS{$b}{key_prefix} // '') <=> length($PROVIDERS{$a}{key_prefix} // '') || $a cmp $b} keys %PROVIDERS) {
                next unless $PROVIDERS{$name}{key_prefix};
                if (index($api_key, $PROVIDERS{$name}{key_prefix}) == 0) {
                    $detected_provider = $name;
                    last;
                }
            }
        }

        # The configured provider wins, else what the key tells
        if ($provider_name and exists $PROVIDERS{$provider_name}) {
            $AI_PROVIDER = $provider_name;
        } elsif ($detected_provider) {
            $AI_PROVIDER = $detected_provider;
        } elsif (!length($api_key // '')) {
            log::error("Please set AI_API_KEY environment variable or set $BASE_DIR/config");
            exit 1;
        } else {
            log::error("Unable to detect provider from API key. Set AI_PROVIDER environment variable");
            log::error("Supported providers: ".join(', ', sort keys %PROVIDERS).", or set AI_LOCAL_SERVER");
            exit 1;
        }
        if (!length($api_key // '') and !$PROVIDERS{$AI_PROVIDER}{local}) {
            log::error("Please set AI_API_KEY environment variable or set $BASE_DIR/config");
            exit 1;
        }
        $AI_ENDPOINT_URL = $PROVIDERS{$AI_PROVIDER}{url};
    }

    # Normalize URL: no trailing / and no /v1, that is added per endpoint
    $AI_ENDPOINT_URL =~ s|/+$||;
    $AI_ENDPOINT_URL =~ s|/v1$||;
    $MAIN_PROVIDER = $AI_PROVIDER;
    $MAIN_ENDPOINT = $AI_ENDPOINT_URL;
    $MAIN_KEY      = $api_key;
    log::notice("provider $AI_PROVIDER at $AI_ENDPOINT_URL, key ".(length($api_key // '') ? 'set' : 'none').", session $AI_SESSION");

    $AI_URL = ai_url();

    set_workspace($::ORIG_ENV{AI_WORKSPACE});
    $ROOT = $WORKSPACE // Cwd::cwd(); # the projects are the directories under it
    tidy_sessions($AI_SESSION);
    init_session($AI_SESSION);
    use_session($AI_SESSION);
    return;
}

# Confine the file tools to a directory: the given one, the current directory
# by default, "none" for no limit. AI_WORKSPACE_ALLOW adds directories.
# Returns the workspace, undef for none.
sub set_workspace {
    my ($dir) = @_;
    if(($dir // '') =~ m/^(?:none|off|no)$/i){
        ($WORKSPACE, @WORKSPACE_ALLOW) = (undef);
        return;
    }
    $dir = Cwd::cwd() unless length($dir // '');
    die "workspace is not a directory: $dir\n" unless -d $dir;
    $WORKSPACE = tools::_resolve($dir);
    @WORKSPACE_ALLOW = map {tools::_resolve($_)} grep {length and -d $_}
        split m/[\s,:]+/, $::ORIG_ENV{AI_WORKSPACE_ALLOW} // '';
    return $WORKSPACE;
}

sub tmpdir {
    return $::ORIG_ENV{TMPDIR} // $ENV{TMPDIR} // '/tmp';
}

# What the forked tools (bash, perl, grep) may do to the filesystem, for
# sandbox::confine: (write => [...]) and, with AI_SANDBOX_READ, (read => [...]).
# Empty when they are not confined: AI_SANDBOX=off, or no workspace.
#   write: the workspace, AI_WORKSPACE_ALLOW, the temp directory, a few
#          devices, and what AI_SANDBOX_WRITE names (/dev/ttyACM0, /sys, ...)
#   read:  everything, unless AI_SANDBOX_READ is set: then only the system
#          directories, the places above, and what it names
sub sandbox_policy {
    return if lc($::ORIG_ENV{AI_SANDBOX} // 'auto') =~ m/^(?:off|no|none|0)$/;
    return if !defined $WORKSPACE or $WORKSPACE eq '/';
    my $list = sub {grep {length} split m/[\s,:]+/, $_[0] // ''};
    my @write = ($WORKSPACE, @WORKSPACE_ALLOW, tmpdir(),
        qw(/dev/null /dev/zero /dev/full /dev/tty /dev/ptmx /dev/pts /dev/shm),
        &{$list}($::ORIG_ENV{AI_SANDBOX_WRITE}));
    my %p = (write => \@write);
    if(length($::ORIG_ENV{AI_SANDBOX_READ} // '')){
        $p{read} = [qw(/usr /bin /sbin /lib /lib32 /lib64 /libx32 /etc /opt /proc /sys /dev /run),
            grep {$_ ne 'system'} &{$list}($::ORIG_ENV{AI_SANDBOX_READ})];
    }
    return %p;
}

# is the sandbox there, and wanted: 'on', 'off', or 'unavailable'
sub sandbox_state {
    my %p = sandbox_policy()
        or return 'off';
    return sandbox::abi() ? 'on' : 'unavailable';
}

# in the forked child of a tool, before the tool runs
sub sandbox_child {
    my %p = sandbox_policy()
        or return;
    return if sandbox::confine(%p);
    # the kernel cannot: fine, unless it was asked for
    die "no sandbox: this kernel has no landlock (AI_SANDBOX=".$::ORIG_ENV{AI_SANDBOX}.")\n"
        if lc($::ORIG_ENV{AI_SANDBOX} // 'auto') =~ m/^(?:on|yes|1|require)$/;
    return;
}

sub new_session_id {
    my $id = eval {
        utils::load_cpan("Data::UUID");
        Data::UUID->new()->create_str();
    };
    return $id if $id;
    # no Data::UUID: time + pid + random is unique enough for a directory name
    return sprintf("%08X-%04X-%04X-%04X-%06X%06X", time(), $$ & 0xffff,
        map {int(rand($_))} 0x10000, 0x10000, 0x1000000, 0x1000000);
}

sub valid_session_name {
    my ($name) = @_;
    return 0 unless defined $name;
    return 0 unless $name =~ m/^[A-Za-z0-9_][A-Za-z0-9_.\-]*$/;
    return 1;
}

# point all per-session globals to a session
sub use_session {
    my ($session) = @_;
    my $old_history = $HISTORY_FILE;
    $AI_SESSION     = $session;
    $AI_SESSION_DIR = "$SESSIONS_DIR/$AI_SESSION";
    $HISTORY_FILE   = "$AI_SESSION_DIR/history";
    # the input history belongs to the session: save the one, load the other
    if($::T and defined $old_history and $old_history ne $HISTORY_FILE){
        eval {
            $::T->write_history($old_history) if -d ($old_history =~ s{/[^/]+\z}{}r);
            $::T->clear_history();
            $::T->ReadHistory($HISTORY_FILE) if -e $HISTORY_FILE;
            1;
        } or log::info("input history not switched: $@");
    }
    $PROMPT_FILE    = "$AI_SESSION_DIR/prompt";
    $STATUS_FILE    = "$AI_SESSION_DIR/chat";
    # the job history of the session (its file "jobs"); a job still running in this process (a switch in the terminal) ends first
    jobs::end_local() if jobs::running();
    jobs::load($AI_SESSION_DIR);
    $SESSION_MODEL  = read_session_model() || $::ORIG_ENV{AI_MODEL};
    # the provider of the session (its model file names it); a session without one has the main provider
    my $sp = read_session_provider() // $MAIN_PROVIDER;
    use_provider($sp) if defined $sp and $sp ne $AI_PROVIDER and grep {$_ eq $sp} @{provider_names()};
    # where it is used, for --continue
    # the directory a session is used in (--continue); the web interface records the
    # project of a session itself: its master is not in any project
    eval {spew("$AI_SESSION_DIR/cwd", Cwd::cwd()."\n")} if -d $AI_SESSION_DIR and !$::UI;
    # the footer: the numbers of this session, not the speed of a request of another
    $TUI->info($_ => undef) for qw(speed cache);
    status_info();
    return;
}

# the session that was last used in a directory (default: this one), if any
sub last_session {
    my ($dir) = @_;
    $dir //= Cwd::cwd();
    my ($best, $best_t);
    foreach my $s (@{get_sessions()}){
        my $cwd = slurp("$SESSIONS_DIR/$s/cwd") // next;
        chomp $cwd;
        next unless $cwd eq $dir;
        my $t = (Time::HiRes::stat("$SESSIONS_DIR/$s/chat"))[9] // next;
        ($best, $best_t) = ($s, $t) if !defined $best_t or $t > $best_t;
    }
    return $best;
}

sub clean_model_name {
    my ($m) = @_;
    $m //= '';
    $m =~ s/^\s+//;
    $m =~ s/\s+$//;
    $m =~ s/^['"]//;
    $m =~ s/['"]$//;
    return $m;
}

sub read_session_model {
    open(my $mfh, '<', "$AI_SESSION_DIR/model")
        or return '';
    my $m = <$mfh>;
    close $mfh;
    return clean_model_name($m);
}

sub read_session_provider {
    open(my $pfh, '<', "$AI_SESSION_DIR/provider")
        or return undef;
    my $p = <$pfh>;
    close $pfh;
    $p = clean_model_name($p);
    return length($p) ? $p : undef;
}

# --- providers and models ---------------------------------------------------
# The chat has one provider at a time: the main one (chat_setup chose it from
# AI_PROVIDER, AI_API_KEY or AI_LOCAL_SERVER). Every other provider that has a
# key of its own, AI_API_KEY_<NAME> (e.g. AI_API_KEY_OPENAI), is reached too.
# A model is named "provider/id" in lists and choices. The session keeps the id
# in its model file and the provider in its provider file.

sub ai_url {
    return "$AI_ENDPOINT_URL/v1/messages" if $AI_PROVIDER eq 'anthropic';
    return "$AI_ENDPOINT_URL/v1/completions" if $::ORIG_ENV{AI_RAW};
    return "$AI_ENDPOINT_URL/v1/chat/completions";
}

# name => key, for the cloud providers that have a key of their own
sub provider_keys {
    my %keys;
    for my $name (keys %PROVIDERS) {
        next if $PROVIDERS{$name}{local};
        my $key = $::ORIG_ENV{'AI_API_KEY_'.uc($name)};
        $keys{$name} = $key if length($key // '');
    }
    return \%keys;
}

# the providers of the chat: the main one first, then the others with a key
sub provider_names {
    my $main = $MAIN_PROVIDER // $AI_PROVIDER // '';
    return [grep {length} $main, grep {$_ ne $main} sort keys %{provider_keys()}];
}

sub endpoint_of {
    my ($name) = @_;
    my $url = (defined $MAIN_PROVIDER and $name eq $MAIN_PROVIDER) ? $MAIN_ENDPOINT : $PROVIDERS{$name}{url};
    $url //= '';
    $url =~ s|/+$||;
    $url =~ s|/v1$||;
    return $url;
}

# make one of provider_names() the provider of the chat
sub use_provider {
    my ($name) = @_;
    my $is_main = $name eq ($MAIN_PROVIDER // '');
    $AI_PROVIDER     = $name;
    $AI_ENDPOINT_URL = endpoint_of($name);
    $api_key         = $is_main ? $MAIN_KEY : provider_keys()->{$name};
    $AI_URL          = ai_url();
    return;
}

# run code with another provider as the chat's provider, then the chat's own again
sub with_provider {
    my ($name, $code) = @_;
    local ($AI_PROVIDER, $AI_ENDPOINT_URL, $api_key, $AI_URL) = ($AI_PROVIDER, $AI_ENDPOINT_URL, $api_key, $AI_URL);
    use_provider($name);
    return $code->();
}

sub model_label {
    my ($pair) = @_;
    return "$pair->[0]/$pair->[1]";
}

# the choice of the session, as a label; '' when there is none
sub current_label {
    return '' unless length($SESSION_MODEL // '');
    return "$AI_PROVIDER/$SESSION_MODEL";
}

# the models of every provider of the chat: [provider, id] pairs, and the
# errors of the providers that gave no list
sub all_models {
    my (@pairs, @errors);
    for my $name (@{provider_names()}) {
        my ($ids, $err) = with_provider($name, sub {
            my $ids = fetch_models();
            return ($ids, $ids ? undef : ($utils::http_error // 'no list'));
        });
        if (!$ids) {
            push @errors, "$name: $err";
            next;
        }
        push @pairs, map {[$name, $_]} @$ids;
    }
    @ALL_MODELS = @pairs;
    return (\@pairs, \@errors);
}

# the pair a choice names: "provider/id" of the list, or a bare id (of this
# provider, else of the one provider that has it). undef when the list has no
# such model; dies when a bare id is at more than one provider.
sub resolve_model {
    my ($choice, $pairs) = @_;
    $choice = clean_model_name($choice);
    return undef unless length $choice;
    my @exact = grep {model_label($_) eq $choice} @$pairs;
    return $exact[0] if @exact;
    my @bare = grep {$_->[1] eq $choice} @$pairs;
    my @here = grep {$_->[0] eq $AI_PROVIDER} @bare;
    return $here[0] if @here;
    return $bare[0] if @bare == 1;
    die "'$choice' is at more than one provider: name one of ".join(', ', map {model_label($_)} @bare)."\n"
        if @bare > 1;
    # a part of the id, in any case, and with spaces, _ and - left out: qwen3.6
    # finds local/Qwen3.6-35B-A3B-ROCMFP4
    my $norm = sub { my $x = lc shift; $x =~ s/[\s_-]+//g; return $x };
    my $want = $norm->($choice);
    my @part = grep {index($norm->($_->[1]), $want) >= 0} @$pairs;
    my @part_here = grep {$_->[0] eq $AI_PROVIDER} @part;
    return $part_here[0] if @part_here == 1;
    return $part[0] if @part == 1;
    if (@part > 1) {
        my @names = map {model_label($_)} @part;
        splice(@names, 10) if @names > 10;
        die "'$choice' is part of more than one model, give the whole label: ".join(', ', @names)."\n";
    }
    return undef;
}

# A switch asked for during a turn (the model tool) waits for the next turn:
# the answer that asked for it finishes with the model it started with.
our $PENDING_MODEL; # [provider, id], or undef

sub apply_pending_model {
    return unless $PENDING_MODEL;
    my ($name, $id) = @{$PENDING_MODEL};
    undef $PENDING_MODEL;
    if (my $err = set_model($name, $id)) {
        log::error("could not switch the model to $name/$id: $err");
    }
    return;
}

# the pair of a choice: from the lists, else as it is: "provider/id" when the
# provider is one of the chat's, a bare id at the chat's provider otherwise
sub choice_pair {
    my ($choice, $pairs) = @_;
    my $pair = resolve_model($choice, $pairs);
    return $pair if $pair;
    $choice = clean_model_name($choice);
    for my $name (@{provider_names()}) {
        return [$name, substr($choice, length($name) + 1)] if index($choice, "$name/") == 0 and length($choice) > length($name) + 1;
    }
    return [$AI_PROVIDER, $choice];
}

# the model and the provider of the session, kept in its files, used by the next request
sub set_model {
    my ($name, $id) = @_;
    if(defined(my $why = chat_model_error("$name/$id"))){
        return $why;
    }
    if(!eval {spew("$AI_SESSION_DIR/model", $id); spew("$AI_SESSION_DIR/provider", $name); 1}){
        return $@ || "unknown error\n";
    }
    use_provider($name);
    $SESSION_MODEL = $id;
    status_info();
    web_note("model is now ".current_label());
    emit(model => {text => current_label()}); # the page shows it
    return undef;
}

sub slurp {
    my ($file) = @_;
    open(my $fh, '<', $file)
        or return;
    local $/;
    my $data = <$fh>;
    close($fh);
    return $data // '';
}

sub spew {
    my ($file, $data) = @_;
    my $tmp = "$file.tmp";
    open(my $fh, '>', $tmp)
        or die "Failed to write to $tmp: $!\n";
    print {$fh} $data;
    close($fh)
        or die "Failed to close $tmp: $!\n";
    rename($tmp, $file)
        or die "Failed to rename $tmp to $file: $!\n";
    return;
}

# raw bytes (terminal, files, tool output) -> text, as JSON wants it
sub to_text {
    my ($s) = @_;
    $s //= '';
    utf8::decode($s) unless utf8::is_utf8($s);
    return $s;
}

# text -> bytes for the terminal, files and tools
sub to_bytes {
    my ($s) = @_;
    $s //= '';
    utf8::encode($s) if utf8::is_utf8($s);
    return $s;
}

#------------------------------------------------------------------------------
# chat state: one JSON message per line in the session "chat" file

sub load_messages {
    my ($file) = @_;
    $file //= $STATUS_FILE;
    open(my $fh, '<', $file)
        or die "Failed to read $file: $!\n";
    my @msgs = map {JSON::XS::decode_json($_)} grep {m/\S/} <$fh>;
    close $fh;
    drop_prompt_date($msgs[0]) if @msgs;
    return @msgs;
}

# The date a system prompt ended with until 2026-12-06 ("\n\nCurrent date: December 2026\n", AI_PROMPT_DATE): the
# datetime tool gives it now. A session made before keeps its prompt, so the line is taken off when the chat is read:
# the model took that month for today, and the tool's description says the prompt has no date. Only that last line
# of the first (system) message: a "Current date:" inside the project's instructions stays. The file is not written
# here (the master reads other sessions' chats); the session's next rewrite of it keeps the prompt without the line.
sub drop_prompt_date {
    my ($m) = @_;
    return unless ref $m eq 'HASH' and ($m->{role} // '') eq 'system' and defined $m->{content} and !ref $m->{content};
    $m->{content} =~ s/\n\nCurrent date: [^\n]*\n\z//;
    return;
}

sub append_messages {
    my (@msgs) = @_;
    return unless @msgs;
    open(my $fh, '>>', $STATUS_FILE)
        or die "Failed to write to $STATUS_FILE: $!\n";
    print {$fh} $::JSON->encode($_)."\n" for @msgs;
    close $fh
        or die "Failed to close $STATUS_FILE: $!\n";
    return;
}

sub write_messages {
    my (@msgs) = @_;
    spew($STATUS_FILE, join('', map {$::JSON->encode($_)."\n"} @msgs));
    return;
}

#------------------------------------------------------------------------------
# LLM response handling: find the tool calls, run them, return the results

sub strip_thinking {
    my ($msg) = @_;
    $msg //= '';
    $msg =~ s/<think>.*?<\/think>[ \t]*\n?//sg;
    return $msg;
}

# Parse one tool call at pos($$msg_r), which is just after the "///TOOL_hex"
# header line. The arguments are each closed by their own sentinel line, the
# sentinels come from the header, or from the tool definition when the model
# messed up the header. A header with the tool's first sentinels only, in order,
# whose body has only those, leaves the arguments after them empty: an optional
# argument added at the end of a tool does not break a call written without it.
sub parse_tool_args {
    my ($msg_r, $t, $declared) = @_;
    my @canonical = @{$t->{sentinels}};
    my @declared  = grep {length} split m/\+/, $declared // '';
    my $prefix = (@declared and @declared < @canonical
        and !grep {$declared[$_] ne $canonical[$_]} 0 .. $#declared);
    my $start = pos($$msg_r);
    SENTINELS:
    # a short header: the body may still have all the sentinels (the header was cut), so they are tried first
    foreach my $sentinels (@declared == @canonical ? (\@declared, \@canonical) : $prefix ? (\@canonical, \@declared) : (\@canonical)){
        pos($$msg_r) = $start;
        my @t_args;
        foreach my $s (@$sentinels){
            $$msg_r =~ m/\G(.*?)^\Q$s\E(?:\[\d*\])?[ \t]*(?:\n|\z)/msgc
                or next SENTINELS;
            my $arg = $1;
            $arg =~ s/\n\z//;
            push @t_args, $arg;
        }
        # the closing tag is nice to have
        $$msg_r =~ m/\G\s*\Q$t->{tag}\E[ \t]*(?:\n|\z)/gc;
        push @t_args, ('') x (@canonical - @t_args);
        return \@t_args;
    }
    pos($$msg_r) = $start;
    return;
}

# the tool calls in an answer (bytes): a list of {tool, k, t, args}, where
# args is undef for a call that could not be parsed
sub parse_tool_calls {
    my ($msg) = @_;
    my @calls;
    my $t_rx = tools::rx();
    while($msg =~ m/$t_rx/mg){
        my ($tool, $declared) = ($1, $2);
        my $tool_k = lc($tool =~ s/_[0-9a-fA-F]+$//r);
        my $t = $tools::TOOLS->{$tool_k}
            or next;
        my $t_args = parse_tool_args(\$msg, $t, $declared);
        log::info("TOOL:$tool, K:$tool_k, A:".join(' ', @{$t_args // ['<malformed>']}));
        push @calls, {tool => $tool, k => $tool_k, t => $t, args => $t_args};
    }
    return @calls;
}

sub malformed_error {
    my ($c) = @_;
    return "[ERROR] no tool named '$c->{tool}', nothing was executed." unless $c->{t};
    if($c->{native}){
        # a call of the API: say what the arguments are, not the text syntax
        my %required = map {($_ => 1)} @{$c->{t}{required} // []};
        my $args = join(', ', map {"\"$_\": string".($required{$_} ? ' (required)' : '')} tools::arg_names($c->{t}));
        return "[ERROR] bad arguments for '".lc($c->{tool})."', nothing was executed. The arguments are a JSON object: {$args}";
    }
    return "[ERROR] malformed tool call for '$c->{tool}', nothing was executed. Expected syntax:\n$c->{t}{syntax}";
}

# Tool calls go through the API (native) unless AI_TOOL_CALLS=text, or the
# request is a raw prompt (AI_RAW, the client writes the template) or the API
# is Anthropic (its own format, not used yet). Then the tools are sent in the
# request and the model's calls come back in tool_calls.
our $ONE_SHOT = 0; # set by one_shot(): -p
our $IN_AGENT = 0; # set while a sub-agent builds its request
our $HELPERS = 0;  # set by the master (helpers.pm) for a chat of an account's project: the helper and helpers tools
our $IS_HELPER = ''; # a helper's own worker: its name (it starts no helper)
our $AGENT_TOOLS;  # while it does: the tools it may use (a hash of names), undef for all but agent and image
our $LAST_OUTPUT; # the whole output of the last execute_tool (undef when it was not kept: a job, or a sub-agent's run)
# the calls the server made itself, from the stream: each has an id (its result
# refers to it), the arguments are complete
# The call a streamed delta of tool_calls belongs to. A delta with an id is that call's (a server may
# send the same index for every call, or none, so the index alone would merge them into one). A delta
# without one continues the last call that came at its index: the arguments come in pieces.
sub stream_call {
    my ($st, $tc) = @_;
    my $calls = $st->{tool_calls} //= [];
    my $index = $tc->{index} // 0;
    my $id = $tc->{id};
    my $e;
    if (defined $id and length $id) {
        ($e) = grep {defined $_->{id} and $_->{id} eq $id} @$calls;
    } else {
        $e = $st->{call_at}{$index};
    }
    if (!$e) {
        $e = {};
        push @$calls, $e;
    }
    $st->{call_at}{$index} = $e;
    return $e;
}

sub stream_tool_calls {
    my ($st) = @_;
    my $n = 0;
    return [map {
        $_->{id} //= sprintf('call_%d_%d', $$, ++$n);
        $_->{arguments} //= '';
        $_;
    } grep {$_ and length($_->{name} // '')} @{$st->{tool_calls} // []}];
}

# the provider in use (undef before the setup)
sub provider_is {
    my ($name) = @_;
    return defined $AI_PROVIDER && $AI_PROVIDER eq $name;
}

# The answer length limit when AI_TOKENS is not set. FastFlowLM answers for
# the NPU: a model that loops would stream for minutes at 100000, so it gets
# 8192; the other providers keep 100000.
sub default_tokens {
    return provider_is('flm') ? 8192 : 100_000;
}

# How many sub-agents work at once. FastFlowLM locks the NPU for one request
# at a time, so it defaults to one.
sub max_agents {
    return $::ORIG_ENV{AI_MAX_AGENTS} // 4;
}

sub native_calls {
    return 0 if $::ORIG_ENV{AI_RAW};
    return 0 if ($::ORIG_ENV{AI_TOOL_CALLS} // 'native') ne 'native';
    return 0 if defined $AI_PROVIDER and $AI_PROVIDER eq 'anthropic';
    return 1;
}

# a call the server sent (name and JSON arguments) as the call record the
# tools run from; the tool is undef when there is no such tool
sub native_call {
    my ($c) = @_;
    my $name = $c->{name} // '';
    my $k    = lc $name;
    my $t    = $tools::TOOLS->{$k};
    my $args = $t ? tools::native_args($k, $c->{arguments}) : undef;
    return {
        id   => $c->{id},
        tool => uc($name),
        k    => $k,
        t    => $t,
        args => $args,
        native => 1,
    };
}

# what the model gets to see of a tool run
sub tool_response {
    my ($tool, $result, $had_error) = @_;
    return "[$tool ERROR_9a78\n$had_error\nERROR_9a78]" if $had_error;
    return "[$tool RESULT_d170\n".($result // '')."\nRESULT_d170]";
}

# the calls the last handle_llm_response ran, native or in the text: jobs::watching reads them
our @CALLS_RUN = ();

sub handle_llm_response {
    my ($resp, $printer_sub, $native) = @_;
    $native //= []; # the calls the server made (native), else the ones in the text
    @CALLS_RUN = ();
    @tools::IMAGES = (); # pictures left over from an interrupted turn
    $ai::TURN_ERRORS = []; # the errors of this turn's results, for stuck_check()
    return (0, 0, []) unless defined $resp and ref($resp) eq 'SCALAR' and (length($$resp // "") or @$native);
    log::info("handling>>".($$resp // '')."<<");
    # with a printer of the caller everything is handed to it in full
    my $brief = (!$printer_sub and tool_display() eq 'brief') ? 1 : 0;
    my $say = $EVENT_SINK ? sub {emit(text => {text => web_text($_[0])})} : sub {
        $TUI->clear();
        print $_[0];
    };
    $printer_sub //= $say;
    # a tool line or a result: for the web page its own block (kind: tool or result),
    # and in the terminal the same text as always
    my $say_tool = sub {
        my ($text, $kind, $full, $extra) = @_;
        return &{$say}($text) unless $EVENT_SINK;
        # the web page: the line, and for a tool line the whole call (opened by a click there)
        emit($kind => {text => web_text($text), (length($full // '') ? (full => web_text($full)) : ()), %{$extra // {}}});
        print to_bytes(web_text($text))."\n";
        return;
    };

    # tools work with bytes, and never run from within a thinking block
    my $msg = to_bytes(strip_thinking($$resp // ''));
    log::info("MSG THINK STRIPPED>>$msg<<");
    my (@rt, @agents, @errs);
    my $announce = sub {
        my ($c) = @_;
        return &{$printer_sub}("${colors::yellow_color1}\[TOOL $c->{tool}\(...))\]${colors::reset_color}\n")
            unless $brief;
        $say_tool->("${colors::yellow_color1}\x{e2}\x{97}\x{8f} $c->{k}${colors::reset_color} ".tool_summary($c)."\n", 'tool', call_full($c));
    };
    my $answer = sub {
        my ($i, $c, $result, $had_error, $secs, $whole) = @_;
        $errs[$i] = (defined $had_error and length $had_error) ? $had_error : undef;
        my $tool_response = tool_response($c->{tool}, $result, $had_error);
        # a call of the server is answered with a tool message, as its API wants
        $rt[$i] = $c->{id}
            ? {role => 'tool', tool_call_id => $c->{id}, content => to_text($had_error // $result // '')}
            : {role => 'user', content => to_text($tool_response)};
        my $changed = scalar(@tools::CHANGES);
        # a result that is not text is shown as its size, not as its bytes (the model still gets all of it)
        my $note = $had_error ? undef : binary_note(tools::without_result_files($result // ''));
        # the web page shows the whole output, collapsed (see output_view); the model still gets the cut copy
        my $web_output = sub {
            my ($full, $is_error) = @_;
            my ($sum, $inline, $id) = output_view($full, $is_error, output_key($c->{id}));
            $say_tool->($sum, 'result', $inline, defined $id ? {output => $id} : undef);
        };
        if(!$brief){
            &{$printer_sub}(defined $note ? "${colors::cyan_color}  $note${colors::reset_color}\n"
                : "${colors::green_color}$tool_response${colors::reset_color}\n");
        } elsif($had_error and $EVENT_SINK){
            $web_output->(tools::without_result_files($whole // $had_error), 1);
        } elsif($had_error){
            my $e = $had_error =~ s/^\[ERROR\] (?:problem running tool '\w+': )?//r;
            # an error is read whole: the web page shows more lines of it than of a result
            $say_tool->($colors::red_color.clip_lines($e, $EVENT_SINK ? 40 : ($::ORIG_ENV{AI_TOOL_LINES} // 8), "  ").$colors::reset_color, 'result');
        } elsif(!$changed or !($::ORIG_ENV{AI_SHOW_DIFF} // 1)){
            # (a file change shows its diff instead)
            if(defined $note){
                $say_tool->($colors::cyan_color."  $note".$colors::reset_color, 'result');
            } elsif($EVENT_SINK){
                $web_output->(tools::without_result_files($whole // $result), 0);
            } else {
                $say_tool->($colors::green_color.clip_lines(tools::without_result_files($result), $::ORIG_ENV{AI_TOOL_LINES} // 8, "  ").$colors::reset_color, 'result');
            }
        }
        show_changes($printer_sub == $say ? $say : undef); # the diff of a file change, then the time
        # how long the call took (not for one that did not run)
        if(defined $secs){
            my $took = "  took ".fmt_secs($secs);
            if($brief){
                $say_tool->($colors::cyan_color.$took.$colors::reset_color, 'result');
            } else {
                &{$printer_sub}("${colors::cyan_color}$took${colors::reset_color}\n");
            }
        }
        # a file the tool wrote is offered on the web page, after its result: a download, and a picture
        # or a sound inline
        if($EVENT_SINK and !$had_error){
            # an OCR text is a block of its own on the page, before the files of the call (the text's file)
            my $ocr = tools::ocr_block($c->{k}, $result);
            emit(ocr => $ocr) if $ocr;
            my @files = tools::offered_files($c->{k}, $c->{args}, $WORKSPACE, $result);
            emit(file => {path => $_, v => tools::file_version($WORKSPACE, $_)}) for @files;
        }
    };
    foreach my $c (@$native ? map {native_call($_)} @$native : parse_tool_calls($msg)){
        my $i = scalar(@rt);
        push @rt, undef;
        push @CALLS_RUN, $c;
        &{$announce}($c);
        if(utils::aborted()){
            &{$answer}($i, $c, "", "[ERROR] not executed, interrupted by user");
        } elsif(!$c->{args}){
            &{$answer}($i, $c, "", malformed_error($c));
        } elsif($c->{k} eq 'agent'){
            # sub-agents are started now and work side by side, their answers
            # are collected below
            push @agents, [$i, $c, agent::launch($c->{args}[0], $c->{args}[1], $c->{args}[2])];
        } else {
            $TUI->set('tool', $c->{k});
            # on the web page a bash or python call can make pictures: the workspace is looked at before and after
            my $before = ($EVENT_SINK and $c->{k} =~ m/\A(?:bash|python)\z/) ? tools::workspace_pictures($WORKSPACE) : undef;
            my $t0 = Time::HiRes::time();
            my ($result, $had_error) = execute_tool($c->{k}, $c->{tool}, $c->{args});
            my $whole = $LAST_OUTPUT;
            my $secs = Time::HiRes::time() - $t0;
            $TUI->unset('tool');
            tool_stat($c->{k}, $secs, $had_error);
            if($before and !$had_error){
                my @made = tools::picture_changes($before, tools::workspace_pictures($WORKSPACE));
                splice(@made, 20) if @made > 20;
                $result .= join('', map {"\n[aicli file] $_"} @made);
            }
            &{$answer}($i, $c, $result, $had_error, $secs, $whole);
        }
    }
    if(@agents){
        agent::wait(map {$_->[2]} @agents);
        @tools::CHANGES = (); # what the agents changed is in the undo journal
        foreach my $e (@agents){
            my ($i, $c, $a) = @$e;
            &{$say}("${colors::yellow_color1}\x{e2}\x{97}\x{8f} agent $a->{id}${colors::reset_color} answered\n") if $brief;
            # an agent's time is from its start to its end (the wait for the others is not its)
            my $secs = ($a->{t1} // Time::HiRes::time()) - ($a->{t0} // Time::HiRes::time());
            my ($result, $had_error) = agent_result($a);
            tool_stat('agent', $secs, $had_error);
            &{$answer}($i, $c, $result, $had_error, $secs);
        }
    }

    # pictures the tools looked at go in a message of their own, after the
    # results: a tool message cannot carry them for every API
    my @pictures = splice(@tools::IMAGES);
    push @rt, {role => 'user', content => to_text(join("\n", map {"Image: $_->{path}"} @pictures)), images => \@pictures}
        if @pictures;

    $ai::TURN_ERRORS = [@errs];
    my $newturns = @rt ? 1 : 0;
    return $newturns, ($newturns ? undef : 0), \@rt;
}

# Loop control. A turn whose results are all errors, the same errors as the turn
# before, is a stuck model: after AI_LOOP_LIMIT such turns in a row (default 4,
# 0 for none) the input is stopped. $stuck is kept by the caller across the turns
# of one input. Returns true when the input has to stop.
sub stuck_check {
    my ($errs, $stuck) = @_;
    my $limit = $::ORIG_ENV{AI_LOOP_LIMIT} // 4;
    my @e = grep {defined} @{$errs // []};
    if(!$limit or !@e or @e != @{$errs // []}){
        %$stuck = ();
        return 0;
    }
    my $text = join("\n", @e);
    if(defined $stuck->{text} and $stuck->{text} eq $text){
        $stuck->{count}++;
    } else {
        %$stuck = (text => $text, count => 1);
    }
    return $stuck->{count} >= $limit ? 1 : 0;
}

# ($result, $error) of a finished sub-agent, as for a tool
sub agent_result {
    my ($a) = @_;
    return (truncate_output($a->{result} // ''), undef) unless defined $a->{error};
    return ("", truncate_output("[ERROR] agent $a->{id} failed: $a->{error}"
        .(length($a->{result} // '') ? "\nIts last answer was:\n$a->{result}" : "")));
}

# Run a tool without waiting for it: $cb is called with ($result, $error), at
# once for the tools that run in this process, from the event loop for the
# ones that fork. For the sub-agents.
sub execute_tool_async {
    my ($k, $tool, $t_args, $cb) = @_;
    my $t  = $tools::TOOLS->{$k};
    my $fn = $t && tools->can(lc $t->{tag});
    return &{$cb}("", "[ERROR] Unknown tool '$tool'") unless $fn;
    return &{$cb}("", "[ERROR] tool '$tool' is not available here") unless tools::available($k);
    return &{$cb}("", "[ERROR] a sub-agent cannot start agents") if $k eq 'agent';
    my $ret = eval {
        local $tools::ASYNC = 1; # forking tools hand back a job instead of waiting
        local $tools::RUNNING = $k; # whose child it is: a job tool's has its own time limit (tools::tool_timeout)
        &{$fn}($t_args);
    };
    if($@){
        chomp(my $err = $@);
        return &{$cb}("", truncate_output("[ERROR] problem running tool '$tool': $err"));
    }
    return &{$cb}(truncate_output($ret // ""), undef) unless ref($ret) eq 'tools::job';
    # a child process (worker), or whatever registers itself in the loop (start)
    my $start = $ret->{start} // sub {
        my ($done) = @_;
        loop::spawn($ret->{worker}, timeout => $ret->{timeout}, on_done => $done);
    };
    &{$start}(sub {
        my $out = eval {&{$ret->{finish}}(@_)};
        if($@){
            chomp(my $err = $@);
            return &{$cb}("", truncate_output("[ERROR] problem running tool '$tool': $err"));
        }
        return &{$cb}(truncate_output($out // ""), undef);
    });
    return;
}

sub execute_tool {
    my ($k, $tool, $t_args) = @_;
    $LAST_OUTPUT = undef;
    my $t  = $tools::TOOLS->{$k};
    my $fn = $t && tools->can(lc $t->{tag});
    return "", "[ERROR] Unknown tool '$tool'" unless $fn;
    return "", "[ERROR] tool '$tool' is not available here" unless tools::available($k);
    # a slow tool runs as a job (package jobs): its call answers the job's id at once, the result comes later
    # (a job flag that is a sub is asked with the call: ocr is a job only when the model reads the picture)
    my $is_job = ref($t->{job}) eq 'CODE' ? $t->{job}->($t_args) : $t->{job};
    if ($is_job and !$tools::ASYNC) {
        my $job = eval {local $tools::ASYNC = 1; local $tools::RUNNING = $k; &{$fn}($t_args)};
        if($@){
            chomp(my $err = $@);
            return "", truncate_output("[ERROR] problem running tool '$tool': $err");
        }
        return truncate_output($job // ""), undef unless ref($job) eq 'tools::job';
        my $rec = eval {jobs::start($k, $job, args => $t_args)};
        if($@){
            chomp(my $err = $@);
            return "", truncate_output("[ERROR] problem running tool '$tool': $err");
        }
        return "job $rec->{id} started ($k): its result comes into the chat when it is done, by itself. Nothing is to do meanwhile: end your answer, and do not ask the job's state again and again (the job tool shows it, and cancels it)"
            .($k eq 'ocr' ? $jobs::OCR_WAIT : ''), undef;
    }
    my $ret = eval {&{$fn}($t_args)};
    if($@){
        chomp(my $err = $@);
        $LAST_OUTPUT = "[ERROR] problem running tool '$tool': $err";
        return "", truncate_output($LAST_OUTPUT);
    }
    $LAST_OUTPUT = $ret // "";
    return truncate_output($ret // ""), undef;
}

# keep the context window alive: cut the middle out of huge tool outputs
# The web page's view of a tool's output: a line with its size, and the output itself (the page opens it on a click, as it
# opens a thinking block). Up to AI_TOOL_INLINE bytes (default 64 KB) it goes in the event; more is kept in the session's
# outputs/ folder (AI_TOOL_OUTPUT_MAX bytes at most, the middle cut beyond that), and the page asks the /output route for it.
# Returns (summary, inline text or undef, output id or undef). $full: the whole output (undef: none).
our $OUTPUT_SEQ = 0;
sub output_key {
    my ($id) = @_;   # a native call's id (the page finds its output by it); else a new key
    my $k = defined $id ? $id : '';
    $k =~ s/[^A-Za-z0-9_-]/_/g;
    return $k if length $k;
    return sprintf("t%d_%d_%d", time, $$, ++$OUTPUT_SEQ);
}

# the line of an output, from its text (characters): "  output: 12 lines, 3.4 KB"
sub output_summary {
    my ($t, $is_error) = @_;
    $t //= '';
    my $bytes = length(to_bytes($t));
    my $lines = ($t =~ tr/\n//) + ((length($t) and $t !~ m/\n\z/) ? 1 : 0);
    my $size  = $bytes < 1024 ? "$bytes bytes" : sprintf("%.1f KB", $bytes / 1024);
    return sprintf("  %s: %d line%s, %s", $is_error ? 'error' : 'output', $lines, $lines == 1 ? '' : 's', $size);
}

sub output_view {
    my ($full, $is_error, $key) = @_;
    my $t = to_text($full // '');
    my $summary = output_summary($t, $is_error);
    my $inline_max = $::ORIG_ENV{AI_TOOL_INLINE} // 65536;
    return ($summary, $t, undef) if length(to_bytes($t)) <= $inline_max;
    return ($summary, undef, undef) unless defined $key and defined $AI_SESSION_DIR;
    my $max = $::ORIG_ENV{AI_TOOL_OUTPUT_MAX} // 16777216;
    my $bytes = to_bytes($t);
    if ($max and length($bytes) > $max) {
        my $half = int($max / 2);
        $bytes = substr($bytes, 0, $half)."\n[... ".(length($bytes) - 2 * $half)." bytes cut to keep the output file small ...]\n".substr($bytes, -$half);
    }
    my $dir = "$AI_SESSION_DIR/outputs";
    mkdir $dir unless -d $dir;
    spew("$dir/$key.txt", $bytes);
    return ($summary, undef, $key);
}

sub truncate_output {
    my ($out) = @_;
    my $max = $::ORIG_ENV{AI_TOOL_MAX_OUTPUT} // 65536;
    return $out if !$max or length($out) <= $max;
    my $half = int($max / 2);
    my $cut  = length($out) - 2 * $half;
    return substr($out, 0, $half)."\n[... $cut bytes truncated ...]\n".substr($out, -$half);
}

#------------------------------------------------------------------------------
# streaming: SSE parsing, thinking/answer separation

# Returns a stream state: feed it raw HTTP chunks with $st->{feed}->($raw), it
# calls $emit->($kind, $text) with $kind 'think' or 'text' for whatever needs
# showing, and collects the answer in $st->{content}.
sub new_stream {
    my ($emit) = @_;
    my $st = {
        rbuf      => '', # unparsed raw bytes
        content   => '', # the assistant answer, <think> blocks included
        reasoning => '', # reasoning sent out-of-band by the API
        pending   => '', # possible start of a <think> tag, not shown yet
        in_think  => 0,
        done      => 0,
        events    => 0,
        error     => undef,
        usage     => undef,
        timings   => undef, # llama.cpp: how fast the prompt and the answer went
    };
    my $content = sub {
        my ($delta) = @_;
        $st->{content} .= $delta;
        $st->{pending} .= $delta;
        while(length($st->{pending})){
            my $tag = $st->{in_think} ? '</think>' : '<think>';
            my $i = index($st->{pending}, $tag);
            if($i >= 0){
                &{$emit}($st->{in_think} ? 'think' : 'text', substr($st->{pending}, 0, $i));
                substr($st->{pending}, 0, $i + length($tag)) = '';
                $st->{in_think} = !$st->{in_think};
                next;
            }
            # a tag can be split over deltas: hold back what may be its start
            my $hold = 0;
            for my $l (reverse 1 .. length($tag) - 1){
                next if $l > length($st->{pending});
                if(substr($st->{pending}, -$l) eq substr($tag, 0, $l)){
                    $hold = $l;
                    last;
                }
            }
            my $show = substr($st->{pending}, 0, length($st->{pending}) - $hold);
            &{$emit}($st->{in_think} ? 'think' : 'text', $show);
            $st->{pending} = $hold ? substr($st->{pending}, -$hold) : '';
            last;
        }
    };
    $st->{event} = sub {
        my ($decoded) = @_;
        return unless ref($decoded) eq 'HASH';
        $st->{events}++;
        # Anthropic Messages API events: the usage comes in two of them, as
        # input and output tokens, kept in the shape of the other APIs
        my $type = $decoded->{type} // '';
        if($type eq 'message_start' or $type eq 'message_delta' or $type eq 'content_block_delta'
            or $type eq 'message_stop' or $type eq 'content_block_start' or $type eq 'ping'){
            my $u = ref($decoded->{message}) eq 'HASH' ? $decoded->{message}{usage} : $decoded->{usage};
            if(ref($u) eq 'HASH'){
                my $cached = $u->{cache_read_input_tokens} // 0;
                $st->{anth_in}  = ($u->{input_tokens} // $st->{anth_in} // 0) + $cached + ($u->{cache_creation_input_tokens} // 0)
                    if defined $u->{input_tokens};
                $st->{anth_cached} = $cached if defined $u->{cache_read_input_tokens};
                $st->{anth_out} = $u->{output_tokens} if defined $u->{output_tokens};
                my ($in, $out) = ($st->{anth_in} // 0, $st->{anth_out} // 0);
                $st->{usage} = {prompt_tokens => $in, completion_tokens => $out, total_tokens => $in + $out,
                    prompt_tokens_details => {cached_tokens => $st->{anth_cached} // 0}};
            }
            if($type eq 'content_block_delta'){
                my $d = $decoded->{delta} // {};
                if(($d->{type} // '') eq 'thinking_delta' and defined $d->{thinking} and length $d->{thinking}){
                    $st->{reasoning} .= $d->{thinking};
                    &{$emit}('think', $d->{thinking});
                } elsif(defined $d->{text} and length $d->{text}){
                    &{$content}($d->{text});
                }
            }
            $st->{done} = 1 if $type eq 'message_stop';
            return;
        }
        $st->{usage} = $decoded->{usage} if ref($decoded->{usage}) eq 'HASH';
        $st->{timings} = $decoded->{timings} if ref($decoded->{timings}) eq 'HASH';
        if(my $e = $decoded->{error}){
            $st->{error} = $decoded;
            return;
        }
        my $msg_entry = ref($decoded->{choices}) eq 'ARRAY' ? ($decoded->{choices}[0] // {}) : {};
        my $d = $msg_entry->{delta} // $msg_entry->{message} // {};
        # tool calls the server parsed itself (OpenAI style): logged, and put
        # together by index, the arguments come in pieces
        if(ref($d->{tool_calls}) eq 'ARRAY'){
            for my $tc (@{$d->{tool_calls}}){
                next unless ref($tc) eq 'HASH';
                log::info("SERVER TOOL CALL DELTA: ".$::JSON->encode($tc));
                my $e = stream_call($st, $tc);
                my $f = ref($tc->{function}) eq 'HASH' ? $tc->{function} : {};
                $e->{id}   //= $tc->{id};
                $e->{name} //= $f->{name};
                $e->{arguments} .= $f->{arguments} // '';
            }
        }
        $st->{finish_reason} = $msg_entry->{finish_reason} if defined $msg_entry->{finish_reason};
        # the loop guard of the server: {type => 'repetition', period, repeats, kind} (see repetition_of)
        $st->{finish_detail} = $msg_entry->{finish_detail} if ref($msg_entry->{finish_detail}) eq 'HASH';
        my $reasoning = $d->{reasoning_content} // $d->{reasoning};
        if(defined $reasoning and !ref($reasoning) and length($reasoning)){
            $st->{reasoning} .= $reasoning;
            &{$emit}('think', $reasoning);
        }
        my $delta = $d->{content} // $msg_entry->{text};
        if(defined $delta and !ref($delta) and length($delta)){
            &{$content}($delta);
        }
    };
    $st->{feed} = sub {
        my ($raw) = @_;
        $st->{rbuf} .= $raw;
        $st->{rbuf} =~ s/\r\n/\n/g;
        # Server-Sent Events: blocks separated by an empty line
        while($st->{rbuf} =~ s/\A(.*?)\n\n//s){
            my $data = join("\n", map {m/^data:[ \t]?(.*)$/ ? $1 : ()} split m/\n/, $1);
            next unless length($data);
            if($data =~ m/^\[DONE\]\s*$/){
                $st->{done} = 1;
                next;
            }
            my $decoded = eval {JSON::XS->new->utf8->decode($data)};
            if($@){
                log::info("Failed to decode SSE event: $data, error: $@");
                next;
            }
            &{$st->{event}}($decoded);
        }
    };
    $st->{finish} = sub {
        if(my @calls = grep {defined} @{$st->{tool_calls} // []}){
            log::info("SERVER TOOL CALLS (finish_reason ".($st->{finish_reason} // "none")."): ".$::JSON->encode(\@calls));
        }
        # what is left is a non streamed (error) reply, or nothing
        if($st->{rbuf} =~ m/\S/){
            my $decoded = eval {JSON::XS->new->utf8->decode($st->{rbuf})};
            if(ref($decoded) eq 'HASH'){
                $st->{rbuf} = '';
                &{$st->{event}}($decoded);
            }
        }
        if(length($st->{pending})){
            &{$emit}($st->{in_think} ? 'think' : 'text', $st->{pending});
            $st->{pending} = '';
        }
    };
    return $st;
}

# Shows thinking and answer in their own color while they stream in
sub new_printer {
    my ($out, %o) = @_;
    my $out_arg = $out; # a printer that was given its output (a test, a pipe) gets no colors of the markdown
    $out //= $EVENT_SINK ? sub {emit(text => {text => web_text($_[0])})} : sub {$TUI->clear(); print $_[0]};
    my $view  = thinking_view(); # spin: a spinner while it thinks; text: streamed; off
    my $tty   = exists $o{tty} ? $o{tty} : (-t STDOUT ? 1 : 0); # the line of how long: a terminal only
    my $thought; # when the thinking started, while it is not streamed
    my ($last, $ends_nl) = ('', 1);
    # hide_tools: the tool call blocks in the answer are not shown, the tool
    # display says what runs. A line is held back until it is clear that it
    # does not start a tool call.
    my ($bol, $hold, $in_tool) = (1, '', undef);
    my $t_rx = tools::rx();
    my $visible = sub {
        my ($text) = @_;
        my $vis = '';
        $hold .= $text;
        while(length($hold)){
            my $nl = index($hold, "\n");
            if(defined $in_tool){
                last if $nl < 0;
                my $line = substr($hold, 0, $nl + 1, '');
                if($line =~ m/^\s*\Q$in_tool\E\s*$/){
                    ($in_tool, $bol) = (undef, 1);
                } elsif($line =~ m/$t_rx/){
                    $in_tool = $1; # the next call, the one before was not closed
                }
            } elsif($bol and $nl < 0){
                last if $hold =~ m{^[ \t]*(?:/{0,3}|///[\w+]*[ \t]*)$}; # may become a tool call
                $bol = 0;
            } elsif($bol){
                my $line = substr($hold, 0, $nl + 1, '');
                if($line =~ m/$t_rx/){
                    $in_tool = $1;
                } else {
                    $vis .= $line;
                }
            } elsif($nl < 0){
                $vis .= $hold;
                $hold = '';
            } else {
                $vis .= substr($hold, 0, $nl + 1, '');
                $bol = 1;
            }
        }
        return $vis;
    };
    # markdown is drawn for the terminal only: a pipe gets the text as it is
    my $md = (($::ORIG_ENV{AI_MARKDOWN} // ((-t STDOUT and !defined $out_arg and !$EVENT_SINK) ? 1 : 0)) ? 1 : 0)
        ? md->new(base => $colors::green_color) : undef;
    # the web interface gets the text itself, thinking as its own kind of event
    my $to_web = ($EVENT_SINK and !defined $out_arg) ? 1 : 0;
    my $p = {};
    my $show = sub {
        my ($kind, $text) = @_;
        if($md){
            if($kind eq 'text'){
                my $drawn = $md->feed($text);
                return unless length $drawn;
                if($last ne 'text'){
                    # the same spacing as below: a line of its own, a blank line after thinking
                    $drawn =~ s/\A\n+//;
                    return unless length $drawn;
                    &{$out}("\n") unless $ends_nl;
                    &{$out}("\n") if length $last;
                }
                &{$out}(to_bytes($drawn));
                ($last, $ends_nl) = ('text', $drawn =~ m/\n\z/ ? 1 : 0);
                return;
            }
            # the answer ends before thinking: the line that is open is drawn first
            if($last eq 'text' and length(my $rest = $md->flush)){
                &{$out}(to_bytes($rest));
                $ends_nl = $rest =~ m/\n\z/ ? 1 : 0;
            }
        }
        if($last ne $kind){
            # thinking and answer each start on a line of their own, without
            # the empty lines models put in between
            $text =~ s/\A\n+//;
            return unless length($text);
            &{$out}("\n") unless $ends_nl;
            &{$out}("\n") if length $last; # a blank line between thinking and answer
        }
        if($to_web){
            return unless length($text); # an empty piece is no text for the page (it would be an empty answer there)
            emit($kind eq 'think' ? 'think' : 'text', {text => web_text($text)});
        } else {
            my $color = $kind eq 'think' ? $colors::think_color : $colors::green_color;
            &{$out}($color.to_bytes($text).$colors::reset_color);
        }
        $last    = $kind;
        $ends_nl = $text =~ m/\n\z/ ? 1 : 0;
    };
    # the thinking is over: a line of how long it took, for a terminal in spin mode
    my $thought_done = sub {
        my $took = Time::HiRes::time() - $thought;
        undef $thought;
        &{$show}('think', sprintf("thought for %.1fs\n", $took)) if $view eq 'spin' and $tty;
    };
    $p->{emit} = sub {
        my ($kind, $text) = @_;
        return unless length($text // '');
        if($kind eq 'think' and $view ne 'text'){
            # not streamed: the status line spins meanwhile
            $thought //= Time::HiRes::time();
            return;
        }
        &{$thought_done}() if defined $thought and $kind eq 'text';
        $text = &{$visible}($text) if $o{hide_tools} and $kind eq 'text';
        return unless length($text);
        &{$show}($kind, $text);
    };
    $p->{finish} = sub {
        &{$thought_done}() if defined $thought;
        # a held back line that never became a tool call
        &{$show}('text', $hold) if length($hold) and !defined $in_tool;
        ($bol, $hold, $in_tool) = (1, '', undef);
        if($md and length(my $rest = $md->flush)){
            &{$out}(to_bytes($rest));
            $ends_nl = $rest =~ m/\n\z/ ? 1 : 0;
        }
        &{$out}("\n") unless $ends_nl;
        ($last, $ends_nl) = ('', 1);
    };
    return $p;
}

# A web page as text: no scripts and styles, links as [text](url), headings
# and list items marked, blocks on their own lines.
sub html_to_text {
    my ($html, $content_type) = @_;
    my ($charset) = ($content_type // '') =~ m/charset\s*=\s*["']?([\w.:-]+)/i;
    ($charset) = $html =~ m/<meta[^>]+charset\s*=\s*["']?([\w.:-]+)/i unless $charset;
    if($charset and $charset !~ m/^utf-?8$/i){
        $html = eval {Encode::decode($charset, $html)} // $html;
    } else {
        utf8::decode($html);
    }
    my ($title) = $html =~ m{<title\b[^>]*>(.*?)</title\s*>}is;
    $html =~ s/<!--.*?-->//gs;
    $html =~ s{<(script|style|noscript|svg|head|title|template|iframe)\b.*?</\1\s*>}{ }gis;
    $html =~ s{<a\b[^>]*?\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))[^>]*>(.*?)</a\s*>}{
        my ($href, $text) = ($1 // $2 // $3, $4);
        $text =~ s/<[^>]+>//g;
        $text =~ s/\s+/ /g;
        ($href =~ m/^(?:#|javascript:)/i or $text !~ m/\S/) ? $text : "[$text]($href)";
    }gise;
    $html =~ s{<h([1-6])\b[^>]*>}{"\n\n".('#' x $1).' '}gie;
    $html =~ s{<li\b[^>]*>}{\n- }gi;
    $html =~ s{<(?:br|hr)\b[^>]*>|</?(?:p|div|tr|table|ul|ol|pre|blockquote|section|article|header|footer|nav|form|h[1-6])\b[^>]*>}{\n}gi;
    $html =~ s{</t[dh]\s*>}{ | }gi;
    $html =~ s/<[^>]+>//g;
    my %ent = (amp => '&', lt => '<', gt => '>', quot => '"', apos => "'", nbsp => ' ',
        mdash => "\x{2014}", ndash => "\x{2013}", hellip => "\x{2026}", copy => "\x{a9}", laquo => "\x{ab}", raquo => "\x{bb}");
    my $entity = sub {
        my ($e) = @_;
        return chr(hex($1)) if $e =~ m/^#x([0-9a-f]+)$/i;
        return chr($1) if $e =~ m/^#(\d+)$/;
        return $ent{lc $e} // "&$e;";
    };
    foreach my $t ($html, $title){
        next unless defined $t;
        $t =~ s/&(#x[0-9a-f]+|#\d+|\w+);/$entity->($1)/gie;
        $t =~ s/\r//g;
        $t =~ s/[ \t\x{a0}]+/ /g;
        $t =~ s/ ?\n ?/\n/g;
        $t =~ s/\n{3,}/\n\n/g;
        $t =~ s/\A\s+//;
        $t =~ s/\s+\z//;
    }
    $title =~ s/\s+/ /g if defined $title;
    return to_bytes((length($title // '') ? "Title: $title\n\n" : "").$html."\n");
}

# how tool calls are shown: "brief" (one line per call, the first lines of the
# result, a diff for file changes) or "full" (the call as the model wrote it,
# the complete result)
sub tool_display {
    return lc($::ORIG_ENV{AI_TOOL_DISPLAY} // 'brief') eq 'full' ? 'full' : 'brief';
}

sub term_width {
    my $w = $::T ? eval {($::T->get_screen_size())[1]} : undef;
    return $w || $::ORIG_ENV{COLUMNS} || 100;
}

# a text for the terminal: at most $max lines, lines cut to the width
# A text the screen can show is UTF-8 without NUL bytes. A binary file is neither: its bytes are not text.
sub is_binary {
    my ($s) = @_;
    return 0 unless defined $s;
    my $b = utf8::is_utf8($s) ? Encode::encode('UTF-8', $s) : $s;
    return 1 if index($b, "\0") >= 0;
    return (eval {Encode::decode('UTF-8', $b, Encode::FB_CROAK() | Encode::LEAVE_SRC()); 0}) // 1;
}

# What the screen and the page show of a result that is not text: its size, not its bytes (the model still
# gets all of it). undef for a text.
sub binary_note {
    my ($s) = @_;
    return undef unless is_binary($s);
    my $b = utf8::is_utf8($s) ? Encode::encode('UTF-8', $s) : $s;
    return "not text, ".length($b)." bytes: not shown here";
}

sub clip_lines {
    my ($text, $max, $prefix) = @_;
    $prefix //= '';
    # the web page wraps its own lines: nothing is cut across, only the count of lines
    my $width = $EVENT_SINK ? 0 : term_width() - length($prefix) - 1;
    $width = 20 if $width and $width < 20;
    my @lines = split m/\n/, $text // '';
    my $more = ($max and @lines > $max) ? @lines - $max : 0;
    splice(@lines, $max) if $more;
    my $r = join('', map {
        my $l = to_text($_) =~ s/\t/    /gr =~ s/[^\P{Cc}]//gr;
        $l = substr($l, 0, $width - 1)."\x{2026}" if $width and length($l) > $width;
        $prefix.to_bytes($l)."\n";
    } @lines);
    $r .= $prefix."... +$more more line".($more == 1 ? "" : "s")."\n" if $more;
    return $r;
}

# one line that says what a tool call is about: its first argument
# what a sub-agent does, as it does it: one line above the status (AI_AGENT_VIEW=0 hides it)
sub agent_view {
    my ($who, $text) = @_;
    return unless $::ORIG_ENV{AI_AGENT_VIEW} // 1;
    $TUI->clear();
    $text =~ s/\s+/ /g;
    my $max = $TUI->width() - 2;
    $text = substr($text, 0, $max - 1).'...' if $max > 4 and length($text) > $max;
    print "${colors::blue_color3}\x{e2}\x{97}\x{8b} $who: $text${colors::reset_color}\n";
    return;
}

our $CALL_ARG_MAX = 4000; # characters of an argument the page's view of a call keeps

# the whole call, as the web page shows it when its tool line is opened: the tool's name, then each
# argument in full (a value's further lines indented under it). Bytes, as the arguments are.
sub call_full {
    my ($c) = @_;
    my $t = $tools::TOOLS->{$c->{k} // ''} or return '';
    my $args = $c->{args};
    my @lines = (($c->{tool} // uc($c->{k})).(ref($args) eq 'ARRAY' ? '' : ' (its arguments are not readable)'));
    return join("\n", @lines) unless ref($args) eq 'ARRAY';
    my @names = tools::arg_names($t);
    for my $i (0 .. $#names) {
        my $v = $args->[$i] // '';
        $v = '(empty)' if $v eq '';
        # a long argument (a file's content) is cut: the page's events stay small (see ui::publish)
        my $text = to_text($v);
        if (length($text) > $CALL_ARG_MAX) {
            $v = to_bytes(substr($text, 0, $CALL_ARG_MAX)."\n(cut: ".(length($text) - $CALL_ARG_MAX)." more characters)");
        }
        $v =~ s/\n/\n    /g;
        push @lines, "  $names[$i]: $v";
    }
    return join("\n", @lines);
}

sub tool_summary {
    my ($c) = @_;
    my @lines = grep {m/\S/} split m/\n/, ($c->{args} // [])->[0] // '';
    return '' unless @lines;
    my $s = to_text($lines[0]) =~ s/^\s+//r =~ s/\s+/ /gr;
    my $max = term_width() - length($c->{k}) - 16;
    $max = 20 if $max < 20;
    $s = substr($s, 0, $max - 1)."\x{2026}" if length($s) > $max;
    $s .= " (+".(@lines - 1)." lines)" if @lines > 1;
    return to_bytes($s);
}

# Line diff of two texts: a list of [op, line] with op ' ', '-' or '+'.
# Common start and end are skipped first, the rest is a longest common
# subsequence (or, when that would get too big, everything out, everything in).
sub diff_lines {
    my ($old, $new) = @_;
    my @a = split m/\n/, $old // '', -1;
    my @b = split m/\n/, $new // '', -1;
    pop @a if @a and $a[-1] eq '';
    pop @b if @b and $b[-1] eq '';
    my ($s, $e) = (0, 0);
    $s++ while $s < @a and $s < @b and $a[$s] eq $b[$s];
    $e++ while $e < @a - $s and $e < @b - $s and $a[-1 - $e] eq $b[-1 - $e];
    my @ma = @a[$s .. $#a - $e];
    my @mb = @b[$s .. $#b - $e];
    my @mid;
    if(@ma * @mb > 4_000_000 or !@ma or !@mb){
        @mid = ((map {['-', $_]} @ma), (map {['+', $_]} @mb));
    } else {
        my @l = map {[(0) x (@mb + 1)]} 0 .. @ma;
        for(my $i = $#ma; $i >= 0; $i--){
            for(my $j = $#mb; $j >= 0; $j--){
                $l[$i][$j] = $ma[$i] eq $mb[$j] ? $l[$i + 1][$j + 1] + 1
                    : $l[$i + 1][$j] >= $l[$i][$j + 1] ? $l[$i + 1][$j] : $l[$i][$j + 1];
            }
        }
        my ($i, $j) = (0, 0);
        while($i < @ma and $j < @mb){
            if($ma[$i] eq $mb[$j]){
                push @mid, [' ', $ma[$i]]; $i++; $j++;
            } elsif($l[$i + 1][$j] >= $l[$i][$j + 1]){
                push @mid, ['-', $ma[$i++]];
            } else {
                push @mid, ['+', $mb[$j++]];
            }
        }
        push @mid, ['-', $ma[$i++]] while $i < @ma;
        push @mid, ['+', $mb[$j++]] while $j < @mb;
    }
    return ((map {[' ', $_]} @a[0 .. $s - 1]), @mid, (map {[' ', $_]} @a[@a - $e .. $#a]));
}

# The rows of a diff: changed lines with $context lines around them, a hunk row ('@@', with the
# line number of the old file) where a gap starts, at most $max lines (then a '...' row). Each
# line row has its op ('+', '-' or ' '), and its text as [class, text] tokens (highlight.pm, by the
# language of $o{path}; the removed lines are coloured by the old file, the others by the new one).
# Returns (\@rows, $added, $removed); no rows when nothing changed.
sub diff_rows {
    my ($old, $new, %o) = @_;
    my $context = $o{context} // 2;
    $old = to_text($old // ''); # the lines are text here, as the page and the highlighter need
    $new = to_text($new // '');
    my @d = diff_lines($old, $new);
    my ($added, $removed) = (scalar(grep {$_->[0] eq '+'} @d), scalar(grep {$_->[0] eq '-'} @d));
    return ([], 0, 0) unless $added or $removed;
    my $lang = highlight::language($o{path} // $o{lang});
    my ($old_tok, $new_tok) = $lang
        ? (highlight::lines(highlight::tokens($lang, $old)), highlight::lines(highlight::tokens($lang, $new)))
        : ([], []);
    # which lines to show
    my @keep = (0) x @d;
    foreach my $i (grep {$d[$_][0] ne ' '} 0 .. $#d){
        $keep[$_] = 1 for grep {$_ >= 0 and $_ <= $#d} $i - $context .. $i + $context;
    }
    my @rows;
    my ($ln, $shown, $gap, $oi, $ni) = (1, 0, 1, 0, 0);
    my $max = $o{max} // 0;
    foreach my $i (0 .. $#d){
        my ($op, $line) = @{$d[$i]};
        if($keep[$i]){
            if($max and $shown >= $max){
                push @rows, {op => '...'};
                last;
            }
            push @rows, {op => '@@', ln => $ln} if $gap;
            $gap = 0;
            my $tok = $op eq '-' ? $old_tok->[$oi] : $new_tok->[$ni];
            $tok = [['', $line]] unless $lang;
            my @t = map {[$_->[0], $_->[1] =~ s/\t/    /gr =~ s/[^\P{Cc}]//gr]} @{$tok // []};
            push @rows, {op => $op, t => \@t};
            $shown++;
        } else {
            $gap = 1;
        }
        $ln++ if $op ne '+';
        $oi++ if $op ne '+';
        $ni++ if $op ne '-';
    }
    return (\@rows, $added, $removed);
}

# the tokens of a line cut to $n characters, the cut marked with an ellipsis
sub _clip_tokens {
    my ($t, $n) = @_;
    my $total = 0;
    $total += length $_->[1] for @$t;
    return @$t if $total <= $n;
    my @out;
    my $left = $n - 1;
    foreach my $tok (@$t){
        last if $left <= 0;
        my $s = length($tok->[1]) > $left ? substr($tok->[1], 0, $left) : $tok->[1];
        push @out, [$tok->[0], $s];
        $left -= length $s;
    }
    push @out, ['', "\x{2026}"];
    return @out;
}

# A diff for the terminal (the rows of diff_rows, coloured): returns ($text, $added, $removed).
sub format_diff {
    my ($old, $new, %o) = @_;
    my ($rows, $added, $removed) = diff_rows($old, $new, %o);
    return ('', 0, 0) unless @$rows;
    my ($out, $width) = ('', term_width() - 4);
    foreach my $r (@$rows){
        if($r->{op} eq '@@'){
            $out .= "  ${colors::cyan_color}\@\@ line $r->{ln} \@\@${colors::reset_color}\n";
        } elsif($r->{op} eq '...'){
            $out .= "  ${colors::cyan_color}... the diff goes on${colors::reset_color}\n";
        } else {
            my $op = $r->{op};
            my $color = $op eq '+' ? $colors::green_color : $op eq '-' ? $colors::red_color : '';
            my $body = '';
            foreach my $tok (_clip_tokens($r->{t}, $width)){
                my ($cls, $txt) = @$tok;
                $txt = to_bytes($txt);
                $body .= $cls eq '' ? $txt : highlight::ansi($cls).$txt.$colors::reset_color.$color;
            }
            $out .= "  $color$op $body".($color ? $colors::reset_color : '')."\n";
        }
    }
    return ($out, $added, $removed);
}

# show the file changes the tools just made (and forget them). The terminal gets the diff as text;
# the web page gets it as a `diff` event (its rows), a binary file as its name only.
sub show_changes {
    my ($printer) = @_;
    my @changes = splice(@tools::CHANGES);
    return unless $printer and ($::ORIG_ENV{AI_SHOW_DIFF} // 1);
    foreach my $ch (@changes){
        my $new = defined $ch->{old} ? 0 : 1;
        if($ch->{binary}){
            # a picture or a sound: there is no diff of its bytes
            if($EVENT_SINK){
                emit(diff => {path => $ch->{path}, new => $new, binary => 1});
            } else {
                &{$printer}("  ${colors::cyan_color}$ch->{path}".($new ? " (new)" : "").": a binary file${colors::reset_color}\n");
            }
            next;
        }
        if($EVENT_SINK){
            my ($rows, $added, $removed) = diff_rows($ch->{old}, $ch->{new},
                path => $ch->{path}, max => $::ORIG_ENV{AI_DIFF_LINES} // 40);
            next unless @$rows;
            # a line is cut at a length the page can take (an event has a size limit, see ui.pm)
            $_->{t} = [_clip_tokens($_->{t}, 2000)] for grep {$_->{t}} @$rows;
            emit(diff => {path => $ch->{path}, new => $new, added => $added, removed => $removed, rows => $rows});
            next;
        }
        my ($diff, $added, $removed) = format_diff($ch->{old}, $ch->{new},
            path => $ch->{path}, max => $::ORIG_ENV{AI_DIFF_LINES} // 40);
        next unless length($diff);
        &{$printer}("  ${colors::cyan_color}$ch->{path}".($new ? " (new)" : "").": +$added -$removed${colors::reset_color}\n$diff");
    }
    return;
}

sub format_api_error {
    my ($decoded, $fallback) = @_;
    my $emsg = "ERROR: ";
    my $e = ref($decoded) eq 'HASH' ? $decoded->{error} : undef;
    if(ref($e) eq 'HASH'){
        $emsg .= join(": ", grep {defined and length} $e->{code}, $e->{message} // $e->{type});
        if(ref($e->{metadata}) eq 'HASH' and ref($e->{metadata}{headers}) eq 'HASH'){
            my $h = $e->{metadata}{headers};
            $emsg .= ", limit: $h->{'X-RateLimit-Limit'}"
                if defined $h->{'X-RateLimit-Limit'};
            $emsg .= ", remaining: $h->{'X-RateLimit-Remaining'}"
                if defined $h->{'X-RateLimit-Remaining'};
            $emsg .= ", reset: ".POSIX::strftime("%F %T", gmtime(($h->{'X-RateLimit-Reset'} // 0) =~ s/^(.*)?...$/$1/gr))
                if defined $h->{'X-RateLimit-Reset'};
        }
    } elsif(defined $e and length($e)){
        $emsg .= ref($e) ? $::JSON->encode($e) : $e;
    } else {
        $emsg .= $fallback // "unknown error";
    }
    return $emsg;
}

# durations of rate limit headers: seconds ("12", "0.5"), go style ("6m0s",
# "250ms"), or a point in time (epoch seconds or milliseconds)
sub parse_duration {
    my ($v) = @_;
    return unless defined $v and length($v);
    if($v =~ m/^\d+(?:\.\d+)?$/){
        return $v / 1000 - time() if $v > 1e11; # epoch ms
        return $v - time()        if $v > 1e9;  # epoch s
        return $v + 0;
    }
    return unless $v =~ m/^(?:[\d.]+(?:ms|h|m|s))+$/;
    my %f = (h => 3600, m => 60, s => 1, ms => 0.001);
    my $d = 0;
    $d += $1 * $f{$2} while $v =~ m/([\d.]+)(ms|h|m|s)/g;
    return $d;
}

# how long the API wants us to wait after a rate limit, undef if it didn't say
sub rate_limit_wait {
    my ($headers, $decoded) = @_;
    my $h = {%{$headers // {}}};
    my $e = ref($decoded) eq 'HASH' ? $decoded->{error} : undef;
    if(ref($e) eq 'HASH' and ref($e->{metadata}) eq 'HASH' and ref($e->{metadata}{headers}) eq 'HASH'){
        $h->{lc $_} //= $e->{metadata}{headers}{$_} for keys %{$e->{metadata}{headers}};
    }
    my $ms = parse_duration($h->{'retry-after-ms'});
    return $ms / 1000 if defined $ms;
    my $ra = parse_duration($h->{'retry-after'});
    return $ra if defined $ra;
    my @w = sort {$a <=> $b} grep {defined and $_ > 0} map {parse_duration($h->{$_})} grep {m/^x-ratelimit-reset/} keys %$h;
    return $w[0];
}

# What to make of a failed request: {code, retryable, wait, context}
#   retryable: worth another try (rate limit, overload, network)
#   wait:      seconds the API asked to wait
#   context:   the conversation does not fit the context window of the model
sub classify_error {
    my ($code, $decoded, $text, $headers) = @_;
    my $e     = ref($decoded) eq 'HASH' ? $decoded->{error} : undef;
    my $ecode = ref($e) eq 'HASH' ? ($e->{code} // $e->{status} // '') : '';
    $code = $ecode if (!$code or $code == 200) and !ref($ecode) and $ecode =~ m/^\d{3}$/;
    my %i = (code => $code || 0);
    my $msg = join(' ', grep {defined and !ref} $text, ref($e) eq 'HASH' ? @{$e}{qw(message type code)} : $e);
    if($msg =~ m/context[ _](?:length|window|size)|maximum context|too many tokens|prompt is too long|exceeds? the (?:available )?context|reduce the length/i){
        $i{context} = 1;
        return \%i;
    }
    my $rate = ($i{code} == 429 or $msg =~ m/rate.?limit|too many requests/i) ? 1 : 0;
    $i{retryable} = 1
        if $rate
        or !$i{code} # no HTTP status at all: refused, reset, timeout
        or grep({$i{code} == $_} 408, 425, 500, 502, 503, 504, 529)
        or $msg =~ m/overloaded|temporarily|try again/i;
    $i{wait} = rate_limit_wait($headers, $decoded) if $rate;
    return \%i;
}

# One request to the LLM with the given messages, streamed to the terminal
# (not shown with quiet => 1).
# Returns ($content, $error, $info): $content is what the assistant said so
# far (can be partial on error), $error is undef on success, $info has the
# token usage, timing and, on error, what classify_error() says.
# In web mode (the event sink is set) a line of what happens goes to stderr,
# the terminal the server runs in: always, not only with --debug.
sub web_note {
    return unless $EVENT_SINK;
    my ($msg) = @_;
    my @t = localtime;
    printf STDERR "%02d:%02d:%02d %s\n", $t[2], $t[1], $t[0], $msg;
    return;
}

# Who a request is for: the account of the session's project in the web interface (the project is
# account/project, and the account is the user's ID), else 'local' (the terminal chat).
sub request_user {
    my $project = session_project($AI_SESSION // '');
    return length($project) ? (split m{/}, $project)[0] : 'local';
}

# A request to the model, stamped for the log: when (UTC), for whom, and a checksum of the body sent. Someone
# who asks about an error gives the stamp, and the log finds the request. The same body has the same checksum;
# the time tells the tries apart.
sub request_stamp {
    my ($body) = @_;
    my @t = gmtime;
    return sprintf("%04d-%02d-%02dT%02d:%02d:%02dZ user=%s sum=%s", $t[5] + 1900, $t[4] + 1, @t[3, 2, 1, 0],
        request_user(), substr(Digest::SHA::sha256_hex($body // ''), 0, 16));
}

# Set for a turn that carries pictures (chat_completion). The request then gets a note on its last user message: the picture is
# shown as it is, and it is not cropped, resized or converted unless the user asks for that. The note is added to a copy of the
# messages, so the stored conversation and its system prompt do not change.
our $TURN_PICTURES = 0;
our $PICTURE_BY; # the model that looked at the turn's pictures (picture_check), named in the usage line
sub picture_note_msgs {
    my ($msgs) = @_;
    return $msgs unless $TURN_PICTURES;
    my @m = @$msgs;
    my $last;
    for my $i (0 .. $#m) { $last = $i if ($m[$i]{role} // '') eq 'user' }
    return $msgs unless defined $last;
    my %u = %{$m[$last]};
    my $paths = join(" and ", map {$_->{path} // ()} @{$u{images} // []});
    $u{content} = to_text($u{content}) . "\n\n(The picture with this message is shown to you as it is. Do not crop, resize or convert it "
                 ."unless the user asks for that; the convert tool is for what the user asks."
                 .(length $paths && tools::picture_ocr() ? " When the user wants the text in the picture (write it out, transcribe, copy, "
                     ."read or translate a page, a letter, a receipt, a form, a table), do not read it yourself: call the ocr tool first, "
                     ."once for each picture, with input $paths, and with question when the user wants more than the text itself. It reads text much better than you do. For any other question about the "
                     ."picture, look at it yourself." : '').")";
    $m[$last] = \%u;
    return \@m;
}

sub request_completion {
    my ($msgs, %o) = @_;
    my $req = build_request(picture_note_msgs($msgs));
    return ('', "ERROR: no raw prompt format known for model '".($SESSION_MODEL // '')."' (AI_RAW)", {})
        unless defined $req;
    log::info($req);
    log::info("Requesting completion from AI API $AI_URL with ".(length($api_key // '') ? 'an' : 'no')." api key");

    STDOUT->autoflush(1);
    STDERR->autoflush(1);
    my $stamp = request_stamp($req);
    my $attempt = ($o{attempt} // 0) + 1;
    my $info = {t_start => Time::HiRes::time(), ref => $stamp};
    my $where = ($AI_PROVIDER // '').'/'.($SESSION_MODEL // '<server default>');
    log::notice("REQUEST $stamp attempt $attempt to $where at $AI_URL");
    # while it waits, a line now and then: a model that is loading takes a while
    my ($waited, $ended, $tick) = (0, 0, undef);
    $tick = sub {
        return if $ended;
        $waited += 30;
        web_note("still waiting for $where after ${waited}s (the Stop button ends the wait)");
        loop::timer(30, $tick);
    };
    loop::timer(30, $tick) if $EVENT_SINK;
    my $printer = new_printer($o{quiet} ? sub {} : undef, hide_tools => (tool_display() eq 'brief' ? 1 : 0));
    # the status line tells that we wait, until there is something to show
    $TUI->set('model', $o{quiet} ? 'summarizing' : 'waiting for model');
    emit(wait => {text => 'waiting for model'}) unless $o{quiet}; # the web page's spinner
    my $st;
    $st = new_stream(sub {
        my ($kind) = @_;
        $info->{t_first} //= Time::HiRes::time();
        if($o{quiet}){
            # nothing is shown of it
        } elsif($TUI->bar()){
            $TUI->set('model', $kind eq 'think' ? 'thinking' : 'answering');
        } else {
            $TUI->unset('model'); # one line: the text itself is in its place now
        }
        &{$printer->{emit}}(@_);
    });
    # how far the answer is, while it comes in
    my $cpt = load_usage()->{chars_per_token} || 3.5;
    $TUI->info(live => sub {
        return '' unless $info->{t_first};
        my $tokens = (length($st->{content}) + length($st->{reasoning})) / $cpt;
        my $took   = Time::HiRes::time() - $info->{t_first};
        return sprintf("%s~%s%s", tui::glyph(q(down)), fmt_k($tokens), $took > 0.5 ? sprintf(" %.0f/s", $tokens / $took) : "");
    }) if $TUI->bar();
    my $r = utils::http("post", $AI_URL, $req, $api_key, sub {
        my ($ch, $raw) = @_;
        $raw //= $ch; # WWW::Curl::Easy: <data>, <user_ref>, Net::Curl::Easy: <handle>, <data>
        log::info("GOT STREAM ".do {local $_ = $raw; chomp; chomp; $_});
        return 0 if utils::aborted(); # stops the transfer
        &{$st->{feed}}($raw);
        return length($raw);
    }, provider_headers($api_key));
    $TUI->info(live => undef);
    $TUI->unset('model');
    &{$st->{finish}}();
    &{$printer->{finish}}();
    $info->{t_end} = Time::HiRes::time();
    $info->{usage} = $st->{usage};
    $info->{timings} = $st->{timings};
    $info->{reasoning} = $st->{reasoning}; # out of band: not in the answer, kept in the meta file
    $ended = 1;
    $tick = undef;

    if (utils::aborted()) {
        web_note("interrupted: $where");
        return ($st->{content}, "interrupted", $info);
    }
    my ($err, $c) = completion_result($st, !defined $r, $utils::http_error, $utils::http_code, \%utils::http_headers);
    log::notice(sprintf("REQUEST %s attempt %d: %s, %d characters, %.1fs", $stamp, $attempt,
        ($err ? "error: ".(ref($err) ? 'see the log' : $err) : 'ok'),
        length($st->{content} // ''), $info->{t_end} - $info->{t_start}));
    $info->{$_} = $c->{$_} for keys %$c;
    $info->{tool_calls} = stream_tool_calls($st);
    $info->{finish_detail} = $st->{finish_detail}; # the loop guard's word, see repetition_of
    return ($st->{content}, $err, $info);
}

# headers of the API request for this provider, undef for the usual ones
sub provider_headers {
    my ($key) = @_;
    my $fn = "provider::$AI_PROVIDER"->can("headers") // provider->can("headers");
    return &{$fn}($key);
}

# A message with pictures (the image tool) goes to the API as content parts:
# its text, then each picture as a data URL. The chat file keeps the pictures
# as they are; this is only the form the request takes.
# (FORCE_PICTURES, set by look: the picture goes to the model it asks, whatever the chat's own flags say)
our $FORCE_PICTURES;
sub wire_message {
    my ($m) = @_;
    # a translation (the translate tool): TranslateGemma's one item, the text (or a picture) with its language codes
    if (ref($m->{translate}) eq 'HASH') {
        my %w = %$m;
        my $l = delete $w{translate};
        $w{content} = [$l->{image}
            ? {type => 'image', source_lang_code => $l->{source}, target_lang_code => $l->{target},
               url => "data:$l->{image}{mime};base64,$l->{image}{data}"}
            : {type => 'text', source_lang_code => $l->{source}, target_lang_code => $l->{target}, text => $m->{content} // ''}];
        delete $w{images};
        return \%w;
    }
    # the pictures of this message were looked at by another model (picture_check): the chat's model gets the text only
    return $m unless ref($m->{images}) eq 'ARRAY' and @{$m->{images}};
    my %w = %$m;
    delete $w{images};
    my $sees = defined $m->{seen_by} ? 0 : defined $FORCE_PICTURES ? $FORCE_PICTURES : current_vision(); # seen_by: looked at by another model
    if (!$sees) { # a model that sees no pictures gets their names
        $w{content} = picture_text($m);
        return \%w;
    }
    $w{content} = [{type => 'text', text => $m->{content} // ''},
        map {+{type => 'image_url', image_url => {url => "data:$_->{mime};base64,$_->{data}"}}} @{$m->{images}}];
    return \%w;
}

# the JSON body of a completion request for these messages, undef when the
# provider has no format for it
sub build_request {
    my ($msgs) = @_;
    my $w   = $::ORIG_ENV{AI_RAW} ? "raw" : "req";
    my $fn  = "provider::$AI_PROVIDER"->can($w) // provider->can($w);
    my $req = &{$fn}(@$msgs)
        or return;
    return $::JSON->encode($req);
}

# The loop of a reply the server ended as a repetition: its finish_detail ({type => 'repetition', period, repeats, kind}),
# undef for any other reply. The loop is no error: the reply is kept with one copy of the repeats (trim_repetition).
sub repetition_of {
    my ($info) = @_;
    my $d = ref($info) eq 'HASH' ? $info->{finish_detail} : undef;
    return undef unless ref($d) eq 'HASH' and ($d->{type} // '') eq 'repetition';
    return $d;
}

# the loop in words for the note and the log: the period in characters and the copies (the server's count when none is found here)
sub loop_text {
    my ($loop, $copies) = @_;
    return ($loop->{period} // "?")." characters ".($copies || $loop->{repeats} || "?")." times";
}

# The text of a reply that repeats itself, with one copy of the repeated part: the last `period` characters are a copy, and the
# copies before them that are equal to it (counted from the end, in whole copies) are cut down to one. Returns (the text kept,
# the copies counted, the one kept included); (the text, 0) when the text does not end in a loop. A period that is not a positive
# whole number, or more than half the text, is no loop. Linear in the length: each copy is compared once.
sub trim_repetition {
    my ($text, $period) = @_;
    $text //= '';
    return ($text, 0) unless defined $period and "$period" =~ m/\A[1-9][0-9]*\z/ and $period <= length($text) / 2;
    my $n = length $text;
    my $copy = substr($text, $n - $period); # the last copy
    my ($copies, $start) = (1, $n - $period); # start: where the last copy begins
    while ($start >= $period and substr($text, $start - $period, $period) eq $copy) {
        $copies++;
        $start -= $period;
    }
    return ($text, 0) if $copies < 2;
    return (substr($text, 0, $n - ($copies - 1) * $period), $copies);
}

# How a request ended: ($error, {what classify_error() says}), $error is undef
# when all is well. $st is the stream state the reply went through.
sub completion_result {
    my ($st, $failed, $http_error, $code, $headers) = @_;
    my $err;
    if($st->{error}){
        $err = format_api_error($st->{error});
    } elsif($failed){
        log::info("GOT ERROR RESPONSE REMAINING >>$st->{rbuf}<<");
        $err = format_api_error(undef, join(": ", grep {length} $http_error // '', $st->{rbuf} =~ s/\s+\z//r));
    } elsif(!$st->{events} and $st->{rbuf} =~ m/\S/){
        return ("ERROR: unexpected reply: $st->{rbuf}", {});
    }
    return (undef, {}) unless defined $err;
    return ($err, classify_error($code, $st->{error}, $err, $headers));
}

# the system prompt of a sub-agent: the prompt of the session, the tools
# (without the agent tool) and what it is there for
sub subagent_prompt {
    my $prompt = slurp($PROMPT_FILE // '') // '';
    $prompt .= prompt::coder::prompt(exclude => ['agent', 'image', 'read_document']) unless native_calls(); # the text syntax, see system_prompt()
    $prompt .= "\n\nYou are a sub-agent: another agent gave you the task below, the user is not here and you cannot ask questions. "
              ."Work on it with your tools. Your final answer, the one without a tool call, is all the other agent gets to see: "
              ."report what you found or did, complete but without the detours.\n";
    return $prompt.prompt_context();
}

#------------------------------------------------------------------------------
# token usage: counted per session, used for the context window and the budget

sub load_usage {
    my $u = eval {JSON::XS::decode_json(slurp("$AI_SESSION_DIR/usage") // '{}')};
    return ref($u) eq 'HASH' ? $u : {};
}

sub save_usage {
    my ($u) = @_;
    spew("$AI_SESSION_DIR/usage", JSON::XS->new->utf8->canonical->encode($u)."\n");
    return;
}

sub chars_of {
    my $n = 0;
    $n += length(to_bytes($_->{content} // '')) for @_;
    # the calls of the server are text too (name and JSON arguments)
    for my $call (map {@{$_->{tool_calls} // []}} @_){
        $n += length($call->{function}{name} // '') + length($call->{function}{arguments} // '');
    }
    # a picture costs about 1500 tokens, here as the characters of that
    $n += 6000 * @{$_->{images} // []} for @_;
    return $n;
}

# tokens of messages: an estimate from their size, calibrated with what the
# API reported for this session so far
sub estimate_tokens {
    my (@msgs) = @_;
    my $cpt = load_usage()->{chars_per_token} || 3.5;
    return int(chars_of(@msgs) / $cpt) + 4 * @msgs;
}

# Account one request. Returns (prompt tokens, completion tokens, estimated?)
sub record_usage {
    my ($msgs, $resp, $info) = @_;
    my $u  = load_usage();
    my $us = ref($info->{usage}) eq 'HASH' ? $info->{usage} : {};
    my ($in, $out, $est) = ($us->{prompt_tokens}, $us->{completion_tokens}, 0);
    if(defined $in and $in =~ m/^\d+$/ and $in > 0){
        $out //= ($us->{total_tokens} // $in) - $in;
        # learn how big a token is for this model and this kind of text
        if($in >= 50){
            my $cpt = chars_of(@$msgs) / $in;
            $cpt = 1.5 if $cpt < 1.5;
            $cpt = 8   if $cpt > 8;
            $u->{chars_per_token} = sprintf("%.2f", $cpt) + 0;
        }
    } else {
        $est = 1;
        $in  = estimate_tokens(@$msgs);
        $out = int(length(to_bytes($resp)) / ($u->{chars_per_token} || 3.5));
        $u->{estimated} = 1;
    }
    $u->{requests}++;
    $u->{prompt_tokens}     += $in;
    $u->{completion_tokens} += $out;
    $u->{total_tokens}       = $u->{prompt_tokens} + $u->{completion_tokens};
    $u->{last_prompt_tokens}     = $in;
    $u->{last_completion_tokens} = $out;
    save_usage($u);
    return ($in, $out, $est);
}

# Account one tool call of the session: its count, the errors, the seconds it took (the usage file
# keeps the totals per tool; /usage shows them). Sub-agents' calls count too.
sub tool_stat {
    my ($name, $secs, $err) = @_;
    return unless length($name // '') and defined $secs;
    # no session directory (a test, a one-off run): nothing to keep the count in
    return unless defined $AI_SESSION_DIR and -d $AI_SESSION_DIR;
    my $u = load_usage();
    my $s = $u->{tools}{$name} //= {calls => 0, errors => 0, seconds => 0};
    $s->{calls}++;
    $s->{errors}++ if defined $err and length $err;
    $s->{seconds} = sprintf("%.3f", $s->{seconds} + $secs) + 0;
    # the count must not stop the chat: a usage file that cannot be written is only logged
    eval {save_usage($u); 1} or log::info("tool stats not kept: $@");
    # the page shows the session's totals in its header (the state, and each change)
    my ($calls, $all) = (0, 0);
    for my $t (values %{$u->{tools}}) { $calls += $t->{calls}; $all += $t->{seconds} }
    emit(stats => {tools => $calls, seconds => sprintf("%.3f", $all) + 0});
    return;
}

# a time of a tool call as the chat shows it: 0.42 s, 12.3 s
sub fmt_secs {
    my ($s) = @_;
    return $s < 10 ? sprintf("%.2f s", $s) : sprintf("%.1f s", $s);
}

sub usage_line {
    my ($in, $out, $est, $info) = @_;
    my $u = load_usage();
    my $s = sprintf("tokens: %s%d in + %d out, session %d", $est ? '~' : '', $in, $out, $u->{total_tokens} // 0);
    if(my $budget = $::ORIG_ENV{AI_TOKEN_BUDGET}){
        $s .= sprintf(" of %d", $budget);
    }
    if(my $limit = context_limit()){
        $s .= sprintf(" | context %d%% of %d", 100 * ($in + $out) / $limit, $limit);
    }
    if($info->{t_end} and $info->{t_start}){
        $s .= sprintf(" | %.1fs", $info->{t_end} - $info->{t_start});
        my ($pp, $tg) = speeds($out, $info);
        $s .= sprintf(", pp %.1f tok/s", $pp) if defined $pp;
        $s .= sprintf(", %s%.1f tok/s", (defined $pp ? "tg " : ""), $tg) if defined $tg;
    }
    my $cached = cached_tokens($info);
    $s .= " | $cached cached" if $cached;
    return "[$s]";
}

# 1234 -> 1.2k
sub fmt_k {
    my ($n) = @_;
    $n //= 0;
    return sprintf("%.1fM", $n / 1e6) if $n >= 1e6;
    return sprintf("%dk", $n / 1000)  if $n >= 10_000;
    return sprintf("%.1fk", $n / 1000) if $n >= 1000;
    return int($n);
}

# Tokens per second of a request: (prompt processing, generation). From the
# timings a llama.cpp server reports; else the generation speed is measured
# here (from the first to the last piece of the answer) and the prompt speed
# is not known.
sub speeds {
    my ($out, $info) = @_;
    my $t = ref($info->{timings}) eq 'HASH' ? $info->{timings} : {};
    my ($pp, $tg) = @{$t}{qw(prompt_per_second predicted_per_second)};
    if(!defined $tg and $info->{t_end} and $info->{t_first}){
        my $gen = $info->{t_end} - $info->{t_first};
        $tg = $out / $gen if $out > 1 and $gen > 0.05;
    }
    return ($pp, $tg);
}

# how much of the prompt the server took from its cache, when it says so
sub cached_tokens {
    my ($info) = @_;
    my $u = ref($info->{usage}) eq 'HASH' ? $info->{usage} : {};
    my $d = ref($u->{prompt_tokens_details}) eq 'HASH' ? $u->{prompt_tokens_details} : {};
    my $t = ref($info->{timings}) eq 'HASH' ? $info->{timings} : {};
    return $d->{cached_tokens} // $u->{cached_tokens} // $t->{cache_n};
}

# The info line of the footer: session, model, context, tokens, and after a
# request how fast it was. Called whenever one of those may have changed.
sub status_info {
    my (%last) = @_; # out, info: the request that just ended
    return unless $TUI->enabled();
    my $u = load_usage();
    my ($in, $out) = ($u->{last_prompt_tokens} // 0, $u->{last_completion_tokens} // 0);
    my $limit = context_limit();
    my $est = $u->{estimated} ? '~' : '';
    $TUI->info(session => $AI_SESSION);
    $TUI->info(model   => length($SESSION_MODEL // '') ? $SESSION_MODEL : undef);
    $TUI->info(context => $limit ? sprintf("ctx %d%% of %s", 100 * ($in + $out) / $limit, fmt_k($limit))
                        : $in    ? "ctx $est".fmt_k($in + $out) : undef);
    $TUI->info(tokens  => $in ? sprintf("%s%s%s %s%s", tui::glyph(q(up)), $est, fmt_k($in), tui::glyph(q(down)), fmt_k($out)) : undef);
    $TUI->info(total   => $u->{total_tokens}
        ? tui::glyph(q(sum))." $est".fmt_k($u->{total_tokens}).($::ORIG_ENV{AI_TOKEN_BUDGET} ? " of ".fmt_k($::ORIG_ENV{AI_TOKEN_BUDGET}) : "")
        : undef);
    if($last{info}){
        my ($pp, $tg) = speeds($last{out} // 0, $last{info});
        $TUI->info(speed => (defined $pp or defined $tg)
            ? join(' ', (defined $pp ? sprintf("pp %.0f/s", $pp) : ()), (defined $tg ? sprintf("tg %.0f/s", $tg) : ()))
            : undef);
        my $cached = cached_tokens($last{info});
        $TUI->info(cache => $cached ? "cache ".fmt_k($cached) : undef);
    }
    return;
}

# true (and says so) when the session used up AI_TOKEN_BUDGET
sub over_budget {
    my $budget = $::ORIG_ENV{AI_TOKEN_BUDGET}
        or return 0;
    my $used = load_usage()->{total_tokens} // 0;
    return 0 if $used < $budget;
    log::error("${colors::red_color}token budget used up: $used of $budget tokens (AI_TOKEN_BUDGET). '/usage reset' starts counting again${colors::reset_color}");
    return 1;
}

#------------------------------------------------------------------------------
# context management: keep the conversation within the context window

our %MODEL_CONTEXT;  # "provider/model id" => context size, from the model list of the API
our %MODEL_CAPS;     # "provider/model id" => the capabilities the model list gives it, such as "completion", "vision"
our %MODEL_KIND;     # "provider/model id" => its kind, when the model list gives one: chat, embedding, image, 3d, ...
our $SERVER_CONTEXT; # context size of a local server (llama.cpp /props)

# context window in tokens, 0 when unknown
sub context_limit {
    my $env = $::ORIG_ENV{AI_CONTEXT_TOKENS};
    return $env + 0 if defined $env and $env =~ m/^\d+$/;
    return $MODEL_CONTEXT{"$AI_PROVIDER/".($SESSION_MODEL // '')} || $SERVER_CONTEXT || 0;
}

sub is_tool_result {
    my ($m) = @_;
    return 1 if ($m->{role} // '') eq 'tool'; # a native result
    return (($m->{role} // '') eq 'user' and ($m->{content} // '') =~ m/\A\[\w+ (?:RESULT_d170|ERROR_9a78)\n/) ? 1 : 0;
}

# old tool output is the first thing that can go: keep the start and the end
sub prune_tool_results {
    my (@msgs) = @_;
    my $changed = 0;
    my @r = map {
        my $m = $_;
        if(is_tool_result($m) and length($m->{content}) > 600){
            my $c = $m->{content};
            my $cut = length($c) - 400;
            $m = {%$m, content => substr($c, 0, 300)."\n[... $cut characters of old tool output removed to save context ...]\n".substr($c, -100)};
            $changed++;
        }
        $m;
    } @msgs;
    return ($changed, @r);
}

# Make the conversation smaller. Old tool output is cut first. If that is not
# enough the older part is replaced by a summary written by the model (or just
# dropped: AI_CONTEXT_SUMMARY=0, or when the summary fails). The recent
# messages stay as they are, removed messages go to the "chat.archive" file.
# Returns true when the conversation was changed.
# The reasoning of the model: 'on', 'off', a level ('low', 'medium', 'high': the
# request's reasoning_effort), a token budget (a number), or undef for what the
# server does. The session's choice (the file "thinking", set by /thinking, the
# page's menu or the model's thinking tool) wins over the account's (the page's
# settings, for the sessions of its projects), and that over AI_THINKING.
our $THINKING_OVERRIDE; # a request of a tool's own (ask_medical): its thinking, whatever the session's is
sub thinking_setting {
    return $THINKING_OVERRIDE if defined $THINKING_OVERRIDE;
    my $v = defined $AI_SESSION_DIR ? thinking_norm(slurp("$AI_SESSION_DIR/thinking")) : undef;
    return $v // thinking_account() // thinking_norm($::ORIG_ENV{AI_THINKING});
}

# The thinking of a request made again after a reply whose thinking came to nothing (it looped, or no answer followed it): off on a
# local server (chat_template_kwargs), else as it is set (another service may refuse the field)
sub thinking_again { return (($AI_PROVIDER // '') eq 'local' or $PROVIDERS{$AI_PROVIDER // ''}{local}) ? 'off' : $THINKING_OVERRIDE }

# a thinking value as the setting has it: 'on', 'off', a level, a token budget, or undef (none, or not one of them)
sub thinking_norm {
    my ($v) = @_;
    return undef unless defined $v and !ref $v;
    $v =~ s/\s+//g;
    return undef unless length $v;
    return 'on'  if $v =~ m/^(?:on|yes|true|1)$/i;
    return 'off' if $v =~ m/^(?:off|no|false|0)$/i;
    return lc $v if $v =~ m/^(?:low|medium|high)$/i;
    return int($v) if $v =~ m/^\d+$/;
    return undef;
}

# the thinking the account of this session's project keeps (the page's settings), or undef: none, or no account
# (the terminal, a session at the root). A worker has its copy of the settings (account_settings, $ACCOUNT)
sub thinking_account {
    return thinking_norm(account_settings()->{thinking});
}

# The session's own thinking setting (its file), or '' for none (the default: the account's, AI_THINKING, else the
# server's). Of this session, or of the session directory given (the web interface's master: its page's state)
sub thinking_session {
    my ($dir) = @_;
    $dir //= $AI_SESSION_DIR;
    return '' unless defined $dir;
    return thinking_norm(slurp("$dir/thinking")) // '';
}

# Sets the session's thinking: on, off, low, medium, high, a token budget, or default (the session's choice taken away).
# The next request takes it (in a turn too: each step of the tool loop is a request). Dies with the reason on a bad value.
# The page hears of it (the thinking event).
sub set_thinking {
    my ($v) = @_;
    $v = lc(utils::trim($v // ''));
    die "thinking: on, off, low, medium, high, a token budget, or default\n" unless $v =~ m/^(?:default|on|off|low|medium|high|\d+)$/;
    die "thinking: there is no session to keep it in\n" unless defined $AI_SESSION_DIR;
    if($v eq 'default'){
        unlink("$AI_SESSION_DIR/thinking");
    } else {
        spew("$AI_SESSION_DIR/thinking", $v);
    }
    emit(thinking => {level => thinking_session()});
    return thinking_setting();
}

sub thinking_text {
    my $from = length(thinking_session()) ? 'session' : defined(thinking_account()) ? 'account'
        : defined $::ORIG_ENV{AI_THINKING} ? 'AI_THINKING' : 'default';
    return (thinking_setting() // 'server default')." ($from)";
}

# How the thinking of the model is shown: 'spin' (the default: no text, the
# status line spins, and a line says how long it took), 'text' (streamed in its
# color), or 'off'. AI_THINKING_VIEW sets it, AI_SHOW_THINKING=0 is off, and
# /thinking-view changes it for this run.
our $THINKING_VIEW;
sub thinking_view {
    return $THINKING_VIEW if defined $THINKING_VIEW;
    return 'off' unless ($::ORIG_ENV{AI_SHOW_THINKING} // 1);
    # the web page cannot show a spinner: it gets the thinking as it comes
    my $v = lc($::ORIG_ENV{AI_THINKING_VIEW} // ($EVENT_SINK ? 'text' : 'spin'));
    return $v =~ m/\A(?:spin|text|off)\z/ ? $v : 'spin';
}

# The first request of the conversation, kept in the session: a compaction
# takes it out of the chat, the summaries carry it on.
sub first_request {
    my (@msgs) = @_;
    my $kept = slurp("$AI_SESSION_DIR/first_request");
    if(!defined $kept){
        my ($first) = grep {is_user_input($_)} @msgs;
        return undef unless $first;
        $kept = to_bytes($first->{content} // '');
        eval {spew("$AI_SESSION_DIR/first_request", $kept); 1}
            or log::info("the first request is not kept: $@");
    }
    return to_text($kept);
}

# every compaction is written down: when, how, messages and tokens before/after
sub record_compaction {
    my (%e) = @_;
    $e{time} = time;
    open(my $fh, '>>', "$AI_SESSION_DIR/compactions") or return;
    print {$fh} $::JSON->encode(\%e)."\n";
    close($fh);
    return;
}

# The model's summary of some messages, written in pieces that fit a request:
# each piece updates the summary so far, so nothing in the middle is cut away
# the way one long request would cut it. The newest pieces count most: at most
# AI_SUMMARY_CHUNKS pieces (default 8) are summarized, the oldest are left out.
# Returns (summary, number of messages it covers); the summary is undef when
# not even the first piece could be done.
sub summarize_messages {
    my ($msgs, $limit) = @_;
    my $cpt  = load_usage()->{chars_per_token} || 3.5;
    my $room = int(($limit || 12_000) * 0.3 * $cpt); # characters per request, in the window
    $room = 4000 if $room < 4000;
    my @chunks = ([]);
    my $len = 0;
    for my $m (@$msgs){
        my $text = uc($m->{role} // 'user').":\n".($m->{content} // '');
        if(length($text) > $room / 2){
            # one huge message (a file, a long output): its start and its end
            $text = substr($text, 0, int($room / 2) - 100)."\n[...]\n".substr($text, -100);
        }
        if(@{$chunks[-1]} and $len + length($text) > $room){
            push @chunks, [];
            $len = 0;
        }
        push @{$chunks[-1]}, $text;
        $len += length($text);
    }
    my $max = $::ORIG_ENV{AI_SUMMARY_CHUNKS} // 8;
    splice(@chunks, 0, @chunks - $max) if $max and @chunks > $max;

    my ($summary, $covered) = (undef, 0);
    for my $i (0 .. $#chunks){
        my $so_far = defined $summary
            ? "The summary of the conversation so far:\n$summary\n\nThe next part of the conversation:\n\n"
            : "The conversation:\n\n";
        my @req = (
            {role => 'system', content => "You compact conversations between a user and a coding agent so that the work can continue with less context."},
            {role => 'user',   content => $so_far.join("\n\n", @{$chunks[$i]})."\n\n---\n"
                .(defined $summary ? "Update the summary above with the part before it: keep what still matters, add what changed. " : "Summarize the conversation above: ")
                ."the goals of the user, the decisions, what was done (files, commands and their relevant results), the current state and what is left to do. Be specific, keep file names, identifiers and error messages. Only the summary, no preamble, no tool calls."},
        );
        my ($resp, $err, $info) = request_completion(\@req, quiet => 1);
        return ($summary, $covered) if utils::aborted();
        record_usage(\@req, $resp, $info) unless defined $err and !length($resp);
        my $s = strip_thinking($resp) =~ s/\A\s+//r =~ s/\s+\z//r;
        if(defined $err or !length($s)){
            log::error("${colors::red_color}summary failed".(defined $err ? ": $err" : "")."${colors::reset_color}");
            last; # what there is so far stays
        }
        $summary = $s;
        $covered += scalar @{$chunks[$i]};
    }
    return ($summary, $covered);
}

sub compact_context {
    my (%o) = @_; # summarize => 1: always summarize, quiet => 1
    my @msgs   = load_messages();
    my $n_all  = scalar(@msgs);
    my $pin    = first_request(@msgs); # before anything is taken out
    my $before = estimate_tokens(@msgs);
    my $limit  = context_limit();
    my $target = int(($limit || $before) * 0.5); # where to end up
    my $keep   = int($target * 0.5);             # recent messages, kept as they are
    my @sys    = (@msgs and ($msgs[0]{role} // '') eq 'system') ? (shift @msgs) : ();
    return 0 unless @msgs;

    # the tail: the recent messages, starting at a user message if possible
    my ($cut, $sum) = (scalar(@msgs), 0);
    while($cut > 0){
        my $t = estimate_tokens($msgs[$cut - 1]);
        last if $cut < @msgs and $sum + $t > $keep;
        $sum += $t;
        $cut--;
    }
    $cut++ while $cut < $#msgs and ($msgs[$cut]{role} // '') ne 'user';
    my @head = @msgs[0 .. $cut - 1];
    my @tail = @msgs[$cut .. $#msgs];
    my $say  = sub {
        my ($how, @new) = @_;
        my $after = estimate_tokens(@new);
        record_compaction(how => $how, messages => [$n_all, scalar(@new)], tokens => [$before, $after]);
        return if $o{quiet};
        print "${colors::cyan_color}[context: $how, ~$before -> ~$after tokens]${colors::reset_color}\n";
    };

    # 1. old tool output
    my ($pruned, @phead) = prune_tool_results(@head);
    if($pruned and !$o{summarize} and estimate_tokens(@sys, @phead, @tail) <= $target){
        archive_messages(prune => \@head);
        write_messages(@sys, @phead, @tail);
        &{$say}("old tool output removed from $pruned messages", @sys, @phead, @tail);
        return 1;
    }

    # nothing old worth a summary: all that is left is big recent tool output
    if(@head < 2 or estimate_tokens(@head) < $before * 0.1){
        return 0 unless @tail > 2;
        my ($n, @ptail) = prune_tool_results(@tail[0 .. $#tail - 2]);
        return 0 unless $n;
        archive_messages(prune => [@head, @tail[0 .. $#tail - 2]]);
        write_messages(@sys, @phead, @ptail, @tail[-2, -1]);
        &{$say}("tool output removed from $n messages", @sys, @phead, @ptail, @tail[-2, -1]);
        return 1;
    }

    # 2. a summary of the older part, written by the model, in pieces
    my ($summary, $covered) = (undef, 0);
    if(($::ORIG_ENV{AI_CONTEXT_SUMMARY} // 1) ne '0'){
        print "${colors::cyan_color}[context: summarizing ".scalar(@head)." older messages...]${colors::reset_color}\n"
            unless $o{quiet};
        ($summary, $covered) = summarize_messages(\@phead, $limit);
        return 0 if utils::aborted();
        if(!defined $summary){
            log::error("${colors::red_color}summary failed${colors::reset_color}");
        }
    }

    # 3. or without one
    my $pin_text = (defined $pin and length $pin)
        ? "\n\nThe first request of the user, word for word:\n".substr($pin, 0, 2000) : '';
    my $note = defined $summary
        ? "[Summary of the conversation so far, the older messages were removed to save context]\n$summary$pin_text"
        : "[The older messages of this conversation were removed to save context]$pin_text";
    my @new = (@sys, {role => 'user', content => $note}, @tail);
    archive_messages(compact => \@head);
    write_messages(@new);
    &{$say}((defined $summary ? "summarized" : "dropped")." ".scalar(@head)." older messages", @new);
    return 1;
}

# messages that leave the conversation are kept in "chat.archive", one JSON line per message: the message, and
# archived => {how, g, after}. how: compact, prune, revert, redo or restart. g is the group (one call: time, pid,
# a counter). after (revert, redo, restart only) is message_sig of the last non-system message kept in front of
# the gone ones; it is absent when no message is kept. The caller's messages are not changed.
our $ARCHIVE_SEQ = 0;
sub archive_messages {
    my ($how, $gone, %o) = @_;
    return unless $gone and @$gone;
    my $dir  = $o{dir} // $AI_SESSION_DIR;
    my $file = "$dir/chat.archive";
    my $g    = join('.', time, $$, ++$ARCHIVE_SEQ);
    open(my $fh, '>>', $file)
        or die "Failed to write to $file: $!\n";
    for my $m (@$gone) {
        my %a = (how => $how, g => $g);
        $a{after} = $o{after} if defined $o{after};
        print {$fh} $::JSON->encode({%$m, archived => \%a})."\n";
    }
    close($fh)
        or die "Failed to close $file: $!\n";
    return;
}

# what makes a message the same as another: its role, content (as a pruned copy has it), calls and call id.
# An original and its pruned copy have the same sig.
sub message_sig {
    my ($m) = @_;
    require Digest::SHA;
    my (undef, $p) = prune_tool_results($m);
    return Digest::SHA::sha256_hex(JSON::XS->new->utf8->canonical->encode(
        [$p->{role}, $p->{content}, $p->{tool_calls}, $p->{tool_call_id}]));
}

# the note the context management puts in the chat in place of the messages it took out
sub is_context_note {
    my ($m) = @_;
    return (($m->{role} // '') eq 'user' and ($m->{content} // '') =~ m/\A\[(?:Summary of the conversation so far|The older messages of this conversation)/) ? 1 : 0;
}

# the archive_messages option that names the message kept in front of what a revert, redo or restart takes out
sub after_opt {
    my ($kept) = @_;
    my ($last) = grep {($_->{role} // "") ne "system"} reverse @$kept;
    return defined $last ? (after => message_sig($last)) : ();
}

# The whole conversation as the page shows it, oldest first, each message once: the archive's messages and the chat's.
# An entry: {m => message, chat_index => its index in the chat (chat messages only), compacted => 1 when the chat was
# compacted just before it, gone => [{how, messages}] the groups taken out (revert, redo, restart) that sat right after it}.
# A pruned message is shown with its full output (its original is in the archive); its pruned copy in the chat is skipped.
# Old archive lines (no archived field) are compact-like when the session has a compactions file and the note of one, else left out.
sub chat_timeline {
    my ($dir) = @_;
    my @lines;
    if (open(my $fh, '<', "$dir/chat.archive")) {
        while (my $l = <$fh>) {
            next unless $l =~ m/\S/;
            my $r = eval {$::JSON->decode($l)};
            push @lines, $r if ref $r eq 'HASH';
        }
        close $fh;
    }
    my $chat = eval {[load_messages("$dir/chat")]} // [];
    # what a compaction took leaves its note in the chat: with no note, old lines with no mark are what reverts took out
    my $has_compactions = (-f "$dir/compactions" and grep {is_context_note($_)} @$chat) ? 1 : 0;
    my ($legacy_dup, @compactions) = (0);
    if (open(my $cfh, '<', "$dir/compactions")) {
        while (my $l = <$cfh>) {
            my $r = eval {$::JSON->decode($l)};
            $legacy_dup = 1 if ref $r eq 'HASH' and ($r->{how} // '') =~ m/tool output removed/;
        }
        close $cfh;
    }
    # the groups: consecutive lines of one call; the old lines (no group) are one compact-like group
    my (@groups, %old_full);
    for my $r (@lines) {
        my $a = delete $r->{archived};
        if (ref $a eq 'HASH' and defined $a->{g}) {
            if (@groups and !$groups[-1]{legacy} and $groups[-1]{g} eq $a->{g}) {
                push @{$groups[-1]{msgs}}, $r;
            } else {
                push @groups, {how => $a->{how} // 'compact', g => $a->{g}, after => $a->{after}, msgs => [$r]};
            }
        } elsif ($has_compactions) {
            if (@groups and $groups[-1]{legacy}) {
                push @{$groups[-1]{msgs}}, $r;
            } else {
                push @groups, {how => 'compact', legacy => 1, msgs => [$r]};
            }
        } elsif (is_tool_result($r)) {
            $old_full{message_sig($r)} = $r; # not shown by itself: the full output of a pruned one in the chat
        }
    }
    push @groups, {how => 'chat', msgs => $chat};

    my (@list, %dup, %sig_at, $pending);
    my @aside; # the groups that were taken out by a revert, redo or restart
    my $add = sub {
        my ($m, $sig, $chat_index) = @_;
        my %e = (m => $m, compacted => $pending ? 1 : 0, gone => []);
        $e{chat_index} = $chat_index if defined $chat_index;
        $pending = 0;
        push @list, \%e;
        push @{$sig_at{$sig}}, $#list;
        return;
    };
    for my $grp (@groups) {
        my $how = $grp->{how};
        if ($how =~ m/\A(?:revert|redo|restart)\z/) {
            push @aside, $grp;
            next;
        }
        my $i = -1;
        for my $m (@{$grp->{msgs}}) {
            $i++;
            next if ($m->{role} // '') eq 'system';
            my $sig = message_sig($m);
            if (is_context_note($m)) {
                # a note of a prune is in the chat too: it is marked once
                if ($how eq 'prune') { next if $dup{$sig}; $dup{$sig}++; }
                elsif ($dup{$sig}) { $dup{$sig}--; next }
                $pending = 1;
                next;
            }
            if ($how eq 'prune') {
                next if $dup{$sig};
                $add->($m, $sig);
                $dup{$sig}++;
            } elsif ($how eq 'chat') {
                if ($dup{$sig}) {
                    $dup{$sig}--;
                    # the entry of the pruned original takes the chat's place
                    my $at = $sig_at{$sig} || [];
                    while (@$at) {
                        my $e = $list[shift @$at] or next;
                        next if exists $e->{chat_index};
                        $e->{chat_index} = $i;
                        last;
                    }
                } else {
                    $add->($old_full{$sig} // $m, $sig, $i);
                }
            } else { # compact, or the old lines
                if ($dup{$sig}) {
                    $dup{$sig}--;
                    next;
                }
                $add->($m, $sig);
                $dup{$sig}++ if $grp->{legacy} and $legacy_dup
                    and ($m->{tool_calls} or defined $m->{tool_call_id} or length($m->{content} // '') >= 40);
            }
        }
    }

    # the taken-out groups: after the last entry with the sig they name; the entries of their pruned copies go
    for my $grp (@aside) {
        next unless defined $grp->{after};
        my ($target) = grep {defined $list[$_]} reverse @{$sig_at{$grp->{after}} || []};
        next unless defined $target;
        my @msgs;
        for my $m (@{$grp->{msgs}}) {
            my $sig = message_sig($m);
            if ($dup{$sig}) {
                $dup{$sig}--;
                my ($e) = grep {defined $list[$_] and !exists $list[$_]{chat_index}} reverse @{$sig_at{$sig} || []};
                $list[$e] = undef if defined $e;
            }
            push @msgs, $m;
        }
        push @{$list[$target]{gone}}, {how => $grp->{how}, messages => \@msgs};
    }
    return grep {defined} @list;
}

# The chat of a session was replaced by the device's copy (a mirror, remote_bind.pm): the messages the device took out
# go to the archive of this session, as they would here. A compaction: the old messages before the first one that the new
# chat has after its note (all of them when none). A prune: the old messages up to the last one that differs only in its
# tool output. Returns the number of messages archived; a failure is logged and not raised.
sub archive_replaced {
    my ($dir, $new_text) = @_;
    my $ok = eval {
        my $old_text = slurp("$dir/chat") // '';
        my @old = map {eval {$::JSON->decode($_)} // {}} grep {m/\S/} split /\n/, $old_text;
        my @new = map {eval {$::JSON->decode($_)} // {}} grep {m/\S/} split /\n/, $new_text // ''; # both are bytes: the decoder takes UTF-8
        my %old_note = map {(message_sig($_) => 1)} grep {is_context_note($_)} @old;
        my ($k) = grep {is_context_note($new[$_]) and !$old_note{message_sig($new[$_])}} 0 .. $#new;
        my %new_sig = map {(message_sig($_) => 1)} @new;
        _unarchive_last($dir, \%new_sig) if !defined $k and grep {!$new_sig{$_}} keys %old_note;
        my @gone;
        if (defined $k) {
            my %after = map {(message_sig($_) => 1)} @new[$k + 1 .. $#new];
            my $j = (grep {($old[$_]{role} // '') ne 'system' and $after{message_sig($old[$_])}} 0 .. $#old)[0];
            $j = scalar @old unless defined $j;
            @gone = @old[0 .. $j - 1];
            archive_messages(compact => [grep {($_->{role} // '') ne 'system'} @gone], dir => $dir) if @gone;
        } else {
            my $last;
            for my $i (0 .. $#old) {
                next unless defined $new[$i] and ($old[$i]{role} // '') ne 'system';
                next if $::JSON->encode($old[$i]) eq $::JSON->encode($new[$i]);
                $last = $i if message_sig($old[$i]) eq message_sig($new[$i]);
            }
            if (defined $last) {
                @gone = @old[0 .. $last];
                archive_messages(prune => [grep {($_->{role} // '') ne 'system'} @gone], dir => $dir);
            }
        }
        scalar grep {($_->{role} // '') ne 'system'} @gone;
    };
    if (!defined $ok) {
        log::error("archive_replaced $dir: $@");
        return 0;
    }
    return $ok;
}

# a device took its last compaction back (undo_compaction): the last compact group of this archive goes, when its first message
# is in the device's chat again ($have: the sigs of that chat); else the page would show those messages twice
sub _unarchive_last {
    my ($dir, $have) = @_;
    my @lines = grep {m/\S/} split /\n/, slurp("$dir/chat.archive") // '';
    my @r = map {eval {$::JSON->decode($_)} // {}} @lines;
    my ($g) = map {$_->{archived}{g}} grep {ref $_->{archived} eq 'HASH' and ($_->{archived}{how} // '') eq 'compact'} reverse @r;
    return unless defined $g;
    my @in = grep {ref $r[$_]{archived} eq 'HASH' and $r[$_]{archived}{g} eq $g} 0 .. $#r;
    my ($first) = grep {!is_context_note($r[$_])} @in;
    return unless defined $first and $have->{message_sig($r[$first])};
    my %out = map {($_ => 1)} @in;
    spew("$dir/chat.archive", join('', map {"$lines[$_]\n"} grep {!$out{$_}} 0 .. $#lines));
    return;
}

# the talk with helpers that a message of a chat carries (helpers::note_for_chat), taken out of its text: the text, and
# "helper NAME (PLACE)" for each of them
sub strip_talk {
    my ($text) = @_;
    my @names;
    $text =~ s{\n\n\[talked with helper ([^\n\]]{1,200}) meanwhile\]\n.*?\n\[end of the talk\]}{push @names, "helper $1"; ''}gse;
    return ($text, @names);
}

# something the user said: not a tool result, not a note of the context management
sub is_user_input {
    my ($m) = @_;
    return 0 unless ($m->{role} // '') eq 'user' and !is_tool_result($m);
    return 0 if is_context_note($m);
    return 0 if ($m->{content} // '') =~ m/\A\[job J\d+ \(/; # a job's result, taken in by package jobs
    # the picture a tool looked at (the image tool's "Image: NAME" lines, with the pictures): the model's, not the user's
    return 0 if ref $m->{images} eq 'ARRAY' and ($m->{content} // '') =~ m/\AImage: [^\n]+(?:\nImage: [^\n]+)*\z/;
    return 1;
}

# Take the last $n exchanges out of the conversation: the last thing the user
# said and all that followed. Only the end changes, what a cache has of the
# start stays valid. Returns the removed messages, oldest first.
# The meta file of a session: one JSON line per kept answer, with the thinking of the model
# and the usage line of the request (what the page shows, never sent to the model). A line
# names the index of its message in the chat and a hash of the answer: after a rewind or a
# compaction the index may hold another message, and then the line is not used.
sub meta_file { my ($dir) = @_; return "$dir/meta" }

sub _answer_key {
    my ($text) = @_;
    require Digest::SHA;
    return Digest::SHA::sha256_hex(to_bytes($text // ''));
}

# the thinking of an answer: its <think> blocks, and the reasoning the API sent apart
sub thinking_of {
    my ($resp, $info) = @_;
    my $t = join('', $resp =~ m{<think>(.*?)</think>}sg);
    $t .= $info->{reasoning} // '';
    return $t;
}

sub record_meta {
    my ($answer, $resp, $info, $usage) = @_;
    my $dir = $AI_SESSION_DIR or return;
    my @msgs = load_messages();
    return unless @msgs;
    my $index = $#msgs;
    my $thinking = thinking_of($resp, $info);
    return unless length($thinking) or length($usage // '');
    my $line = $::JSON->encode({
        i => $index, k => _answer_key($answer), thinking => $thinking, usage => $usage // '',
    });
    open(my $fh, '>>', meta_file($dir)) or do { log::error("cannot write the meta file: $!"); return };
    print {$fh} "$line\n";
    close $fh;
    return;
}

# the lines of the meta file in order: {i, k, thinking, usage} (ui.pm matches them to the answers of a timeline)
sub meta_lines {
    my ($dir) = @_;
    my @out;
    my $file = meta_file($dir);
    return @out unless -f $file;
    open(my $fh, '<', $file) or do { log::error("cannot read $file: $!"); return @out };
    while (my $l = <$fh>) {
        my $r = eval { $::JSON->decode($l) };
        push @out, {i => $r->{i} // -1, k => $r->{k} // '', thinking => $r->{thinking} // '', usage => $r->{usage} // ''}
            if ref $r eq 'HASH';
    }
    close $fh;
    return @out;
}

# the meta of a session for its messages: index => {thinking, usage}, the lines that match
sub meta_of {
    my ($dir, $msgs) = @_;
    my %meta;
    my $file = meta_file($dir);
    return %meta unless -f $file;
    open(my $fh, '<', $file) or return %meta;
    while (my $l = <$fh>) {
        my $r = eval { $::JSON->decode($l) } or next;
        my $m = $msgs->[$r->{i} // -1] or next;
        next unless ($m->{role} // '') eq 'assistant' and _answer_key($m->{content}) eq ($r->{k} // '');
        $meta{$r->{i}} = {thinking => $r->{thinking} // '', usage => $r->{usage} // ''};
    }
    close $fh;
    return %meta;
}

# The last compaction taken back: its messages come out of the archive and stand in the chat again, in place of the note
# that took their place. A revert or a redo needs it when the last question of the user is behind that note (the answer to
# it was long enough to be compacted). Returns 1, or 0 when there is none, or when an old archive does not say which of
# its lines were that compaction's. The next request compacts again when the chat is still too long.
sub undo_compaction {
    my @msgs = load_messages();
    my ($at) = grep {is_context_note($msgs[$_])} reverse 0 .. $#msgs;
    return 0 unless defined $at;
    my $file  = "$AI_SESSION_DIR/chat.archive";
    my @lines = grep {m/\S/} split /\n/, slurp($file) // '';
    my @r     = map {eval {$::JSON->decode($_)} // {}} @lines;
    my @how   = map {ref $_->{archived} eq 'HASH' ? ($_->{archived}{how} // '') : ''} @r;
    my ($from, $to);
    ($to) = grep {$how[$_] eq 'compact'} reverse 0 .. $#r;
    if (defined $to) {
        $from = $to;
        $from-- while $from > 0 and $how[$from - 1] eq 'compact' and $r[$from - 1]{archived}{g} eq $r[$to]{archived}{g};
    } else {
        # an archive of before 2026-12-30: the record of the compaction has the number of its messages, and they start
        # with the note of the compaction before, or with the first request of the chat
        my @rec = map {eval {$::JSON->decode($_)} // {}} grep {m/\S/} split /\n/, slurp("$AI_SESSION_DIR/compactions") // '';
        my ($n) = map {($_->{how} // '') =~ m/\A(?:summarized|dropped) (\d+) older/ ? $1 : ()} reverse @rec;
        return 0 unless $n;
        my $first = to_text(slurp("$AI_SESSION_DIR/first_request") // '');
        my $old = grep {$_ eq ''} @how;
        ($from) = grep {is_context_note($r[$_]) or (length $first and ($r[$_]{role} // '') eq 'user' and ($r[$_]{content} // '') eq $first)}
            reverse 0 .. $old - $n;
        return 0 unless defined $from;
        $to = $from + $n - 1;
    }
    # what was pruned after the compaction: the full outputs are in the archive, and they go back into the chat too
    my (%full, @keep);
    for my $i (0 .. $#r) {
        next if $i >= $from and $i <= $to;
        if ($i > $to and $how[$i] eq 'prune') { $full{message_sig($r[$i])} = $r[$i] } else { push @keep, $lines[$i] }
    }
    my @back = map {my %m = %$_; delete $m{archived}; \%m} @r[$from .. $to];
    my @tail = map {
        my $o = $full{message_sig($_)};
        my %m = $o ? %$o : %$_;
        delete $m{archived};
        \%m;
    } @msgs[$at + 1 .. $#msgs];
    write_messages(@msgs[0 .. $at - 1], @back, @tail);
    spew($file, join('', map {"$_\n"} @keep));
    log::info("the last compaction is taken back: ".scalar(@back)." messages");
    return 1;
}

# The last exchange that the archive shows goes back into the chat, after the note: for an archive of before 2026-12-30 that does
# not say which lines the last compaction took (undo_compaction). The summary stays. Returns 1, or 0 when there is none.
sub last_exchange_back {
    my @msgs = load_messages();
    my ($at) = grep {is_context_note($msgs[$_])} reverse 0 .. $#msgs;
    return 0 unless defined $at;
    my $file  = "$AI_SESSION_DIR/chat.archive";
    my @lines = grep {m/\S/} split /\n/, slurp($file) // '';
    my @r     = map {eval {$::JSON->decode($_)} // {}} @lines;
    # what a compaction took: not what a revert, a redo or a restart did, and not the originals of what was pruned
    my @shown = grep {ref $r[$_]{archived} ne 'HASH' or ($r[$_]{archived}{how} // '') eq 'compact'} 0 .. $#r;
    my ($q) = grep {is_user_input($r[$_])} reverse @shown;
    return 0 unless defined $q;
    my %out = map {($_ => 1)} grep {$_ >= $q} @shown;
    my @back = map {my %m = %{$r[$_]}; delete $m{archived}; \%m} grep {$out{$_} and !is_context_note($r[$_])} 0 .. $#r;
    write_messages(@msgs[0 .. $at], @back, @msgs[$at + 1 .. $#msgs]);
    spew($file, join('', map {"$lines[$_]\n"} grep {!$out{$_}} 0 .. $#lines));
    log::info("the last exchange of the archive is in the chat again: ".scalar(@back)." messages");
    return 1;
}

# the chat with the last question of the user in it: a compaction that took it away is taken back first
sub messages_with_question {
    my @msgs = load_messages();
    while (!grep {is_user_input($_)} @msgs) {
        last unless undo_compaction() or last_exchange_back();
        @msgs = load_messages();
    }
    return @msgs;
}

sub rewind_chat {
    my ($n) = @_;
    my @msgs = messages_with_question();
    my @gone;
    foreach (1 .. ($n || 1)){
        my ($i) = grep {is_user_input($msgs[$_])} reverse 0 .. $#msgs;
        last unless defined $i;
        unshift @gone, splice(@msgs, $i);
    }
    return unless @gone;
    archive_messages(revert => \@gone, after_opt(\@msgs));
    write_messages(@msgs);
    _failed(0); # the exchange that failed is gone
    # the jobs the taken-out exchanges started are stopped: their results would come into the chat with no question
    jobs::drop(map {m/\bjob (J\d+) started \(/g} map {$_->{content} // ''} @gone);
    return @gone;
}

# before a request: compact when the conversation gets close to the limit
sub manage_context {
    my $limit = context_limit()
        or return 0;
    my $threshold = $::ORIG_ENV{AI_CONTEXT_THRESHOLD} // 0.8;
    return 0 if estimate_tokens(load_messages()) <= $limit * $threshold;
    return compact_context();
}

#------------------------------------------------------------------------------

# seconds to wait before retry number $attempt: what the API asked for, else
# exponential backoff with some jitter
sub retry_delay {
    my ($attempt, $asked) = @_;
    return $asked + 0.1 if defined $asked and $asked >= 0;
    my $base = $::ORIG_ENV{AI_RETRY_DELAY} // 2;
    my $d = $base * 2 ** ($attempt - 1);
    $d = 60 if $d > 60;
    return $d * (0.75 + rand(0.5));
}

# The agent loop: send the conversation, show the answer, run the tools the
# model asked for, send the results back, until the model has nothing left to
# run. Every step is appended to the chat file, each request is built from it.
# Returns true when the turn ended with an answer, false on an error.
our $ANSWER_ONLY = 0; # set for the one request that asks for an answer in text (provider::req: tool_choice none)
our $PLAIN_ANSWER = 0; # set for a request that has no tools at all (look: the vision model answers in text, it does not call tools)

sub chat_completion {
    my ($input) = @_;
    log::info("User input: $input");
    jobs::user_wrote();
    apply_pending_model(); # a switch the model asked for in the last turn: this turn uses it
    return 0 if over_budget();
    jobs::deliver();
    my $pic = picture_turn($input);
    my $chat = current_label();
    my $other = defined $pic->{by} && $pic->{by} ne $chat; # another model reads the pictures: it is asked first, the chat's answers
    local $TURN_PICTURES = (@{$pic->{pictures}} and !$other) ? 1 : 0;
    local $PICTURE_BY = $other ? $pic->{by} : undef;
    append_messages({role => 'user', content => to_text($input), (@{$pic->{pictures}} ? (images => $pic->{pictures}) : ()),
        ($other ? (seen_by => $pic->{by}) : ())});
    # the pictures are shown to the user in the chat, whether or not a model looks at them
    emit(file => {path => $_->{path}, v => tools::file_version($WORKSPACE, $_->{path})}) for @{$pic->{found}};
    if (@{$pic->{found}}) {
        my $name = length $chat ? $chat : 'the chat model';
        if (!defined $pic->{by}) {
            emit(notice => {text => "$name can not look at pictures, and the server lists no vision model: the picture is shown to you, the model gets its name only"});
        } elsif ($other) {
            emit(notice => {text => "$pic->{by} looks at the picture first; $name answers with its text"});
        }
    }
    if ($other) {
        append_messages({role => 'user', content => picture_check($pic->{by}, picture_question($input), @{$pic->{pictures}})});
    }
    return run_turn();
}

# Whether the current model sees pictures: its entry in the server's list has the capability vision. AI_VISION overrides that (1: it
# sees them, 0: it does not), as for the image tool (see flag_allows).
sub current_vision {
    my $flag = $::ORIG_ENV{AI_VISION} // '';
    return ($flag ? 1 : 0) if length $flag;
    my $label = current_label();
    return 0 unless length $label;
    return scalar grep {$_ eq 'vision'} @{$MODEL_CAPS{$label} // []};
}

# The model that sees the pictures of a turn: the vision model of the account's settings (the page) when the server lists it, else
# the chat's own when it sees them, else a vision model the server lists for the chat's provider (Qwen3.5-4B when it is listed, else
# the first listed). undef when there is none, or AI_VISION says no. The model that sees the pictures answers the turn (chat_completion).
# A medical chat model that sees pictures reads them itself, before the setting: an X-ray or a skin photo is what it is for.
sub vision_label {
    my $flag = $::ORIG_ENV{AI_VISION} // '';
    return undef if length($flag) and !$flag;
    return current_label() if current_vision() and current_medical();
    my $named = vision_pick(model_setting('vision_model'));
    return $named if defined $named;
    return current_label() if current_vision();
    return vision_default();
}

# the vision models the server lists for the chat's provider, as labels (provider/id), in order
sub vision_models {
    models_fresh();
    my $prefix = "$AI_PROVIDER/";
    return grep {index($_, $prefix) == 0 and grep {$_ eq 'vision'} @{$MODEL_CAPS{$_} // []}} sort keys %MODEL_CAPS;
}

# the OCR models the server lists for the chat's provider (the capability ocr), as ids, in the server's order
sub ocr_models {
    # (the page's process has the list of every provider only)
    my @ids = @MODELS ? @MODELS : map {$_->[1]} grep {$_->[0] eq $AI_PROVIDER} @ALL_MODELS;
    return grep {my $id = $_; grep {$_ eq 'ocr'} @{$MODEL_CAPS{"$AI_PROVIDER/$id"} // []}} @ids;
}

# the medical models the server lists for the chat's provider (the capability medical), as labels (provider/id), in order
sub medical_models {
    models_fresh();
    my $prefix = "$AI_PROVIDER/";
    return grep {index($_, $prefix) == 0 and grep {$_ eq 'medical'} @{$MODEL_CAPS{$_} // []}} sort keys %MODEL_CAPS;
}

# the translation models the server lists for the chat's provider (the capability translation: TranslateGemma), as labels
sub translation_models {
    models_fresh();
    my $prefix = "$AI_PROVIDER/";
    # the smallest first (by the size in the id, such as 4b, 27b: the fastest is the default; a bigger one is named)
    my $size = sub { my ($n) = $_[0] =~ m/(?:\A|[^0-9.])(\d+(?:\.\d+)?)[bB](?![a-zA-Z])/; $n // 1e9 };
    my @models = sort {$size->($a) <=> $size->($b) or $a cmp $b}
        grep {index($_, $prefix) == 0 and grep {$_ eq 'translation'} @{$MODEL_CAPS{$_} // []}} keys %MODEL_CAPS;
    return @models; # (in scalar context: how many)
}

# whether the chat's model is itself a translation model (then translate is not offered: it would ask itself)
sub current_translation {
    my $label = current_label() or return 0;
    return scalar grep {$_ eq 'translation'} @{$MODEL_CAPS{$label} // []};
}

# whether the chat's model is itself a medical model (then ask_medical is not offered: it would ask itself)
sub current_medical {
    my $label = current_label() or return 0;
    return scalar grep {$_ eq 'medical'} @{$MODEL_CAPS{$label} // []};
}

# the vision model that is used when none is chosen for a picture: the account's setting when it is listed (a label or an id), else
# Qwen3.5-4B when it is listed, else the first listed. undef when none is listed.
sub vision_default {
    my $prefix = "$AI_PROVIDER/";
    my @seen = vision_models();
    my $want = model_setting('vision_model');
    if (length $want) {
        my ($named) = grep {$_ eq $want or $_ eq "$prefix$want"} @seen;
        return $named if defined $named;
    }
    # the default (the user's decision, 2026-12-04): the small tower, Qwen3.5-4B; its 27B and 35B towers take about 5x as long
    my ($four) = grep {m{\bQwen3\.5-4B\b}} @seen;
    return $four // $seen[0];
}

# a model default: the account's setting (the page's settings), else the environment's ($env, such as AI_ASR_MODEL;
# the vision model and the sub-agents' have none: they are the page's setting only), else ''
sub model_setting {
    my ($key, $env) = @_;
    my $v = eval {account_settings()->{$key}} // '';
    return length($v) ? $v : defined $env ? ($::ORIG_ENV{$env} // '') : '';
}

# the model of the chat's provider the server lists that a name picks (its id, or its label): the id, undef when it is not one
sub model_pick {
    my ($name) = @_;
    return undef unless length($name // '');
    my $prefix = "$AI_PROVIDER/";
    my ($hit) = grep {$_ eq $name or $_ eq "$prefix$name"} grep {index($_, $prefix) == 0} sort keys %MODEL_CAPS;
    return undef unless defined $hit;
    (my $id = $hit) =~ s/\A\Q$prefix\E//;
    return $id;
}

# the listed vision model a name picks (its id, or its label), undef when it is not one
sub vision_pick {
    my ($name) = @_;
    return undef unless length($name // '');
    my $prefix = "$AI_PROVIDER/";
    my ($hit) = grep {$_ eq $name or $_ eq "$prefix$name"} vision_models();
    return $hit;
}

# The pictures of a message and the model that sees them for this turn: {found, by, pictures}. found: the pictures the message names
# that are in the workspace ({path}); by is undef when no model sees them; pictures (with their bytes) are kept on the message only
# when a model sees them.
# The picture check of a turn whose reader is another model than the chat's: each picture goes to that model with the question, as a
# request of its own (tools::ask_vision), and the answers go into the chat as a tool result (the "[picture RESULT_d170" form: not the
# user's input). The chat's model answers with them, and the pictures do not go to it (wire_message). Stored pictures are {path, mime, data}.
sub picture_check {
    my ($by, $question, @pictures) = @_;
    my $prefix = "$AI_PROVIDER/";
    (my $name = $by) =~ s/\A\Q$prefix\E//;
    my @out;
    for my $p (@pictures) {
        my $answer = eval {tools::ask_vision($by, $p->{mime}, MIME::Base64::decode_base64($p->{data}), $question, $p->{path})};
        if (defined $answer) {
            push @out, "$p->{path}, looked at by $name:\n$answer";
        } else {
            (my $why = $@ // '') =~ s/\s+\z//;
            push @out, "$p->{path}: $name could not look at it ($why)";
        }
    }
    return "[picture RESULT_d170\n" . join("\n\n", @out) . "\n";
}

# the question a picture check asks: the user's words, without the upload line
sub picture_question {
    my ($input) = @_;
    return ($input // '') =~ s/\AUploaded: [^\n]*\n*//r;
}

sub picture_turn {
    my ($input) = @_;
    my @found = uploaded_pictures($input);
    return {found => [], by => undef, pictures => []} unless @found;
    my $by = vision_label();
    return {found => [@found], by => $by, pictures => ($by ? [upload_pictures($input)] : [])};
}

# The names of the files a message's upload line names: "Uploaded: uploads/a.png, uploads/b.jpg" (the page's line), only uploads/
# names, never a way out of it. Nothing is read.
sub uploaded_names {
    my ($input) = @_;
    return () unless defined $input and $input =~ m/\AUploaded: /;
    my ($list) = $input =~ m/\AUploaded: ([^\n]*)/;
    return grep {m{\Auploads/[^/\\]+\z} and !m{/\.\.?\z}} map {utils::trim($_)} split /,/, $list;
}

# the pictures of a message that are in the workspace: {path, mime} (the first bytes are read, for the type)
sub uploaded_pictures {
    my ($input) = @_;
    my @found;
    for my $rel (uploaded_names($input)) {
        my $path = eval {tools::_path($rel)} // next;
        next unless -f $path;
        my $type = tools::_image_type(tools::_read_bytes($path, 16)) or next;
        push @found, {path => $rel, mime => $type};
    }
    return @found;
}

# The pictures the page uploaded for a message: its text starts with "Uploaded: uploads/a.png, uploads/b.jpg" (the page's line). Only the
# files of the workspace's uploads/, confined as the file tools confine theirs, and only pictures; a file that is not there is not
# one. Each: {path, mime, data}.
sub upload_pictures {
    my ($input) = @_;
    my @pictures;
    for my $rel (uploaded_names($input)) {
        my $path = eval {tools::_path($rel)} // next;
        next unless -f $path;
        my $max = $::ORIG_ENV{AI_IMAGE_MAX} // 20_000_000;
        next if $max and -s $path > $max;
        my $bytes = tools::_read_bytes($path);
        my $type = tools::_image_type($bytes) or next;
        push @pictures, {path => $rel, mime => $type, data => MIME::Base64::encode_base64($bytes, '')};
    }
    return @pictures;
}

# A translation model as the chat's model (TranslateGemma picked in the menu): it calls no tools and follows no system prompt, so
# its requests have neither (req), and an uploaded document goes in as its text: the user's words, then each document's text
# (read_document's reader), cut past AI_DOCUMENT_INLINE characters (12000: the model's context holds the text and its
# translation). Pictures stay pictures. The history on disk is not changed: this is the request's form only.
sub translation_turns {
    my @out;
    for my $m (@_) {
        next if ($m->{role} // '') eq 'system';
        if(($m->{role} // '') eq 'user' and !ref($m->{content}) and !$m->{translate} and ($m->{content} // '') =~ m/\AUploaded: /){
            my (@texts, @notes);
            for my $rel (uploaded_names($m->{content})) {
                my $path = eval {tools::_path($rel)} // next;
                next unless -f $path;
                next if tools::_image_type(tools::_read_bytes($path, 16));
                my $text = eval {tools::_document_text($path)};
                if(!defined $text){
                    (my $why = $@) =~ s/\s+\z//;
                    push @notes, "[$rel: not read: $why]";
                    next;
                }
                push @texts, to_text($text) =~ s/\s+\z//r;
            }
            if(@texts or @notes){
                my $doc = join "\n\n", @texts;
                my $max = $::ORIG_ENV{AI_DOCUMENT_INLINE} // 12000;
                if($max and length $doc > $max){
                    push @notes, sprintf("[the document has %d characters: only the first %d are here; a chat model with tools translates "
                        ."all of it with the translate tool's file]", length $doc, $max);
                    $doc = substr($doc, 0, $max);
                }
                my %w = %$m;
                $w{content} = join "\n\n", grep {length} utils::trim(picture_question(to_text($m->{content}))), $doc, @notes;
                $m = \%w;
            }
        }
        push @out, $m;
    }
    return @out;
}

# the text of a message whose pictures the model does not see: its text, and each picture's name in place of it
sub picture_text {
    my ($m) = @_;
    return join("\n", grep {length} ($m->{content} // ''),
        map {"[picture $_->{path}: not shown, the model sees no pictures]"} @{$m->{images} // []});
}

# A turn failed when a request of it failed (the server did not answer, or the answer was cut
# short): the session's marker file says so until the next turn, a revert or a restart (see
# restart_turn). The web page shows its restart button for it; the event goes out on each change.
sub failed_turn {
    my $dir = $AI_SESSION_DIR;
    return defined $dir && -e "$dir/failed" ? 1 : 0;
}

sub _failed {
    my ($on) = @_;
    my $dir = $AI_SESSION_DIR;
    return unless defined $dir and -d $dir;
    my $was = failed_turn();
    $on = $on ? 1 : 0;
    return if $was == $on;
    if($on){
        open(my $fh, '>', "$dir/failed") or return log::info("failed marker: $!");
        close($fh);
    } else {
        unlink "$dir/failed";
    }
    emit(restart => {on => $on});
    return;
}

# the rest of a turn: the requests and the tool runs, until the model has nothing left to run
sub run_turn {
    _failed(0);
    my $ok = 1; # false when the turn ended with an error

    my $max_turns = $::ORIG_ENV{AI_MAX_TURNS} // 200;
    my $retries   = $::ORIG_ENV{AI_RETRIES} // 4;
    my $max_wait  = $::ORIG_ENV{AI_RETRY_MAX_WAIT} // 120;
    my $turn = 0;
    my %stuck; # loop control: the same errors turn after turn, see stuck_check()
    my $compacted = 0; # after a "context too long" error, once per input
    my $answer_only = 0; # the calls of the last answer only checked running jobs: one more answer in text, then the turn ends
    my $nudged = 0;      # the last reply had no text and no call: the model is asked once more, plainly (see below)
    my $calm = 0;        # the last reply looped after its thinking had: it is asked once more, with thinking off
    my $calmed = 0;      # and that only once per input
    while(1){
        last if utils::aborted();
        jobs::deliver(); # the results of the jobs that ended since the last request
        if($max_turns and ++$turn > $max_turns){
            log::error("${colors::red_color}stopped after $max_turns tool turns (AI_MAX_TURNS)${colors::reset_color}");
            $ok = 0;
            last;
        }
        if($turn > 1 and over_budget()){
            $ok = 0;
            last;
        }
        manage_context();

        my (@msgs, $resp, $err, $info);
        my $attempt = 0;
        while(1){
            @msgs = load_messages();
            # asked once more after a reply with no text: this one request has the plain request, the chat does not keep it
            push @msgs, {role => 'user', content => 'Reply now with your final answer as plain text, without a tool call.'} if $nudged;
            ($resp, $err, $info) = do {
                local $ANSWER_ONLY = $answer_only;
                local $THINKING_OVERRIDE = $nudged || $calm ? thinking_again() : $THINKING_OVERRIDE;
                request_completion(\@msgs, attempt => $attempt);
            };
            last unless defined $err;
            last if utils::aborted();
            last if length(strip_thinking($resp) =~ s/\A\s+//r); # part of an answer: keep it
            if($info->{context} and !$compacted++ and compact_context()){
                next;
            }
            last unless $info->{retryable} and $attempt < $retries;
            my $wait = retry_delay(++$attempt, $info->{wait});
            if($wait > $max_wait){
                $err .= sprintf(" (asked to wait %ds, more than AI_RETRY_MAX_WAIT=%d)", $wait, $max_wait);
                last;
            }
            if ($EVENT_SINK) {
                # the web page does not show the retries: the server's log does, with the request's stamp
                log::notice(sprintf("retry %d of %d in %.1fs after: %s", $attempt, $retries, $wait, web_text($err)));
            } else {
                print "${colors::red_color}$err${colors::reset_color}\n";
                printf "%s[retry %d of %d in %.1fs, ctrl-C to stop]%s\n", $colors::cyan_color, $attempt, $retries, $wait, $colors::reset_color;
            }
            utils::wait_abortable($wait)
                or last;
        }

        # what is kept: the answer without the thinking
        my $answer = strip_thinking($resp);
        $answer =~ s/\A\s+//;
        my $native = $info->{tool_calls} // []; # the calls the server made
        @$native = () if $answer_only; # no calls after a check of a job: the answer is text (see below)
        # a reply the server ended as a loop: the answer kept has one copy of the repeated part, a half-written call never runs,
        # and the turn ends after this reply (no request is made again, and no retry: it is no error)
        my $loop = repetition_of($info);
        my $loop_copies = 0;
        # the thinking had looped first (the server closed it) and the answer after it loops too: the whole reply goes, and the same is
        # asked once more with thinking off. Not with whole calls in it: those run, as below
        if ($loop and !defined $err and $loop->{after_reasoning} and !$calmed and !utils::aborted()
            and (!@$native or ($loop->{kind} // '') eq 'tool_call') and defined thinking_again()) {
            record_usage(\@msgs, $resp, $info);
            my $note = "the model got stuck in its thinking: asked again with thinking off";
            log::error("${colors::red_color}$note (".loop_text($loop).", kind ".($loop->{kind} // '?').")${colors::reset_color}");
            if ($EVENT_SINK) {
                emit(again => {text => $note}); # the page takes the looped text off
            } else {
                $TUI->clear();
                print "${colors::red_color}$note${colors::reset_color}\n";
            }
            $calm = $calmed = 1;
            next;
        }
        $calm = 0;
        if ($loop) {
            ($answer, $loop_copies) = trim_repetition($answer, $loop->{period});
            my $dropped = (($loop->{kind} // '') eq 'tool_call') ? scalar(@$native) : 0;
            @$native = () if $dropped;
            log::error("${colors::red_color}the model repeated itself (".loop_text($loop, $loop_copies)." kind "
                .($loop->{kind} // '?')."): the repeats are left out".($dropped ? ", $dropped tool call(s) dropped" : '')
                ."${colors::reset_color}");
        }
        my %assistant = (role => 'assistant', content => $answer);
        $assistant{tool_calls} = [map {+{id => $_->{id}, type => 'function',
            function => {name => $_->{name}, arguments => $_->{arguments}}}} @$native]
            if @$native;
        my $kept = 0;
        if(length($answer) or @$native){
            append_messages(\%assistant);
            $kept = 1;
        }
        if(!defined $err or length($resp)){
            my @u = record_usage(\@msgs, $resp, $info);
            status_info(out => $u[1], info => $info);
            # the footer has it all, the line is for when there is none
            my $usage = usage_line(@u, $info);
            # the model that answered comes first: the page shows it next to the answer's buttons, for testing which model replied
            my $who = length current_label() ? "model ".current_label() : '';
            $usage = join(' | ', grep {length} ($PICTURE_BY ? "pictures $PICTURE_BY" : (), $who, $usage));
            record_meta($answer, $resp, $info, $usage) if $kept;
            emit(usage => {text => $usage}); # the web page, as well as the terminal
            print "${colors::cyan_color}$usage${colors::reset_color}\n"
                if ($::ORIG_ENV{AI_SHOW_USAGE} // ($TUI->bar() ? 0 : 1));
        }
        if ($loop and !defined $err) {
            # the note: a line of the chat on the page (not sent back to the model), in the terminal a red line
            my $note = "stopped: the model was repeating itself (the same ".loop_text($loop, $loop_copies)
                ."); the repeats are left out of the conversation";
            if ($EVENT_SINK) {
                emit(notice => {text => $note});
            } else {
                $TUI->clear();
                print "${colors::red_color}$note${colors::reset_color}\n";
            }
            # the calls of the reply run once (a half-written call was dropped above), then the turn ends
            if (($loop->{kind} // '') ne 'tool_call') {
                my (undef, undef, $r) = handle_llm_response(\$answer, undef, $native);
                append_messages(@{$r // []});
            }
            last;
        }
        if(defined $err){
            $ok = 0;
            if(utils::aborted()){
                print "${colors::red_color}[interrupted]${colors::reset_color}\n";
            } else {
                # the stamp of the last try: the page's error can be looked up in the server's log
                log::error(${colors::red_color}.$err.(($info // {})->{ref} ? " (request $info->{ref})" : '').${colors::reset_color});
                _failed(1); # a request failed: the restart can make it again
            }
            last;
        }
        if (!length($answer) and !@$native and !jobs::undelivered() and !$answer_only) {
            # no text outside the thinking, and no call: a model that thinks and then writes nothing, or only its thinking
            # (asked with thinking off on a local server, see thinking_again)
            if (!$nudged++) { next }
            log::error("${colors::red_color}the model gave no answer outside its thinking (asked again once, the same): the restart asks it again${colors::reset_color}");
            _failed(1);
            $ok = 0;
            last;
        }
        $nudged = 0;
        last unless length($answer) or @$native or jobs::undelivered();

        last if $answer_only; # the one answer after a check: the turn ends

        # handle tools
        my ($newturns, undef, $r) = handle_llm_response(\$answer, undef, $native);
        append_messages(@{$r // []});
        # the calls only checked jobs still running: the turn ends, and the model is not asked again (see jobs::watching),
        # unless a result came in meanwhile (then the next request brings it in)
        if (jobs::watching(\@CALLS_RUN) and !jobs::undelivered()) { $answer_only = 1; next }
        # the calls only started OCR reads: the turn ends without an answer (see jobs::reading)
        if (jobs::reading(\@CALLS_RUN, $r)) {
            if (!jobs::undelivered()) {
                emit(notice => {text => "the OCR model is reading: the text comes here by itself"});
                last;
            }
            if (jobs::only_texts() and !jobs::running()) { jobs::deliver(); last } # read already
        }
        last unless $newturns or jobs::undelivered();
        if(stuck_check($ai::TURN_ERRORS, \%stuck)){
            my ($first) = split m/\n/, $stuck{text};
            log::error("${colors::red_color}stopped: the same error came back $stuck{count} turns in a row (AI_LOOP_LIMIT): $first${colors::reset_color}");
            $ok = 0;
            last;
        }
    }
    # between the turns: a conversation over the threshold is made smaller now,
    # not when the next message is sent (not for -p, which exits)
    manage_context() if $ok and !utils::aborted() and !$ONE_SHOT and ($::ORIG_ENV{AI_AUTO_COMPACT} // 1);
    return utils::aborted() ? 0 : $ok;
}

# Restart a turn whose request failed: the request is made again on the chat as it stands. The tool
# runs of the turn stay (a restart after a tool call does not run the tool again). An answer that was
# cut short, a part of text or calls that did not run, is taken out first: that is the request made
# again. Returns 0 when no turn failed (nothing to restart), else what run_turn returns.
sub restart_turn {
    return 0 unless failed_turn();
    return 0 if over_budget();
    my @msgs = load_messages();
    if(@msgs and ($msgs[-1]{role} // '') eq 'assistant'){
        archive_messages(restart => [$msgs[-1]], after_opt([@msgs[0 .. $#msgs - 1]]));
        write_messages(@msgs[0 .. $#msgs - 1]);
        emit(restart => {drop => 1}); # the page shows the chat again, without the cut answer
    }
    log::info("restart: the failed request is made again");
    return run_turn();
}

# Redo the last request: its answer (the calls, their results, the text) is taken out, the question stays, and the request is made
# again on the chat as it stands. Returns what run_turn returns; 0 when there is no question to ask again.
sub redo_turn {
    return 0 if over_budget();
    my @msgs = messages_with_question();
    my ($i) = grep {is_user_input($msgs[$_])} reverse 0 .. $#msgs;
    if(!defined $i){
        emit(failed => {text => "nothing to redo: the last question is not in the model's chat any more"});
        return 0;
    }
    my @gone = @msgs[$i + 1 .. $#msgs];
    my $q = $msgs[$i];
    if(@gone){
        archive_messages(redo => \@gone, after_opt([@msgs[0 .. $i]]));
        write_messages(@msgs[0 .. $i]);
        _failed(0);
        jobs::drop(map {m/\bjob (J\d+) started \(/g} map {$_->{content} // ''} @gone);
        emit(redo => {}); # the page takes the answer off its chat
    }
    if (defined $q->{seen_by}) { # another model looked at the pictures: it looks again, as the first time
        append_messages({role => 'user', content => picture_check($q->{seen_by}, picture_question($q->{content}), @{$q->{images} // []})});
    }
    local $PICTURE_BY = defined $q->{seen_by} ? $q->{seen_by} : undef;
    log::info("redo: the last request is made again");
    return run_turn();
}

#------------------------------------------------------------------------------
# sessions, models, prompts

# system prompt of a session: its prompt file, plus what the template generates
# (the tools section for e.g. "coder")
sub system_prompt {
    my ($session_dir) = @_;
    $session_dir //= $AI_SESSION_DIR;
    my $prompt   = slurp("$session_dir/prompt") // '';
    my $template = slurp("$session_dir/template") // $AI_PROMPT_TEMPLATE // 'default';
    $template =~ s/\s+//g;
    # the tools section is the text syntax: with native calls the API has the tools
    if(!native_calls() and $template =~ m/^\w+$/ and UNIVERSAL::can("prompt::${template}", "prompt")){
        log::info("PROMPT check for 'prompt::${template}'");
        no strict "refs";
        $prompt .= &{"prompt::${template}::prompt"}() // "";
    }
    return $prompt.prompt_context();
}

# --- locale: the units and the place of the user ---------------------------------
# The page keeps them for each account: the account is the directory under the root that a project is in, and
# the settings are $BASE_DIR/locale/<account>.json. A session's system prompt has one line of them, made when
# the session is (prompt_context): a change reaches the sessions made after it, and a /clear.

# speech_language: '' for the default (asr_language: en, or AI_ASR_LANGUAGE), else a code such as nl, or auto.
# thinking: the reasoning of the account's sessions that have none of their own (thinking_setting): '' for the
# default (AI_THINKING), else off, on, low, medium, high or a token budget. Unlike the rest it is read at each request
our %LOCALE_DEFAULT = (temperature => 'celsius', measures => 'metric', city => '', lat => '', lon => '', timezone => '', vision_model => '', ocr_model => '', agent_model => '', asr_model => '',
    speech_language => '', thinking => '');

# the zone database of this machine (the zone files; a name is one of them)
our $ZONEINFO = '/usr/share/zoneinfo';

# a time zone by its name in the zone database (Europe/Amsterdam, UTC, Etc/GMT+1): '' for this machine's zone.
# A name must be a file of the database: the C library reads a name it does not know as UTC, which would be
# a wrong time without a word. Returns the name, or undef and what is wrong with it.
sub zone_clean {
    my ($zone) = @_;
    $zone = '' unless defined $zone;
    $zone =~ s/\A\s+|\s+\z//g;
    return ('', undef) if $zone eq '';
    return (undef, "timezone: a name of the time zone database, such as Europe/Amsterdam or UTC")
        unless length($zone) <= 40 and $zone =~ m{\A[A-Za-z][A-Za-z0-9_+-]*(?:/[A-Za-z0-9_+-]+){0,2}\z};
    return (undef, "timezone: this machine has no time zone database") unless -d $ZONEINFO;
    return (undef, "timezone: no zone named $zone on this machine") unless -f "$ZONEINFO/$zone";
    return ($zone, undef);
}

# a city as the settings keep it: letters, digits and a few marks, up to 80 characters, the spaces made one;
# '' for none. Returns the city, or undef and what is wrong with it.
sub city_clean {
    my ($city) = @_;
    $city = '' unless defined $city;
    $city =~ s/\A\s+|\s+\z//g;
    $city =~ s/\s+/ /g;
    return (undef, "city: letters, digits and . , ' ( ) / - (up to 80)")
        unless $city eq '' or $city =~ m/\A[\p{L}\p{N} .,'()\/-]{1,80}\z/;
    return ($city, undef);
}

# the account of a directory under the root: the first name below the root (a project's account); undef for
# the root, for a directory outside it, and for a name that cannot be a directory of the root
sub locale_account {
    my ($dir) = @_;
    $dir //= $WORKSPACE;
    return undef unless defined $ROOT and defined $dir and $dir =~ m{\A\Q$ROOT\E/([^/]+)(?:/|\z)};
    return locale_file($1) ? $1 : undef;
}

# the file of an account's settings; undef when there is no state dir or the name is not a plain one
sub locale_file {
    my ($account) = @_;
    return undef unless defined $BASE_DIR and defined $account and $account =~ m/\A[A-Za-z0-9_][A-Za-z0-9_.-]*\z/;
    return "$BASE_DIR/locale/$account.json";
}

# the settings of an account as they are kept: the defaults for what is not there or is not valid
sub locale_settings {
    my ($account) = @_;
    my $file = locale_file($account);
    my $data = defined $file ? slurp($file) : undef;
    my $in   = defined $data ? eval {$::JSON->decode($data)} : undef;
    my %in   = ref $in eq 'HASH' ? %$in : ();
    # a zone the machine has no more (a tzdata update) is kept as this machine's zone: the rest stays
    my ($zone) = zone_clean($in{timezone});
    $in{timezone} = $zone // '';
    my ($s)  = locale_clean(\%in);
    return $s // {%LOCALE_DEFAULT};
}

# the settings checked and made canonical: the units by name, the city as one line of letters, digits and a
# few marks (up to 80 characters), and the place as a latitude and a longitude given together, or neither.
# Returns the settings, or undef and what is wrong with them.
sub locale_clean {
    my ($in) = @_;
    my $unit = lc($in->{temperature} // 'celsius');
    return (undef, "temperature: celsius or fahrenheit") unless $unit =~ m/\A(?:celsius|fahrenheit)\z/;
    my $measures = lc($in->{measures} // 'metric');
    return (undef, "measures: metric or imperial") unless $measures =~ m/\A(?:metric|imperial)\z/;
    my ($city, $cerr) = city_clean($in->{city});
    return (undef, $cerr) unless defined $city;
    my ($zone, $zerr) = zone_clean($in->{timezone});
    return (undef, $zerr) unless defined $zone;
    my ($lat, $lon) = map {my $v = $in->{$_} // ''; $v =~ s/\A\s+|\s+\z//g; $v} qw(lat lon);
    if (length($lat) or length($lon)) {
        return (undef, "lat and lon go together: give both, or neither") unless length($lat) and length($lon);
        return (undef, "lat: a number from -90 to 90") unless $lat =~ m/\A-?\d{1,2}(?:\.\d{1,6})?\z/ and abs($lat) <= 90;
        return (undef, "lon: a number from -180 to 180") unless $lon =~ m/\A-?\d{1,3}(?:\.\d{1,6})?\z/ and abs($lon) <= 180;
        $lat = sprintf('%.4f', $lat);
        $lon = sprintf('%.4f', $lon);
    }
    # the speech language of the mic: '' for the default (asr_language), a code such as en or nl, or auto (none is sent)
    my $speech = lc($in->{speech_language} // '');
    $speech =~ s/\A\s+|\s+\z//g;
    return (undef, "speech language: a code such as en or nl, auto (the recognizer detects it), or empty for the default")
        unless $speech eq '' or $speech =~ m/\A(?:[a-z]{2,3}|auto)\z/;
    # the thinking of the account's sessions that have none of their own: '' for the default
    my $thinking = $in->{thinking} // '';
    return (undef, "thinking: off, on, low, medium, high, a token budget, or empty for the default")
        if ref $thinking;
    $thinking = lc($thinking =~ s/\A\s+|\s+\z//gr);
    return (undef, "thinking: off, on, low, medium, high, a token budget, or empty for the default")
        unless $thinking =~ m/\A(?:|off|on|low|medium|high|\d{1,7})\z/;
    # the models of the pictures and of the sub-agents: a name of the server's list ('' for the default); the list is checked
    # where it is used (vision_pick, model_pick), so a name it lacks falls back to the default there
    my %model;
    for my $k (qw(vision_model ocr_model agent_model asr_model)) {
        my $v = $in->{$k} // '';
        return (undef, "$k: a model name, or empty for the default") if ref $v or $v =~ m/[\x00-\x1f]/ or length($v) > 200;
        $model{$k} = $v =~ s/\A\s+|\s+\z//gr;
    }
    return {temperature => $unit, measures => $measures, timezone => $zone, city => $city, lat => $lat, lon => $lon,
        speech_language => $speech, thinking => $thinking, %model};
}

# keeps the settings of an account (the page's save): the settings kept, or undef and what is wrong
sub locale_set {
    my ($account, $in) = @_;
    my $file = locale_file($account) // return (undef, "no account to keep the settings for");
    $in = ref $in eq 'HASH' ? {%$in} : {};
    # a save that does not name the thinking (a page of before it was in the settings) keeps the one there is
    $in->{thinking} = locale_settings($account)->{thinking} unless exists $in->{thinking};
    my ($s, $err) = locale_clean($in);
    return (undef, $err) unless $s;
    my $dir = "$BASE_DIR/locale";
    if (!-d $dir) { mkdir($dir) or return (undef, "cannot make $dir: $!") }
    eval {spew($file, $::JSON->encode($s)."\n"); 1}
        or return (undef, "cannot keep the settings: ".($@ =~ s/\s+\z//r));
    return $s;
}

# --- the device's position: a fix the page got from the browser (navigator.geolocation: a phone's GPS, a laptop's
# Wi-Fi). It is kept per account in $BASE_DIR/locale/<account>.position.json, with the server's time of the fix; the
# location tool reports it while it is fresh (AI_POSITION_MAX_AGE seconds, an hour by default). It is not in the
# system prompt and not in the chat: the model sees it only through the location tool.
our $POSITION_MAX_AGE = 3600;

sub position_file {
    my ($account) = @_;
    my $file = locale_file($account) // return undef;
    $file =~ s/\.json\z/.position.json/;
    return $file;
}

# a fix as it is kept: lat and lon to six decimals (about 10 cm), the accuracy in metres when the browser gives one.
# Returns the fix, or undef and what is wrong with it.
sub position_clean {
    my ($in) = @_;
    my ($lat, $lon) = map {my $v = $in->{$_} // ''; $v =~ s/\A\s+|\s+\z//g; $v} qw(lat lon);
    return (undef, "lat and lon of the position: numbers") unless length($lat) and length($lon);
    return (undef, "lat: a number from -90 to 90") unless $lat =~ m/\A-?\d{1,2}(?:\.\d{1,9})?\z/ and abs($lat) <= 90;
    return (undef, "lon: a number from -180 to 180") unless $lon =~ m/\A-?\d{1,3}(?:\.\d{1,9})?\z/ and abs($lon) <= 180;
    my $acc = $in->{accuracy};
    $acc = (defined $acc and "$acc" =~ m/\A\d{1,7}(?:\.\d+)?\z/) ? int($acc) : undef;
    return ({lat => sprintf('%.6f', $lat), lon => sprintf('%.6f', $lon), accuracy => $acc}, undef);
}

# keeps the fix of an account, now (the server's clock): the fix kept, or undef and what is wrong with it
sub position_set {
    my ($account, $in, $now) = @_;
    my $file = position_file($account) // return (undef, "no account to keep the position for");
    my ($fix, $err) = position_clean(ref $in eq 'HASH' ? $in : {});
    return (undef, $err) unless $fix;
    my $dir = "$BASE_DIR/locale";
    if (!-d $dir) { mkdir($dir) or return (undef, "cannot make $dir: $!") }
    $fix->{time} = $now // time();
    eval {spew($file, $::JSON->encode($fix)."\n"); 1}
        or return (undef, "cannot keep the position: ".($@ =~ s/\s+\z//r));
    return $fix;
}

# the fix of an account while it is fresh (not older than AI_POSITION_MAX_AGE, not from the future): the fix with
# its time, or undef when there is none
sub position_of {
    my ($account, $now) = @_;
    return position_fresh(position_kept($account), $now);
}

# the fix of an account as it is kept, fresh or not: the fix with its time, or undef (none, or not valid)
sub position_kept {
    my ($account) = @_;
    my $file = position_file($account) // return undef;
    my $data = slurp($file) // return undef;
    my $fix  = eval {$::JSON->decode($data)};
    return undef unless ref $fix eq 'HASH' and defined $fix->{time} and $fix->{time} =~ m/\A\d+\z/;
    my ($clean) = position_clean($fix);
    return undef unless $clean;
    return {%$clean, time => $fix->{time}};
}

# a kept fix while it is fresh, else undef
sub position_fresh {
    my ($fix, $now) = @_;
    return undef unless ref $fix eq 'HASH' and defined $fix->{time} and $fix->{time} =~ m/\A\d+\z/;
    $now //= time();
    my $max = $::ORIG_ENV{AI_POSITION_MAX_AGE} // $POSITION_MAX_AGE;
    return undef if $now - $fix->{time} > $max or $fix->{time} > $now + 60;
    return {%$fix};
}

# --- the account's data in a session worker: its settings and its device's position. A worker reads them once, before
# its sandbox closes (with AI_SANDBOX_READ it may not read the state directory after that), and the master sends it
# each change (worker.pm, {"account"}). $ACCOUNT is that copy ({settings => {...}, position => {...} or undef}), undef
# where the files are read (the master, the terminal, the tests).
our $ACCOUNT;

# the data of an account, from its files (the master's message, the worker's start): the defaults for no account
sub account_read {
    my ($account) = @_;
    return {settings => locale_settings($account), position => (defined $account ? position_kept($account) : undef)};
}

# the settings of this session's account (the defaults for none)
sub account_settings {
    return $ACCOUNT->{settings} if $ACCOUNT and ref $ACCOUNT->{settings} eq 'HASH';
    return locale_settings(locale_account());
}

# the device's position of this session's account while it is fresh, or undef
sub account_position {
    my ($now) = @_;
    return position_fresh($ACCOUNT->{position}, $now) if $ACCOUNT;
    my $account = locale_account() // return undef;
    return position_of($account, $now);
}

# the line of the system prompt, when there is something to tell: a unit that is not the default, or a place.
# Nothing for the defaults (Celsius, metric, no place), so a user who set nothing has the prompt there was.
sub locale_line {
    my $s = account_settings();
    my @where = grep {length} ($s->{city}, length($s->{lat}) ? "lat $s->{lat}, lon $s->{lon}" : '');
    my $fahrenheit = $s->{temperature} eq 'fahrenheit';
    my $imperial   = $s->{measures} eq 'imperial';
    my $zone       = $s->{timezone} // '';
    return '' unless @where or $fahrenheit or $imperial or length $zone;
    my $r = "The user's locale: ".($fahrenheit ? 'Fahrenheit' : 'Celsius')." temperatures, "
        .($imperial ? 'imperial' : 'metric')." measures";
    $r .= ", time zone $zone" if length $zone;
    $r .= ". Location: ".join(', ', @where) if @where;
    return "$r.\n";
}

# The instructions of the project in the working directory (AGENTS.md, or what
# AI_PROJECT_FILE names; empty for none).
sub project_instructions {
    my $files = $::ORIG_ENV{AI_PROJECT_FILE} // 'AGENTS.md';
    my $max   = $::ORIG_ENV{AI_PROJECT_FILE_MAX} // 32768;
    my $r = '';
    foreach my $file (grep {length} split m/[\s,:]+/, $files){
        next unless -f $file;
        my $data = slurp($file) // next;
        next unless $data =~ m/\S/;
        $data = substr($data, 0, $max)."\n[... $file is cut here, it is longer ...]\n"
            if $max and length($data) > $max;
        $data .= "\n" unless $data =~ m/\n\z/;
        $r .= "\n\n**PROJECT INSTRUCTIONS** (from $file in the working directory)\n\n$data";
    }
    return $r;
}

# --- the place of a city, looked up on the web (the page's "look up") ---------------
# A Nominatim search (OpenStreetMap's open source geocoder; AI_GEO_URL names another service with the same JSON).
# The city goes to that service, as the user asked for it. The answer is checked here, so the page gets a
# latitude and a longitude or the reason there is none.

# the URL of the search for a city: its letters in UTF-8, percent-coded
sub geo_url {
    my ($city) = @_;
    my $base = $::ORIG_ENV{AI_GEO_URL} // 'https://nominatim.openstreetmap.org/search';
    my $q = $city;
    utf8::encode($q);
    $q =~ s/([^A-Za-z0-9_.~-])/sprintf('%%%02X', ord($1))/ge;
    return "$base?format=jsonv2&limit=1&q=$q";
}

# the page's answer for a lookup's answer from the service (a loop::http request): the position with 200, or the
# code and the reason. The service's coordinates are kept to four decimals, as the settings keep them.
sub geo_answer {
    my ($req) = @_;
    my $code = $req->{code} // 0;
    return (502, {error => "the place service did not answer: ".($req->{error} // 'no answer')}) unless $code;
    return (502, {error => "the place service answered HTTP $code"}) unless $code == 200;
    my $list = eval {$::JSON->decode($req->{body} // '')};
    return (502, {error => "the place service gave no list of places"}) unless ref $list eq 'ARRAY';
    return (404, {error => "no place of that name"}) unless @$list;
    my $place = ref $list->[0] eq 'HASH' ? $list->[0] : {};
    my ($lat, $lon) = map {$place->{$_} // ''} qw(lat lon);
    return (502, {error => "the place service gave no usable position"})
        unless $lat =~ m/\A-?\d{1,2}(?:\.\d+)?\z/ and abs($lat) <= 90
            and $lon =~ m/\A-?\d{1,3}(?:\.\d+)?\z/ and abs($lon) <= 180;
    my $name = $place->{display_name};
    return (200, {lat => sprintf('%.4f', $lat), lon => sprintf('%.4f', $lon), name => (defined $name && !ref $name ? $name : '')});
}

# What a system prompt ends with: the project instructions, the workspace and the
# locale. The most stable parts of the prompt come first, these last. There is no
# date here: the datetime tool gives it, so the start of a request never changes.
# The system prompt is made once, when a session starts (and on /clear and
# /prompt), and stored in the chat file. It is never changed behind the back
# of the model: the start of the conversation stays byte for byte the same,
# so the prefix cache of the API keeps working.
sub prompt_context {
    my $r = project_instructions();
    # the web page draws markdown (ui.pm, ai/ui/index.html): the answers are written so
    # a formula is asked for in plain text with Unicode symbols; the page draws common LaTeX only for a model that writes it all the same (texMath)
    $r .= "\n\nWrite your answers in Markdown: headings, lists, code blocks and links are shown as such. The page does not draw LaTeX: never write \$...\$, \$\$...\$\$, \\frac or \\sqrt. Write formulas in plain text with Unicode symbols (\x{00d7} \x{00f7} \x{221a} \x{00b2} \x{00b3} \x{2264} \x{2265} \x{2248} \x{00b1} \x{03c0} \x{2211} \x{222b} \x{2202} \x{2192}), such as A = \x{03c0}r\x{00b2} or (a + b)/(c \x{2212} d), and a long derivation in a code block.\n" if defined $::UI;
    # the date is not in the prompt (the datetime tool has it): a constant line, so the start of the prompt stays the same
    $r .= "\n\nThe current date and time are not in this prompt. When an answer depends on them (news, 'latest', prices, opening hours, anything 'today' or 'now'), call the datetime tool first; do not guess a date from your training. For current facts (weather, news, prices, opening hours) use the web search tool when you have one, with the user's location from the locale line when the question needs a place; do not say you cannot check when a tool can.\n";
    if(defined $WORKSPACE and $WORKSPACE ne '/'){
        # no path here: a project's directory can be renamed, and the stored prompt is not rewritten
        $r .= "\n\nWorkspace: the directory of this session. The file tools take paths relative to it and only work inside it.\n";
        $r .= "bash, perl and grep can ".($::ORIG_ENV{AI_SANDBOX_READ} ? "only read the system and this directory" : "read everything")
             .", but only write in this directory and in ".tmpdir().".\n"
            if sandbox_state() eq 'on';
    }
    my $locale = locale_line();
    $r .= "\n\n$locale" if length $locale;
    return $r;
}

sub init_session {
    my ($session) = @_;
    my $session_dir = "$SESSIONS_DIR/$session";
    -d $session_dir or mkdir $session_dir or die "Failed to create $session_dir: $!\n";

    my $p_file = "$session_dir/prompt";
    my $s_file = "$session_dir/chat";
    my $clear  = $::ORIG_ENV{AI_CLEAR} // 0;

    log::info("checking setup: AI_CLEAR=$clear, $p_file, $s_file, $AI_PROMPT_TEMPLATE_FILE");
    if(!-s $p_file or $clear){
        my $prompt = slurp($AI_PROMPT_TEMPLATE_FILE);
        if(defined $prompt){
            log::info("using/updating $AI_PROMPT_TEMPLATE_FILE for prompt");
        } else {
            log::info("no prompt file $AI_PROMPT_TEMPLATE_FILE, clearing $p_file");
        }
        spew($p_file, $prompt // "");
        spew("$session_dir/template", "$AI_PROMPT_TEMPLATE\n");
    }
    if(!-s $s_file or $clear){
        spew($s_file, $::JSON->encode({role => 'system', content => to_text(system_prompt($session_dir))})."\n");
    }
    return;
}

# forget the conversation, keep the system prompt
sub reset_chat {
    unlink("$AI_SESSION_DIR/first_request"); # a new conversation has a new first request
    write_messages({role => 'system', content => to_text(system_prompt())});
    status_info();
    return;
}

sub get_sessions {
    my @sessions = glob("$SESSIONS_DIR/*");
    return  [sort map {$_ =~ s/.*\///; $_} grep {-d $_} @sessions];
}

sub list_sessions {
    foreach my $s (@{get_sessions()}) {
        my $i = session_info($s);
        my $line = sprintf("%s  %s", $s, format_age($i->{age}));
        $line .= "  ".to_bytes(clip_text($i->{first}, 50)) if length($i->{first});
        if ($s eq $AI_SESSION) {
            print "${colors::green_color}* $line${colors::reset_color}\n";
        } else {
            print "  $line\n";
        }
    }
}

# --- projects: the directories under the root (the workspace at start) ----------

# the projects, by name: the directories directly under the root (not hidden, not links)
# the projects: account/project, a directory in an account's directory under the root (the
# accounts are the directories directly under the root; hidden entries and links are left out)
sub project_dirs {
    return [] unless defined $ROOT and -d $ROOT;
    opendir(my $dh, $ROOT) or return [];
    my @accounts = sort grep {!m/^\./ and -d "$ROOT/$_" and !-l "$ROOT/$_"} readdir($dh);
    closedir($dh);
    my @p;
    for my $a (@accounts) {
        opendir(my $ah, "$ROOT/$a") or next;
        push @p, map {"$a/$_"} sort grep {!m/^\./ and -d "$ROOT/$a/$_" and !-l "$ROOT/$a/$_"} readdir($ah);
        closedir($ah);
    }
    return \@p;
}

# the directory of a project, given by its name ('' is the root)
sub project_path {
    my ($rel) = @_;
    return length($rel // '') ? "$ROOT/$rel" : $ROOT;
}

# the project of a session: the directory it was made or used in, relative to the
# root ('' for the root, or for a directory outside it)
sub session_project {
    my ($name) = @_;
    my $dir = slurp("$SESSIONS_DIR/$name/cwd") // return '';
    chomp $dir;
    return '' unless defined $ROOT and $dir =~ m{\A\Q$ROOT\E/(.+)\z};
    return $1;
}

# runs $code in a directory: the process is in it, and it is the workspace, for the
# time of the call (a new session's prompt names the project it is made in)
sub in_project {
    my ($dir, $code) = @_;
    my $old_cwd = Cwd::cwd();
    my $old_ws  = $WORKSPACE;
    chdir($dir) or die "cannot enter $dir: $!\n";
    set_workspace($dir);
    my @r = eval {$code->()};
    my $err = $@;
    chdir($old_cwd);
    $WORKSPACE = $old_ws;
    die $err if $err;
    return @r;
}

# the sessions the web page can switch to: the ones with something in them and
# the current one, newest first (at most 50), with what each starts with and
# the directory it was used in
# the sessions to choose from, the newest first. An empty one with a made-up name is left out (a click on "new" that came to
# nothing); one that was given a name is listed from the start: its name is taken, so it must be seen
sub session_choices {
    my @out;
    foreach my $s (@{get_sessions()}) {
        my $i = session_info($s);
        next if $i->{empty} and is_auto_name($s) and $s ne ($AI_SESSION // '');
        my $cwd = slurp("$SESSIONS_DIR/$s/cwd") // '';
        chomp $cwd;
        my $row = {name => $s, age => $i->{age}, first => clip_text($i->{first}, 60), cwd => $cwd,
            project => session_project($s)};
        my $helper = helper_info($s);
        $row->{helper} = $helper if $helper;
        push @out, $row;
    }
    @out = sort {$a->{age} <=> $b->{age}} @out;
    splice(@out, 50) if @out > 50;
    return \@out;
}

# a helper's session (helpers.pm): {name, place} from its file "helper", or undef for any other session. The page's
# "newest session" choices leave helpers out: a helper is switched to on purpose, never by a default.
sub helper_info {
    my ($s) = @_;
    return undef unless valid_session_name($s // '');
    my $text = slurp("$SESSIONS_DIR/$s/helper") // return undef;
    my $h = eval {$::JSON->decode($text)};
    return undef unless ref $h eq 'HASH' and defined $h->{name} and !ref $h->{name};
    return {name => $h->{name}, place => ($h->{place} // '')};
}

sub format_age {
    my ($seconds) = @_;
    return sprintf("%dd", $seconds / 86400) if $seconds >= 86400;
    return sprintf("%dh", $seconds / 3600)  if $seconds >= 3600;
    return sprintf("%dm", $seconds / 60)    if $seconds >= 60;
    return "now";
}

# one line of a text, not longer than $max
sub clip_text {
    my ($text, $max) = @_;
    my $t = to_text($text // '') =~ s/\s+/ /gr =~ s/^ | $//gr;
    $t = substr($t, 0, $max - 1)."\x{2026}" if length($t) > $max;
    return $t;
}

# a session made up by this program, not named by the user
sub is_auto_name {
    my ($s) = @_;
    return $s =~ m/\Asession-[0-9A-Fa-f-]{16,}\z/ ? 1 : 0;
}

# What there is to know about a session without loading it: when it was last
# used (seconds ago), the first thing the user said, its size on disk, and
# whether there is anything in it worth keeping.
sub session_info {
    my ($s) = @_;
    my $dir = "$SESSIONS_DIR/$s";
    my $mtime = (stat("$dir/chat"))[9] // (stat($dir))[9] // time();
    my ($first, $messages, $said) = ('', 0, 0);
    if(open(my $fh, '<', "$dir/chat")){
        while(my $l = <$fh>){
            next unless $l =~ m/\S/;
            $messages++;
            my $m = eval {JSON::XS::decode_json($l)} // next;
            $said++ unless ($m->{role} // '') eq 'system' and $messages == 1;
            # the talk with a helper that a message carries is no part of its label (helpers::note_for_chat)
            $first = (strip_talk($m->{content} // ''))[0] if !length($first) and is_user_input($m);
            last if length($first) and $messages > 50;
        }
        close($fh);
    }
    my $size = 0;
    utils::load_cpan("File::Find");
    File::Find::find({no_chdir => 1, wanted => sub {$size += (lstat($_))[7] // 0 if -f $_ and !-l $_}}, $dir)
        if -d $dir;
    # nothing was said, set or done in it: only the system prompt is there
    my $empty = (!$said
        and !grep({-e "$dir/$_"} qw(model usage chat.archive agents))
        and !-s "$dir/undo/journal") ? 1 : 0;
    return {name => $s, mtime => $mtime, age => time() - $mtime, first => $first, size => $size, empty => $empty};
}

sub remove_session {
    my ($s) = @_;
    return unless valid_session_name($s) and -d "$SESSIONS_DIR/$s";
    utils::load_cpan("File::Path");
    File::Path::remove_tree("$SESSIONS_DIR/$s");
    delete $AUTO_SESSION{$s};
    return 1;
}

# At the end: a session this process made up a name for and in which nothing
# happened is not kept. (Sessions the user named stay, empty or not.)
sub drop_empty_sessions {
    return unless defined $SESSIONS_DIR;
    foreach my $s (keys %AUTO_SESSION){
        remove_session($s) if -d "$SESSIONS_DIR/$s" and session_info($s)->{empty};
    }
    return;
}

# At the start: what a crash left behind goes (empty sessions with a made-up
# name, older than a day), and with AI_SESSION_KEEP_DAYS every session that
# was not used for that many days, conversation or not. Never $keep, the
# session that is about to be used.
sub tidy_sessions {
    my ($keep) = @_;
    my $days = $::ORIG_ENV{AI_SESSION_KEEP_DAYS};
    $days = undef unless defined $days and $days =~ m/\A\d+(?:\.\d+)?\z/ and $days > 0;
    my $removed = 0;
    foreach my $s (@{get_sessions()}){
        next if $s eq ($keep // '');
        my $i = session_info($s);
        if(is_auto_name($s) and $i->{empty} and $i->{age} > 86400){
            remove_session($s);
        } elsif(defined $days and $i->{age} > $days * 86400){
            $removed += remove_session($s) ? 1 : 0;
        }
    }
    print STDERR "Removed $removed session".($removed == 1 ? "" : "s")." not used for $days days (AI_SESSION_KEEP_DAYS).\n"
        if $removed;
    return $removed;
}

# ask the user, true for a yes
sub confirm {
    my ($question) = @_;
    my $answer = $::T ? eval {$::T->readline("$question [y/N] ")} : do {
        print "$question [y/N] ";
        STDOUT->flush();
        scalar(<STDIN>);
    };
    return (($answer // '') =~ m/\A\s*y(?:es)?\s*\z/i) ? 1 : 0;
}

# /session prune [days] [yes]: remove the sessions that were not used for a
# while, after showing them and asking (not asked with "yes")
sub prune_sessions {
    my ($days, $yes) = @_;
    $days //= $::ORIG_ENV{AI_SESSION_KEEP_DAYS} || 30;
    my @old = sort {$b->{age} <=> $a->{age}} grep {$_->{name} ne $AI_SESSION and $_->{age} > $days * 86400}
        map {session_info($_)} @{get_sessions()};
    if(!@old){
        print "No sessions that were not used for $days days.\n";
        return 0;
    }
    my $size = 0;
    foreach my $i (@old){
        $size += $i->{size};
        printf "  %s  %s  %dk  %s\n", $i->{name}, format_age($i->{age}), ($i->{size} + 1023) / 1024,
            $i->{empty} ? "(empty)" : to_bytes(clip_text($i->{first}, 50));
    }
    my $what = scalar(@old)." session".(@old == 1 ? "" : "s")." not used for $days days, ".int(($size + 1023) / 1024)."k";
    if(!$yes and !confirm("Delete $what?")){
        print "Nothing deleted.\n";
        return 0;
    }
    remove_session($_->{name}) for @old;
    print "Deleted $what.\n";
    refresh_session_completions();
    return scalar(@old);
}

sub switch_session {
    my ($new_session) = @_;
    $new_session = utils::trim($new_session // '');
    if(valid_session_name($new_session) and -d "$SESSIONS_DIR/$new_session"){
        use_session($new_session);
        print "Switched to session: $new_session\n";
    } else {
        print "Session '$new_session' does not exist.\n";
    }
}

sub create_session {
    my ($name) = @_;
    $name = utils::trim($name // '');
    if (!valid_session_name($name)) {
        print "Invalid session name '$name' (use letters, digits, '.', '_' and '-').\n";
        return;
    }
    if (-d "$SESSIONS_DIR/$name") {
        print "Session '$name' already exists.\n";
        return;
    }
    init_session($name);
    print "Created session '$name'.\n";
    refresh_session_completions();
    switch_session($name);
}

sub delete_session {
    my ($name) = @_;
    $name = utils::trim($name // '');
    if (!valid_session_name($name) or !-d "$SESSIONS_DIR/$name") {
        print "Session '$name' does not exist.\n";
        return;
    }
    utils::load_cpan("File::Path");
    File::Path::remove_tree("$SESSIONS_DIR/$name");
    print "Deleted session '$name'.\n";
    if ($name eq $AI_SESSION) {
        # there is always a session to chat in: a new, empty one
        my $new = "session-".new_session_id();
        $AUTO_SESSION{$new} = 1;
        init_session($new);
        use_session($new);
        print "Switched to session: $new\n";
    }
    refresh_session_completions();
}

# Start the current session over: the conversation, what was archived of it,
# the token counters, the undo journal and the transcripts of sub-agents are
# gone. Its name, system prompt, model and input history stay.
sub reset_session {
    utils::load_cpan("File::Path");
    File::Path::remove_tree("$AI_SESSION_DIR/$_") for qw(undo agents);
    unlink(map {"$AI_SESSION_DIR/$_"} qw(chat.archive usage chat.tmp usage.tmp compactions));
    reset_chat();
    print "Session '$AI_SESSION' reset.\n";
    return;
}

sub rename_session {
    my ($old, $new) = @_;
    $old = utils::trim($old // '');
    $new = utils::trim($new // '');
    if (!valid_session_name($old) or !-d "$SESSIONS_DIR/$old") {
        print "Session '$old' does not exist.\n";
        return;
    }
    if (!valid_session_name($new)) {
        print "Invalid session name '$new' (use letters, digits, '.', '_' and '-').\n";
        return;
    }
    if (-d "$SESSIONS_DIR/$new") {
        print "Session '$new' already exists.\n";
        return;
    }
    if (rename("$SESSIONS_DIR/$old", "$SESSIONS_DIR/$new")) {
        use_session($new) if $old eq $AI_SESSION;
        print "Renamed session '$old' to '$new'.\n";
        refresh_session_completions();
    } else {
        print "Failed to rename session: $!\n";
    }
}

sub switch_model {
    my ($choice) = @_;
    $choice = clean_model_name($choice) || clean_model_name($::ORIG_ENV{AI_MODEL});
    if(!length($choice)){
        print "No model given.\n";
        return;
    }
    my ($pairs, $errors) = all_models();
    log::error("no model list from $_") for @$errors;
    my $pair = eval {choice_pair($choice, $pairs)};
    if(!$pair){
        print $@;
        return;
    }
    if(my $err = set_model(@$pair)){
        print "Failed to switch model: $err";
        return;
    }
    print "Switched model to '".model_label($pair)."'.\n";
}

# the model list of the API, undef when it can't be fetched
# How long the start may wait on a server for its model list and its context (seconds). A server that
# takes the connection and never answers must end the wait with an error, not hold the start (setup_commands).
our $LIST_TIMEOUT = 20;
our $LIST_CONNECT_TIMEOUT = 5;

# Every page of it: Anthropic pages its list (20 by default, 1000 at most, the
# last id of a page is the next page's after_id).
sub fetch_models {
    my (%o) = @_;
    my @models;
    my $after;
    for my $page (1 .. 50) {
        my @q = ($AI_PROVIDER // '') eq 'anthropic' ? ('limit=1000') : ();
        push @q, "after_id=$after" if defined $after;
        my $url = "$AI_ENDPOINT_URL/v1/models".(@q ? '?'.join('&', @q) : '');
        # scalar: a provider with no headers returns an empty list, which would shift the trailing options
        my $response = eval {utils::http("get", $url, undef, $api_key, undef, scalar(provider_headers($api_key)),
            timeout => $LIST_TIMEOUT, connect_timeout => $LIST_CONNECT_TIMEOUT)};
        return unless $response;
        my $resp = eval {JSON::XS::decode_json($response)};
        if (ref($resp) eq 'HASH' and ref($resp->{data}) eq 'ARRAY') {
            push @models, @{$resp->{data}};
        } elsif (ref($resp) eq 'ARRAY') {
            push @models, @$resp;
        } else {
            log::error("no model list from $url: the answer is not a list of models");
            return;
        }
        last unless ref($resp) eq 'HASH' and $resp->{has_more} and defined $resp->{last_id} and length $resp->{last_id};
        $after = $resp->{last_id};
    }
    foreach my $m (grep {ref($_) eq 'HASH' and defined $_->{id}} @models){
        my $ctx = $m->{context_length} // $m->{context_window}
               // (ref($m->{meta}) eq 'HASH' ? $m->{meta}{n_ctx} : undef);
        $MODEL_CONTEXT{"$AI_PROVIDER/$m->{id}"} = $ctx + 0 if defined $ctx and $ctx =~ m/^\d+$/ and $ctx > 0;
        $MODEL_CAPS{"$AI_PROVIDER/$m->{id}"} = [grep {defined and !ref} @{$m->{capabilities}}]
            if ref($m->{capabilities}) eq 'ARRAY';
        # what the model is, when the server says it (rocm-inference: chat, embedding, transcription, speech, image, audio, 3d)
        $MODEL_KIND{"$AI_PROVIDER/$m->{id}"} = $m->{kind} if defined $m->{kind} and !ref $m->{kind} and length $m->{kind};
    }
    my $ids = [grep {defined and length} map {ref($_) eq 'HASH' ? $_->{id} : $_} @models];
    log::notice("$AI_ENDPOINT_URL has ".scalar(@$ids)." model(s)") unless $o{quiet};
    return $ids;
}

# The model list of the chat's provider, asked again when it is older than AI_MODELS_MAX_AGE seconds (60 by default; 0: every
# time; off: never, the list of the start stays): a model copied to the server after the start is then in the completion of /model, and the tools that look for a model by
# its capability (look, ask_medical) see it, with no restart. A failed ask keeps the list it has and waits the same time again.
our %MODELS_ASKED; # provider => when its list was last asked for
sub models_fresh {
    return unless $AI_ENDPOINT_URL;
    my $provider = $AI_PROVIDER // '';
    my $max = $::ORIG_ENV{AI_MODELS_MAX_AGE} // 60;
    return if $max =~ m/\A(?:off|never|no)\z/i; # the list of the start only
    $max = 60 unless $max =~ m/\A\d+\z/;
    return if defined $MODELS_ASKED{$provider} and time() - $MODELS_ASKED{$provider} < $max and $max;
    $MODELS_ASKED{$provider} = time();
    my $ids = fetch_models(quiet => 1) or return;
    my $prefix = "$provider/";
    my %now = map {("$prefix$_" => 1)} @$ids;
    # a model gone from the list: its capabilities go too (a tool must not offer a model the server no longer has)
    for my $h (\%MODEL_CAPS, \%MODEL_KIND) {
        delete $h->{$_} for grep {index($_, $prefix) == 0 and !$now{$_}} keys %$h;
    }
    @MODELS = @$ids;
    return $ids;
}

# What a model of the list is: its kind as the server gives it, else read from its capabilities (completion: chat); undef
# when the list says nothing about it. %KIND_ABOUT: the kinds in words, and the tool that uses a model of that kind.
our %KIND_ABOUT = (chat => ['chat'], embedding => ['embeddings'], transcription => ['speech to text', 'transcribe'],
                   speech => ['text to speech', 'speech'], image => ['image generation', 'generate_image'],
                   audio => ['sound generation', 'generate_audio'], '3d' => ['image to 3D model', 'generate_3d'],
                   ocr => ['text reading (OCR)', 'ocr']);
sub model_kind {
    my ($label) = @_;
    return $MODEL_KIND{$label} if defined $MODEL_KIND{$label};
    my $caps = $MODEL_CAPS{$label} or return;
    return 'chat' if grep {$_ eq 'completion'} @$caps;
    for my $k (qw(embedding transcription speech image audio 3d ocr)) {
        return $k if grep {$_ eq $k} @$caps;
    }
    return;
}

# a model in words for the model list: "chat, tools, vision", or "image to 3D model, the generate_3d tool"; '' when unknown
sub model_about {
    my ($label) = @_;
    my $kind = model_kind($label) // return '';
    my ($words, $tool) = @{$KIND_ABOUT{$kind} // [$kind]};
    return join(', ', $words, grep {$_ eq 'tools' or $_ eq 'vision'} @{$MODEL_CAPS{$label} // []}) if $kind eq 'chat';
    return $words.(defined $tool ? ", the $tool tool" : '');
}

# Whether the chat can talk to a model: a chat model, or one the list says nothing about. The reason when it can not.
sub chat_model_error {
    my ($label) = @_;
    my $kind = model_kind($label);
    return undef if !defined $kind or $kind eq 'chat';
    my ($words, $tool) = @{$KIND_ABOUT{$kind} // [$kind]};
    return "$label is not a chat model ($words)".(defined $tool ? ": the $tool tool uses it" : '')."\n";
}

# Whether the server's model list has a model with this capability, for the chat's provider. A server that
# lists none has no model that does.
sub listed_with {
    my ($capability) = @_;
    models_fresh();
    my $prefix = "$AI_PROVIDER/";
    for my $key (grep {index($_, $prefix) == 0} keys %MODEL_CAPS) {
        return 1 if grep {$_ eq $capability} @{$MODEL_CAPS{$key}};
    }
    return 0;
}

# A tool that needs a capability of the server is offered by its flag: 1 always, 0 never. Unset (the default),
# when the server's list has a model with the capability: vision for the image tool, image for generate_image,
# audio for generate_audio.
sub flag_allows {
    my ($flag, $capability) = @_;
    my $set = $::ORIG_ENV{$flag} // '';
    return 0 if length($set) and !$set;
    return 1 if $set;
    return listed_with($capability);
}

sub vision_allowed { return flag_allows('AI_VISION', 'vision') }

# context size a local llama.cpp server runs with
sub fetch_server_context {
    my $response = eval {utils::http("get", "$AI_ENDPOINT_URL/props", undef, $api_key, undef, undef,
        timeout => $LIST_TIMEOUT, connect_timeout => $LIST_CONNECT_TIMEOUT)};
    my $props = $response ? eval {JSON::XS::decode_json($response)} : undef;
    unless (ref($props) eq 'HASH' and ref($props->{default_generation_settings}) eq 'HASH') {
        log::notice("no context from $AI_ENDPOINT_URL/props: ".($utils::http_error // 'bad answer'));
        return;
    }
    my $ctx = $props->{default_generation_settings}{n_ctx};
    $SERVER_CONTEXT = $ctx + 0 if defined $ctx and $ctx =~ m/^\d+$/ and $ctx > 0;
    log::notice("context of $AI_ENDPOINT_URL: ".($SERVER_CONTEXT // 'unknown')." tokens") if defined $SERVER_CONTEXT;
    return $SERVER_CONTEXT;
}

sub list_models {
    my ($pairs, $errors) = all_models();
    log::error("no model list from $_") for @$errors;
    if(!@$pairs){
        print "Current model: ".(current_label() || '<server default>')."\n";
        return;
    }
    my $current = current_label();
    foreach my $pair (@$pairs) {
        my $label = model_label($pair);
        my $about = model_about($label);
        $about = length($about) ? "  ($about)" : '';
        if ($label eq $current) {
            print "${colors::green_color}* $label${colors::reset_color}$about\n";
        } else {
            print "  $label$about\n";
        }
    }
    $cmds->{'/model'} = {map {(model_label($_), sub {0})} @$pairs} if $cmds;
    return;
}

sub prompt_templates {
    return [sort map {s/.*\///r} grep {-f $_} glob("$FindBin::Bin/ai/*")];
}

sub list_prompts {
    my $current = slurp($PROMPT_FILE) // '';
    foreach my $name (@{prompt_templates()}) {
        my $data = slurp("$FindBin::Bin/ai/$name") // next;
        if ($current eq $data) {
            print "${colors::green_color}* $name${colors::reset_color}\n";
        } else {
            print "  $name\n";
        }
    }
}

# use another prompt template for this session, the conversation is kept
sub switch_prompt {
    my ($new_prompt) = @_;
    $new_prompt = utils::trim($new_prompt // '') =~ s/.*\///r;
    my $template = $new_prompt =~ m/^[\w.\-]+$/ ? slurp("$FindBin::Bin/ai/$new_prompt") : undef;
    if(!defined $template){
        print "Failed to read prompt template '$new_prompt'.\n";
        return;
    }
    if(!eval {
        spew($PROMPT_FILE, $template);
        spew("$AI_SESSION_DIR/template", "$new_prompt\n");
        my @msgs = load_messages();
        shift @msgs if @msgs and ($msgs[0]{role} // '') eq 'system';
        write_messages({role => 'system', content => to_text(system_prompt())}, @msgs);
        1;
    }){
        print "Failed to switch prompt: $@";
        return;
    }
    print "Switched system prompt.\n";
}

# The undo journal of the session: every file change of the tools, newest last
sub undo_journal {
    my $data = slurp("$AI_SESSION_DIR/undo/journal") // '';
    return grep {ref($_) eq 'HASH'} map {eval {JSON::XS::decode_json($_)}} grep {m/\S/} split m/\n/, $data;
}

sub undo_describe {
    my ($e) = @_;
    my $what = $e->{op} eq 'move' ? "$e->{path} -> $e->{to}" : $e->{path};
    return "$e->{tool} $what".($e->{op} eq 'write' && !$e->{existed} ? " (new file)" : "");
}

# Take back the last file change a tool made. Returns what was undone, dies
# when that is not possible.
sub undo_last {
    my @j = undo_journal();
    my $e = pop @j
        or die "nothing to undo\n";
    my $dir = "$AI_SESSION_DIR/undo";
    my $restore = sub {
        die "no copy of the old content was kept\n" unless defined $e->{backup};
        my $old = slurp("$dir/$e->{backup}") // die "the copy of the old content is gone\n";
        open(my $fh, '>', $e->{path}) or die "cannot write $e->{path}: $!\n";
        print {$fh} $old;
        close($fh) or die "cannot write $e->{path}: $!\n";
        chmod($e->{mode} & 07777, $e->{path}) if defined $e->{mode};
    };
    if($e->{op} eq 'write' and $e->{existed}){
        &{$restore}();
    } elsif($e->{op} eq 'write'){
        unlink($e->{path}) or die "cannot delete $e->{path}: $!\n" if -e $e->{path};
    } elsif($e->{op} eq 'delete'){
        die "$e->{path} exists again\n" if -e $e->{path};
        &{$restore}();
    } elsif($e->{op} eq 'rmdir'){
        mkdir($e->{path}) or die "cannot create $e->{path}: $!\n";
    } elsif($e->{op} eq 'move'){
        die "$e->{path} exists again\n" if -e $e->{path};
        rename($e->{to}, $e->{path}) or die "cannot move $e->{to} back: $!\n";
    } elsif($e->{op} eq 'mkdir'){
        rmdir($_) for reverse @{$e->{created} // []};
    }
    unlink("$dir/$e->{backup}") if defined $e->{backup};
    spew("$dir/journal", join('', map {JSON::XS->new->utf8->canonical->encode($_)."\n"} @j));
    return $e;
}

# add the files of the current directory that match a regex to the chat
sub add_files {
    my ($rx) = @_;
    my $dir_rx = eval {qr/$rx/};
    if(!$dir_rx){
        print "Bad pattern '$rx': $@";
        return;
    }
    my @ignore = map {glob($_)} grep {length and !m/^#/} map {utils::trim($_)}
        split m/\n/, slurp('.aiignore') // '';
    opendir(my $dh, Cwd::cwd())
        or return;
    foreach my $file (sort readdir($dh)) {
        next if $file =~ m/^\./;
        next unless -f $file;
        next if $file !~ m/$dir_rx/;
        next if grep {$file eq $_} @ignore;
        my $data = slurp($file);
        next unless length($data // "");
        $data = "$file:\n".'```'."\n".$data."\n".'```'."\n";
        append_messages({role => 'user', content => to_text($data)});
        print "${colors::green_color}✓${colors::reset_color} added $file to chat\n";
    }
    closedir $dh;
    return;
}

#------------------------------------------------------------------------------
# slash commands: the one table that drives execution, /help and completion
#   run:      sub($args) returns true to leave the chat
#   complete: sub() returns the completion (sub)tree, default none

our @COMMANDS;
@COMMANDS = (
    '/exit'  => {
        help => 'leave the chat',
        run  => sub {1},
    },
    '/quit'  => {
        help => 'leave the chat',
        run  => sub {1},
    },
    '/help' => {
        help => 'show this list',
        run  => sub {
            my %c = @COMMANDS;
            printf "  %-34s %s\n", $c{$_}{usage} // $_, $c{$_}{help} for grep {!ref} @COMMANDS;
            return 0;
        },
    },
    '/clear' => {
        help => 'forget the conversation, keep the system prompt',
        run  => sub {reset_chat(); 0},
    },
    '/history' => {
        help => 'show the input history',
        run  => sub {print slurp($HISTORY_FILE) // ''; 0},
    },
    '/debug' => {
        help => 'enable debug logging',
        run  => sub {$::DEBUG = 1; 0},
    },
    '/nodebug' => {
        help => 'disable debug logging',
        run  => sub {$::DEBUG = 0; 0},
    },
    '/tools' => {
        help => 'list the tools the model can call',
        run  => sub {
            print "Available tools:\n";
            foreach my $name (grep {tools::available($_)} sort keys %$tools::TOOLS) {
                print "  $name: $tools::TOOLS->{$name}{description}\n";
            }
            return 0;
        },
    },
    '/system' => {
        usage => '/system <text>',
        help  => 'add a system message to the conversation',
        run   => sub {
            my ($args) = @_;
            if(length($args)){
                append_messages({role => 'system', content => to_text($args)});
            } else {
                print "Usage: /system <text>\n";
            }
            return 0;
        },
    },
    '/files' => {
        usage => '/files [regex]',
        help  => 'add matching files of the current directory to the chat',
        run   => sub {add_files($_[0]); 0},
    },
    '/chdir' => {
        usage => '/chdir <dir>',
        help  => 'change the working directory (also /cd)',
        run   => sub {
            my ($args) = @_;
            chdir(length($args) ? $args : ($::ORIG_ENV{HOME} // '/'))
                or print "Failed to change directory to $args: $!\n";
            return 0;
        },
    },
    '/ls' => {
        help => 'list the working directory',
        run  => sub {
            if(opendir(my $dh, Cwd::cwd())){
                print "$_\n" for sort grep {!m/^\./} readdir($dh);
                closedir $dh;
            }
            return 0;
        },
    },
    '/workspace' => {
        usage => '/workspace [dir|none]',
        help  => 'show or set the directory the file tools are confined to',
        run   => sub {
            my ($args) = @_;
            if(length($args)){
                eval {set_workspace($args); 1}
                    or print "Cannot set the workspace: $@";
            }
            print "Workspace: ".($WORKSPACE // 'none, the file tools can go anywhere')."\n";
            print "Also allowed: @WORKSPACE_ALLOW\n" if @WORKSPACE_ALLOW;
            my $state = sandbox_state();
            my %p = sandbox_policy();
            print "Sandbox for bash, perl, grep: "
                .($state eq 'on' ? "landlock (kernel ABI ".sandbox::abi().")\n"
                    ."  write: ".join(' ', grep {-e $_} @{$p{write}})."\n"
                    ."  read:  ".($p{read} ? join(' ', grep {-e $_} @{$p{read}})." + the above" : "everything")."\n"
                : $state eq 'unavailable' ? "not available, this kernel has no landlock\n"
                : "off\n");
            return 0;
        },
    },
    '/pwd' => {
        help => 'print the working directory',
        run  => sub {print Cwd::cwd()."\n"; 0},
    },
    '/session' => {
        usage => '/session [list|create|delete|rename|switch|reset|prune] [name]',
        help  => 'manage sessions, "/session <name>" switches',
        run   => sub {
            my ($args) = @_;
            my ($sub, $rest) = split m/\s+/, $args, 2;
            $sub  //= '';
            $rest //= '';
            if ($sub eq '' or ($sub eq 'list' and $rest eq '')) {
                list_sessions();
            } elsif ($sub eq 'create' and length($rest)) {
                create_session($rest);
            } elsif ($sub eq 'delete' and length($rest)) {
                delete_session($rest);
            } elsif ($sub eq 'prune' and $rest =~ m/\A(?:(\d+(?:\.\d+)?)\s*)?(yes|-y)?\z/) {
                prune_sessions($1, $2);
            } elsif ($sub eq 'prune') {
                print "Usage: /session prune [days] [yes]\n";
            } elsif ($sub eq 'reset' and $rest eq '') {
                reset_session();
            } elsif ($sub eq 'rename' and $rest =~ m/^(\S+)$/) {
                rename_session($AI_SESSION, $1); # one name: the current session
            } elsif ($sub eq 'rename' and $rest =~ m/^(\S+)\s+(\S+)$/) {
                rename_session($1, $2);
            } elsif ($sub eq 'switch' and length($rest)) {
                switch_session($rest);
            } elsif ($sub =~ m/^(?:create|delete|rename|switch)$/) {
                print "Usage: /session $sub <name>".($sub eq 'rename' ? ' <new name>' : '')."\n";
            } else {
                switch_session($args);
            }
            return 0;
        },
        complete => sub {
            my $s = get_sessions();
            return {
                'list'   => sub {0},
                'create' => sub {0},
                'reset'  => sub {0},
                'prune'  => sub {0},
                'delete' => {map {($_, sub {0})} @$s},
                'rename' => {map {($_, sub {0})} @$s},
                'switch' => {map {($_, sub {0})} @$s},
                map {($_, sub {0})} @$s,
            };
        },
    },
    '/model' => {
        usage => '/model [name]',
        help  => 'list the models, or set the model of this session',
        run   => sub {
            my ($args) = @_;
            length($args) ? switch_model($args) : list_models();
            return 0;
        },
        complete => sub {models_fresh(); return +{map {($_, sub {0})} @MODELS}},
    },
    '/usage' => {
        usage => '/usage [reset]',
        help  => 'token usage of this session, "reset" starts counting again',
        run   => sub {
            my ($args) = @_;
            if($args eq 'reset'){
                my $u = load_usage();
                save_usage({map {($_ => $u->{$_})} grep {$_ eq 'chars_per_token'} keys %$u});
                status_info();
                print "Usage of session '$AI_SESSION' reset.\n";
                return 0;
            }
            my $u = load_usage();
            my @msgs = load_messages();
            my $limit = context_limit();
            printf "requests:   %d\n", $u->{requests} // 0;
            printf "tokens:     %s%d in + %d out = %d%s\n", $u->{estimated} ? '~' : '',
                $u->{prompt_tokens} // 0, $u->{completion_tokens} // 0, $u->{total_tokens} // 0,
                $::ORIG_ENV{AI_TOKEN_BUDGET} ? " of $::ORIG_ENV{AI_TOKEN_BUDGET} (AI_TOKEN_BUDGET)" : "";
            printf "context:    ~%d tokens in %d messages%s\n", estimate_tokens(@msgs), scalar(@msgs),
                $limit ? sprintf(", %d%% of %d", 100 * estimate_tokens(@msgs) / $limit, $limit) : ", window size unknown (AI_CONTEXT_TOKENS)";
            # the tool calls of the session: how many, how many failed, how long they took (the slowest first)
            my $tools = $u->{tools} // {};
            if(%$tools){
                print "tools:\n";
                for my $name (sort {$tools->{$b}{seconds} <=> $tools->{$a}{seconds} || $a cmp $b} keys %$tools){
                    my $s = $tools->{$name};
                    printf "  %-16s %4d calls, %d errors, %s in all, %s on average\n", $name, $s->{calls}, $s->{errors} // 0,
                        fmt_secs($s->{seconds}), fmt_secs($s->{calls} ? $s->{seconds} / $s->{calls} : 0);
                }
            }
            return 0;
        },
        complete => sub {return +{reset => sub {0}}},
    },
    '/restart' => {
        help => 'make the request that failed (a server error) again, on the chat as it is: the tool runs before it stay',
        run  => sub {
            if(!failed_turn()){
                print "Nothing to restart: the last request did not fail.\n";
                return 0;
            }
            local $BUSY = 1;
            $::ABORT = 0;
            restart_turn();
            $::ABORT = 0;
            return 0;
        },
    },
    '/retry' => {
        help => 'ask the last request again: its answer and tool runs are dropped',
        run  => sub {
            my @gone = rewind_chat(1);
            if(!@gone){
                print "Nothing to retry.\n";
                return 0;
            }
            local $BUSY = 1;
            $::ABORT = 0;
            chat_completion(to_bytes($gone[0]{content}));
            $::ABORT = 0;
            return 0;
        },
    },
    '/rewind' => {
        usage => '/rewind [n]',
        help  => 'take the last exchange (or n) out of the conversation',
        run   => sub {
            my ($args) = @_;
            if(length($args) and $args !~ m/^[1-9]\d*$/){
                print "Usage: /rewind [n]\n";
                return 0;
            }
            my @gone = rewind_chat($args || 1);
            if(!@gone){
                print "Nothing to rewind.\n";
                return 0;
            }
            my @inputs = grep {is_user_input($_)} @gone;
            print "Removed ".scalar(@inputs)." exchange".(@inputs == 1 ? "" : "s")." (".scalar(@gone)." messages), back to before:\n";
            print to_bytes(clip_lines($inputs[0]{content}, 2, "  "));
            return 0;
        },
    },
    '/context' => {
        usage => '/context [summary]',
        help  => 'how full the context is and its compactions; "summary" shows the last summary',
        run   => sub {
            my ($args) = @_;
            my @msgs = load_messages();
            if(($args // '') eq 'summary'){
                my ($note) = grep {($_->{content} // '') =~ m/\A\[Summary of the conversation so far/} reverse @msgs;
                print $note ? "$note->{content}\n" : "No summary yet.\n";
                return 0;
            }
            my $tok   = estimate_tokens(@msgs);
            my $limit = context_limit();
            printf "messages:    %d\n", scalar(@msgs);
            printf "tokens:      ~%d%s\n", $tok, $limit ? sprintf(" of %d (%d%%)", $limit, 100 * $tok / $limit) : " (window unknown)";
            my $archive = slurp("$AI_SESSION_DIR/chat.archive") // '';
            printf "archived:    %d messages\n", scalar(() = $archive =~ m/\n/g);
            my @c = grep {ref($_) eq 'HASH'} map {eval {$::JSON->decode($_)}} grep {m/\S/} split /\n/, slurp("$AI_SESSION_DIR/compactions") // '';
            printf "compactions: %d\n", scalar(@c);
            if(@c){
                my $l = $c[-1];
                printf "last:        %s, %s -> %s messages, ~%s -> ~%s tokens (%s)\n", scalar(localtime($l->{time})),
                    $l->{messages}[0], $l->{messages}[1], $l->{tokens}[0], $l->{tokens}[1], $l->{how};
            }
            print "thinking:    ".thinking_text()."\n";
            return 0;
        },
    },
    '/thinking' => {
        usage => '/thinking [on|off|low|medium|high|<tokens>|default]',
        help  => 'the reasoning of the model in this session: on, off, a level (low, medium, high), a token budget, or the default',
        run   => sub {
            my ($args) = @_;
            $args = lc(utils::trim($args // ''));
            if(length $args){
                if($args !~ m/^(?:default|on|off|low|medium|high|\d+)$/){
                    print "Usage: /thinking on|off|low|medium|high|<tokens>|default\n";
                    return 0;
                }
                if(!eval {set_thinking($args); 1}){
                    print "Failed to set thinking: $@";
                    return 0;
                }
            }
            print "thinking: ".thinking_text()."\n";
            return 0;
        },
        complete => sub {return +{map {($_ => sub {0})} qw(on off low medium high default)}},
    },
    '/thinking-view' => {
        usage => '/thinking-view [spin|text|off]',
        help  => 'how the thinking of the model is shown: spin (a spinner, the default), text (streamed) or off; for this run',
        run   => sub {
            my ($args) = @_;
            $args = lc(utils::trim($args // ''));
            if(length $args){
                if($args =~ m/\A(?:spin|text|off)\z/){
                    $THINKING_VIEW = $args;
                } else {
                    print "Usage: /thinking-view spin|text|off\n";
                    return 0;
                }
            }
            print "thinking view: ".thinking_view()."\n";
            return 0;
        },
        complete => sub {return +{map {($_ => sub {0})} qw(spin text off)}},
    },
    '/voice' => {
        usage => '/voice [seconds]',
        help  => 'talk: Enter starts, then Enter or a pause sends the words, Esc cancels (or a number of seconds)',
        run   => sub {
            my ($args) = @_;
            # a number: that long; nothing, at a terminal: push to talk; else the default length
            my $secs = ($args // '') =~ m/^\s*(\d+(?:\.\d+)?)\s*$/ ? $1
                : ($args // '') =~ m/\S/ ? ($::ORIG_ENV{AI_VOICE_SECONDS} // 5)
                : (-t STDIN) ? undef
                : ($::ORIG_ENV{AI_VOICE_SECONDS} // 5);
            my $text = do {local $BUSY = 1; voice_once($secs)};
            if(!defined $text){
                print "Nothing heard.\n" unless utils::aborted() or $ai::VOICE_CANCELLED;
                $::ABORT = 0;
                return 0;
            }
            print "${colors::blue_color3}heard:${colors::reset_color} ".to_text($text)."\n";
            chat_completion(to_text($text));
            $::ABORT = 0;
            return 0;
        },
    },
    '/live' => {
        usage => '/live FILE.wav',
        help  => 'transcribe a WAV file live: the words as the speech server commits them (rocm-inference --nemotron, AI_ASR_URL)',
        run   => sub {
            my ($args) = @_;
            local $BUSY = 1;
            my $file = utils::trim($args // '');
            if(length $file){
                live_file($file);
            } else {
                print "Give a WAV file: /live FILE.wav\n";
            }
            $::ABORT = 0;
            return 0;
        },
    },
    '/compact' => {
        help => 'summarize the older messages to free context',
        run  => sub {
            local $BUSY = 1;
            compact_context(summarize => 1)
                or print "Nothing to compact.\n";
            $::ABORT = 0;
            return 0;
        },
    },
    '/undo' => {
        usage => '/undo [list]',
        help  => 'take back the last file change of a tool, "list" shows them',
        run   => sub {
            my ($args) = @_;
            if($args eq 'list'){
                my @j = undo_journal();
                print "Nothing to undo.\n" unless @j;
                my $n = @j;
                print sprintf("%3d  ", $n--).undo_describe($_)."\n" for reverse @j;
                return 0;
            }
            my $e = eval {undo_last()};
            if(!$e){
                print "Cannot undo: $@";
                return 0;
            }
            print "Undone: ".undo_describe($e)."\n";
            return 0;
        },
        complete => sub {return +{list => sub {0}}},
    },
    '/prompt' => {
        usage => '/prompt [name]',
        help  => 'list the prompt templates, or switch the system prompt',
        run   => sub {
            my ($args) = @_;
            length($args) ? switch_prompt($args) : list_prompts();
            return 0;
        },
        complete => sub {return +{map {($_, sub {0})} @{prompt_templates()}}},
    },
);
our %COMMANDS = (@COMMANDS, '/cd' => {@COMMANDS}->{'/chdir'});

# Runs a "/command": returns undef when $line is not one (it is chat then),
# 1 when the chat should end, 0 otherwise. A command is never sent to the LLM.
sub handle_command {
    my ($line) = @_;
    return unless defined $line and $line =~ m{^/};
    log::info("Command: $line");
    my ($name, $args) = $line =~ m{^(/\S*)\s*(.*?)\s*$}s;
    my $c = $COMMANDS{$name};
    if (!$c) {
        print "Unknown command: $name (try /help)\n";
        return 0;
    }
    my $r = eval {&{$c->{run}}($args)};
    if ($@) {
        print "${colors::red_color}$name failed: $@${colors::reset_color}";
        return 0;
    }
    return $r ? 1 : 0;
}

# build the completion tree out of the command table
sub setup_commands {
    if (!@MODELS and $AI_ENDPOINT_URL) {
        log::notice("asking $AI_ENDPOINT_URL for its models (up to $LIST_TIMEOUT s)");
        my $models = fetch_models();
        $MODELS_ASKED{$AI_PROVIDER // ''} = time();
        log::notice("no model list from $AI_ENDPOINT_URL: ".($utils::http_error // 'bad answer')) unless defined $models;
        @MODELS = @{$models // []};
        fetch_server_context()
            if $::ORIG_ENV{AI_LOCAL_SERVER} and !defined $::ORIG_ENV{AI_CONTEXT_TOKENS};
        # no model set (AI_MODEL, the session's): the first one of the provider's list
        if (!length($SESSION_MODEL // '') and @MODELS) {
            $SESSION_MODEL = $MODELS[0];
            status_info();
            log::info("no model set: using $SESSION_MODEL, the first model of $AI_PROVIDER");
        }
    }
    $cmds = {map {
        my $c = $COMMANDS{$_};
        ($_ => $c->{complete} ? &{$c->{complete}}() : $c->{run})
    } keys %COMMANDS};
    return;
}

sub refresh_session_completions {
    return unless $cmds;
    $cmds->{'/session'} = &{$COMMANDS{'/session'}{complete}}();
    return;
}

sub chat_word_completions_cli {
    my ($text, $line, $start, $end) = @_;
    $line =~ s/ +$//g;
    my $cfg = $cmds;
    my @wrd = split m/\s+/, $line, -1;
    log::info("W: >".join("rcs, ", @wrd)."<");
    foreach my $w (@wrd) {
        my @rcs = ();
        return '' if defined $cfg and ref($cfg) ne 'HASH';
        foreach my $k (sort keys %$cfg) {
            push @rcs, $k if !index($k, $w) or $k eq $w;
        }
        if(@rcs == 1 and exists $cfg->{$rcs[0]}){
            $cfg = $cfg->{$rcs[0]};
            if($rcs[0] ne $w){
                if ($wrd[-1] eq '' or ($w eq $wrd[-1] and $text)){
                    return $rcs[0];
                }
            } else {
                return $rcs[0] if $w eq $wrd[-1] and $text;
            }
        } else {
            my $common = lccs(@rcs);
            return '' unless length($common);
            return $common, @rcs if $common ne $w;
            return '', @rcs if $w eq $wrd[-1];
            $cfg = $cfg->{$w};
        }
    }
    if(ref($cfg) eq 'HASH'){
        return '', sort keys %$cfg;
    }
    return '';
}

sub lccs {
    my ($prefix, @strings) = @_;
    foreach my $string (@strings) {
        $prefix = substr $prefix, 0, length $string;
        chop $prefix until 0 == index $string, $prefix;
    }
    return $prefix;
}

sub exitshell {
    exit 0;
}

sub setup_readline {
    local $ENV{PERL_RL} = 'Gnu';
    local $ENV{TERM}    = $::ORIG_ENV{TERM} // 'vt220';
    my $sig_h = $SIG{INT} = sub {$::LOOP = 0};
    eval {
        utils::load_cpan("Term::ReadLine");
        utils::load_cpan("Term::ReadLine::Gnu");
    };
    if($@){
        print STDERR "Please install Term::ReadLine and Term::ReadLine::Gnu\n\nE.g.:\n  sudo apt install libterm-readline-gnu-perl\n";
        exit 1;
    }
    my $term = Term::ReadLine->new("aicli");
    my $attribs = $term->Attribs;
    $attribs->{catch_signals}  = 0;
    $attribs->{catch_sigwinch} = 0;
    $attribs->{event_hook}     = sub {
        die "EXIT WANTED: 6df87ccd-2c9a-4303-982c-54b60ebb2aa1\n"
            unless $::LOOP
    };
    $attribs->{horizontal_scroll_mode} = 0;
    $attribs->{attempted_completion_function} = \&chat_word_completions_cli;
    $attribs->{ignore_completion_duplicates}  = 1;
    $term->read_init_file("$BASE_DIR/inputrc");
    $term->ReadLine('Term::ReadLine::Gnu') eq 'Term::ReadLine::Gnu'
        or die "Term::ReadLine::Gnu needs to be loaded\n";
    $term->enableUTF8();
    $term->using_history();
    $term->ReadHistory($HISTORY_FILE);
    $term->clear_signals();
    $SIG{WINCH} = sub {
        $term->reset_screen_size();
        my ($n_rows, $n_cols) = $term->get_screen_size();
        $TUI->resize(); # the footer moves to the new bottom
        fit_readline();
        $term->redisplay();
        return;
    };
    $SIG{INT} = $SIG{TERM} = sub {
        # ctrl-C while the LLM or a tool is busy: stop that turn, stay in the chat
        if($BUSY and ($_[0] // '') eq 'INT'){
            $::ABORT = 1;
            return;
        }
        $term->write_history($HISTORY_FILE);
        $term->clear_message();
        $term->crlf();
        $term->set_prompt("");
        $term->redisplay();
        $term->resize_terminal();
        $term->free_line_state();
        $term->cleanup_after_signal();
        return &$sig_h(@_) if defined $sig_h and ref($sig_h) eq 'CODE';
        return;
    };
    $term->add_defun("flag-insert-newline", sub {
        my ($c, $k) = @_;
        $::shift_enter_pressed = 1;
        $::P1OR2 = 1;
        $term->insert_text("\n");
        $term->redisplay();
        $attribs->{done} = 1;
        return 0;
    });
    $term->parse_and_bind('"\e[13;2u": flag-insert-newline');
    $term->clear_message();
    $term->on_new_line();
    $term->redisplay();
    $term->reset_screen_size();
    return $term;
}

sub get_chat_prompt {
    my ($f) = @_;
    # https://jafrog.com/2013/11/23/colors-in-terminal.html
    # https://ss64.com/bash/syntax-colors.html
    # with the footer on, it shows the session and the model: the prompt is short
    my $prompt_term1  = ($TUI and $TUI->bar())
        ? ($::ORIG_ENV{AI_PS1}
        //   $colors::reset_color.$colors::blue_color3.tui::glyph(q(arrow)).' '.$colors::reset_color)
        : ($::ORIG_ENV{AI_PS1}
        //   $colors::reset_color
            .$colors::blue_color3
            .tui::glyph(q(open)).'$AI_SESSION'.($SESSION_MODEL?'\[$SESSION_MODEL\]':'').tui::glyph(q(close)).' '.tui::glyph(q(arrow)).' '
            .$colors::reset_color);
    my $prompt_term2  =
            $::ORIG_ENV{AI_PS2}
        //   $colors::reset_color
            .$colors::blue_color3
            .tui::glyph(q(bar)).' '
            .$colors::reset_color;
    my $ps1 = eval 'return "'.$prompt_term1.'"' || tui::glyph(q(arrow)).' ';
    my $ps2 = eval 'return "'.$prompt_term2.'"' || tui::glyph(q(bar)).' ';
    return $ps2 if $f;
    return $ps1;
}

# Reads what the user wants: returns the (multi-line) chat text, or undef when
# the chat is over. Slash commands are executed here, they never come out.
sub input_terminal {
    my ($term) = @_;
    $::T = $term // setup_readline();
    return sub {
        my $buf = '';
        my $mlm = 0;
        $::shift_enter_pressed = 0;
      READ_AGAIN:
        return unless $::LOOP;
        my $line = eval{$::T->readline(get_chat_prompt($::P1OR2))};
        if($@ and $@ !~ m/EXIT WANTED: 6df87ccd-2c9a-4303-982c-54b60ebb2aa1/){
            die $@;
        }
        return unless defined $line;
        return unless $::LOOP;
        log::info("CURRENT BUF: >>$buf<<LINE>>$line<<");
        $line //= "";
        # e.g. a regular command /
        if((!$mlm or $line =~ m/^$/ms) and length($buf)){
            $mlm = 0;
            $::P1OR2 = 0;
            log::info("BUF: >>$buf<<");
            $::T->addhistory($buf);
            $::T->write_history($HISTORY_FILE);
            chomp $buf;
            return $buf;
        }
        if($::shift_enter_pressed or $mlm){
            $::shift_enter_pressed = 0;
            $mlm = 1;
            $::P1OR2 = 1;
            $buf .= "$line\n" if length($line);
            goto READ_AGAIN;
        }
        if($line !~ m/^$/ms and !length($buf) and !$mlm){
            if($line =~ m{^/}){
                $::T->addhistory($line);
                $::T->write_history($HISTORY_FILE);
                my $r_val = handle_command($line);
                return if ($r_val // 0) == 1;
                goto READ_AGAIN;
            }
            $buf .= "$line\n";
            $mlm = 0;
            $::P1OR2 = 0;
            log::info("BUF: >>$buf<<");
            $::T->addhistory($buf);
            $::T->write_history($HISTORY_FILE);
            chomp $buf;
            return $buf;
        }
        $buf .= "$line\n" if length($line);
        goto READ_AGAIN;
    };
}

sub input_stdin {
    return sub {
        my $line = <STDIN>;
        return unless defined $line;
        if ($line =~ m|^/|) {
            chomp $line;
            return if (handle_command($line) // 0) == 1;
            return "";
        }
        return $line;
    };
}

# the status line, animated by the event loop
sub start_status_line {
    my (%o) = @_;
    $TUI = tui->new($o{bar} ? () : (mode => 'line'));
    # the footer: the lines above it are what readline has to work with
    fit_readline() if $o{bar} and $TUI->open();
    status_info();
    $TUI->clear();
    $log::before_print = sub {$TUI->clear()};
    $loop::on_tick = sub {$TUI->tick()};
    $loop::on_idle = sub {$TUI->clear()};
    return;
}

# One request and done (ai.pl -p): returns the exit code, 0 when the model
# answered, 1 on an error, 130 when interrupted.
# Speech: the microphone is recorded by a recorder (AI_RECORDER, pw-record by
# default) started as a child, the recording goes to the speech recognizer
# (AI_ASR_URL, an OpenAI compatible /v1/audio/transcriptions, e.g. FastFlowLM on
# the NPU), and the text is the next request.

# the path of a program: as it is when it has a slash, else searched in PATH
sub find_program {
    my ($name) = @_;
    return $name if $name =~ m{/} and -x $name;
    for my $dir (split /:/, $::ORIG_ENV{PATH} // '/usr/local/bin:/usr/bin:/bin') {
        return "$dir/$name" if length($dir) and -x "$dir/$name";
    }
    return;
}

# start the recorder on $file: a child in the event loop. Returns the job, or
# undef when there is no recorder. The recorder finishes the file on SIGINT.
# a WAV file of 16-bit mono PCM at 16 kHz, the format of the recorder
sub wav_of_pcm {
    my ($pcm) = @_;
    return 'RIFF'.pack('V', 36 + length $pcm).'WAVE'.'fmt '.pack('V', 16)
        .pack('vvVVvv', 1, 1, 16000, 32000, 2, 16).'data'.pack('V', length $pcm).$pcm;
}

# the loudest sample of 16-bit PCM bytes, 0 to 32767
sub pcm_peak {
    my ($pcm) = @_;
    my $peak = 0;
    foreach my $sample (unpack('s<*', substr($pcm, 0, length($pcm) - length($pcm) % 2))){
        my $abs = abs($sample);
        $peak = $abs if $abs > $peak;
    }
    return $peak;
}

# the level of a recording while it is made: the loudest sample of the last
# quarter second, from 0 (silence, -60 dB and below) to 1 (full scale)
sub voice_level {
    my ($file) = @_;
    open(my $fh, '<:raw', $file) or return 0;
    my $size = -s $fh // 0;
    seek($fh, $size > 8000 ? $size - 8000 : 0, 0);
    my $got = read($fh, my $buf, 8000) // 0;
    close($fh);
    my $peak = pcm_peak(substr($buf, 0, $got));
    return 0 unless $peak;
    my $level = (20 * log($peak / 32768) / log(10) + 60) / 60;
    return $level < 0 ? 0 : $level > 1 ? 1 : $level;
}

# the last levels of the recording in progress, for the footer
our @VOICE_LEVELS;

# the footer item of a recording: the record glyph and eight level cells
sub voice_meter {
    my $bars = tui::glyph('levels');
    my @cells = map {$bars->[int($_ * (@$bars - 1) + 0.5)]} @VOICE_LEVELS;
    unshift @cells, ($bars->[0]) x (8 - @cells);
    return tui::glyph('rec').' '.join('', @cells);
}

# samples the level of the file, every 0.15 s, until the flag is cleared
sub voice_meter_start {
    my ($file, $alive) = @_;
    my $pause = $::ORIG_ENV{AI_VOICE_PAUSE} // 1.2;
    my ($spoke, $quiet_since) = (0, undef);
    my $sample;
    $sample = sub {
        if(!$$alive){
            undef $sample; # the closure refers to itself
            return;
        }
        my $level = voice_level($file);
        push @VOICE_LEVELS, $level;
        shift @VOICE_LEVELS while @VOICE_LEVELS > 8;
        my $now = Time::HiRes::time();
        if($level >= 0.17){ # speech: about -50 dB and louder
            $spoke = 1;
            $quiet_since = undef;
        } elsif($spoke){
            $quiet_since //= $now;
            if($now - $quiet_since >= $pause and $ai::VOICE_END){
                $spoke = 0;
                $ai::VOICE_END->();
            }
        }
        loop::timer(0.15, $sample);
    };
    $sample->();
    return;
}

# the preview of the recording in progress: the words that are final (two
# passes agree on them) and the provisional ones of the last pass
our @HEARD_COMMITTED;
our @HEARD_PROVISIONAL;

# the words of a live transcription (/live): the footer shows them as the server commits them
our $LIVE_WORDS = [];

sub live_line {
    my $max = ($TUI->width() // 80) - 30;
    $max = 20 if $max < 20;
    my $t = live_speech::display($LIVE_WORDS, $max);
    return length $t ? $t : tui::glyph('ellipsis');
}

# Transcribes a WAV file live (/live): the footer shows the words as they come (the tentative ones grey), and the text is then
# printed as /voice prints what it heard. Esc or ctrl-C cancels it: the stream is closed and "[cancelled]" is printed.
sub live_file {
    my ($file) = @_;
    my ($pcm, $why) = live_speech::read_wav($file);
    return print "${colors::cyan_color}$why${colors::reset_color}\n" unless defined $pcm;
    my ($finished, $text, $err) = (0, undef, undef);
    $LIVE_WORDS = [];
    my $job = live_speech::transcribe($pcm,
        update => sub { $LIVE_WORDS = $_[0] },
        done   => sub { ($text, $err) = @_; $finished = 1 });
    $TUI->set('heard', \&live_line);
    loop::run(sub {$finished or utils::aborted()});
    $TUI->unset('heard');
    live_speech::cancel($job) unless $finished;
    $LIVE_WORDS = [];
    if(defined $err){
        print "${colors::cyan_color}[$err]${colors::reset_color}\n";
    } elsif(length($text // '')){
        print "${colors::blue_color3}heard:${colors::reset_color} ".to_text($text)."\n";
    } else {
        print "${colors::cyan_color}[nothing heard]${colors::reset_color}\n";
    }
    return;
}

sub voice_heard {
    my $t = join(' ', grep {length} @HEARD_COMMITTED, @HEARD_PROVISIONAL);
    $t =~ s/\s+/ /g;
    $t =~ s/\A //;
    $t =~ s/ \z//;
    return tui::glyph('ellipsis') unless length $t;
    # the newest words: what is left of the footer line after the meter
    my $max = ($TUI->width() // 80) - 30;
    $max = 20 if $max < 20;
    return length($t) > $max ? tui::glyph('ellipsis').substr($t, -$max) : $t;
}

sub heard_norm {
    my ($t) = @_;
    $t = lc($t // '');
    $t =~ s/[^\w]+//g;
    return $t;
}

# LocalAgreement over the segments of two passes on the same audio: the
# segments both passes give the same way are final. The last segment never is
# (it is cut off where the audio ends). Without agreement, a buffer of more
# than 25 seconds is committed up to its last segment. Returns how many
# segments are final, and the seconds of audio they cover.
sub heard_agree {
    my ($segs, $prev, $seconds) = @_;
    my $n = @$segs;
    my $c = 0;
    while($c < $n - 1 and $c < @$prev and heard_norm($segs->[$c]{text}) eq heard_norm($prev->[$c]{text})){
        $c++;
    }
    $c = $n - 1 if $c == 0 and $n > 1 and $seconds > 25;
    return ($c, $c ? ($segs->[$c - 1]{end} // 0) : 0);
}

# where the data of a WAV file starts; undef while its header is not there
sub wav_data_start {
    my ($file) = @_;
    open(my $fh, '<:raw', $file) or return;
    my $n = read($fh, my $head, 256) // 0;
    close($fh);
    my $at = index(substr($head, 0, $n), 'data');
    return ($at < 0 or $at + 8 > $n) ? undef : $at + 8;
}

# the audio buffer to the recognizer as verbose JSON; $done gets the segments
# [{text, end}] (end in seconds from the start of the audio), or undef when it
# failed
sub voice_preview_send {
    my ($pcm, $done) = @_;
    my $boundary = 'aicli'.int(rand(1e9)).'x'.int(rand(1e9));
    my $body = multipart_body($boundary, asr_parts(), ['response_format', 'verbose_json'], ['file', wav_of_pcm($pcm), 'voice.wav', 'audio/wav']);
    loop::http(
        method  => 'post',
        url     => ai::asr_file_url(),
        data    => $body,
        timeout => 60,
        headers => ["Content-Type: multipart/form-data; boundary=$boundary", "Accept: application/json", "User-Agent: AI Chat/0.1"],
        on_done => sub {
            my ($r) = @_;
            my $d = eval {$::JSON->decode($r->{body} // '')};
            my $segs;
            if(ref($d) eq 'HASH'){
                if(ref($d->{segments}) eq 'ARRAY'){
                    $segs = [map {+{text => $_->{text} // '', end => $_->{end} // 0}} grep {ref($_) eq 'HASH'} @{$d->{segments}}];
                } elsif(defined $d->{text}){
                    $segs = [{text => $d->{text}, end => length($pcm) / 32000}];
                }
            }
            $done->($segs);
        },
    );
    return;
}

# every three seconds of new audio, the whole audio since the last final words
# goes to the recognizer while the recording is made: one request at a time,
# and audio without sound is not sent
sub voice_preview_start {
    my ($file, $alive) = @_;
    my $rate = 32000; # bytes per second: 16 kHz, 16 bit, mono
    my ($at, $sent_to, $busy, $prev) = (undef, 0, 0, []);
    my $tick;
    $tick = sub {
        if(!$$alive){
            undef $tick; # the closure refers to itself
            return;
        }
        if(!$busy){
            $at //= wav_data_start($file);
            my $size = -s $file // 0;
            if(defined $at){
                $size -= ($size - $at) % 2; # whole samples
                if($size - $sent_to >= 3 * $rate and open(my $fh, '<:raw', $file)){
                    seek($fh, $at, 0);
                    my $n = read($fh, my $pcm, $size - $at) // 0;
                    close($fh);
                    $sent_to = $at + $n;
                    if(pcm_peak($pcm) >= 100){ # about -50 dB: speech this quiet still counts
                        $busy = 1;
                        my $seconds = $n / $rate;
                        log::info("voice preview: pass of $seconds s");
                        voice_preview_send($pcm, sub {
                            my ($segs) = @_;
                            $busy = 0;
                            log::info("voice preview: ".(defined $segs ? scalar(@$segs)." segments" : "no answer"));
                            return unless $segs;
                            my ($c, $trim) = heard_agree($segs, $prev, $seconds);
                            if($c){
                                push @HEARD_COMMITTED, map {$_->{text}} @$segs[0 .. $c - 1];
                                $at += int($trim * $rate / 2) * 2;
                                $prev = [map {+{text => $_->{text}, end => $_->{end} - $trim}} @$segs[$c .. $#$segs]];
                            } else {
                                $prev = $segs;
                            }
                            @HEARD_PROVISIONAL = map {$_->{text}} @$prev;
                        });
                    } elsif($sent_to - $at > 25 * $rate){
                        # silence for long: the buffer starts after it
                        $at = $sent_to;
                        $prev = [];
                        @HEARD_PROVISIONAL = ();
                    }
                }
            }
        }
        loop::timer(0.25, $tick);
    };
    loop::timer(0.25, $tick);
    return;
}

sub voice_start {
    my ($file) = @_;
    my $rec = $::ORIG_ENV{AI_RECORDER} // 'pw-record';
    my $bin = find_program($rec)
        or do { log::error("no recorder: $rec is not installed (AI_RECORDER)"); return };
    unlink $file;
    my $alive = 1;
    my $preview = length(ai::asr_file_url() // '') ? 1 : 0;
    @HEARD_COMMITTED = ();
    @HEARD_PROVISIONAL = ();
    my $job = loop::spawn(sub {
        exec {$bin} ($rec, '--rate', '16000', '--channels', '1', '--format', 's16', $file)
            or die "cannot run $bin: $!\n";
    }, on_done => sub {
        my ($out) = @_;
        $alive = 0;
        $TUI->unset('recording');
        $TUI->unset('heard') if $preview;
        # no file: say why, in the recorder's own words (not for a ctrl-C)
        if(!-s $file and !utils::aborted()){
            my $said = to_text($out // '') =~ s/\s+/ /gr =~ s/^ | $//gr;
            log::error("the recorder $rec wrote no recording".(length($said) ? ": $said" : ""));
        }
        $ai::VOICE_DONE->() if $ai::VOICE_DONE;
    });
    $job->{started} = Time::HiRes::time();
    @VOICE_LEVELS = ();
    $TUI->set('recording', \&voice_meter);
    voice_meter_start($file, \$alive);
    if($preview){
        $TUI->set('heard', \&voice_heard);
        voice_preview_start($file, \$alive);
    }
    return $job;
}

# the recorder gets SIGINT, and is killed when it does not finish after a while
sub voice_stop {
    my ($job) = @_;
    return unless $job and $loop::child{$job->{pid}};
    # a recorder that is only starting does not know SIGINT yet: give it a moment
    my $wait = ($job->{started} // 0) + 0.5 - Time::HiRes::time();
    if($wait > 0){
        loop::timer($wait, sub {voice_stop($job)});
        return;
    }
    kill('INT', -$job->{pid}, $job->{pid});
    loop::timer(3, sub {kill('KILL', -$job->{pid}, $job->{pid}) if $loop::child{$job->{pid}}});
    return;
}

# record $seconds of audio into $file. Returns true when the recording is there.
sub voice_record {
    my ($file, $seconds) = @_;
    my $done = 0;
    local $ai::VOICE_DONE = sub {$done = 1};
    my $job = voice_start($file) or return 0;
    loop::timer($seconds, sub {voice_stop($job) unless $done});
    loop::run(sub {$done or utils::aborted()});
    voice_stop($job) if utils::aborted() and !$done;
    return 0 if utils::aborted();
    return -s $file ? 1 : 0;
}

# push to talk: Enter starts the recording, Enter again stops it. Without a
# terminal (a pipe), or with a number of seconds, it is a timed recording.
# AI_VOICE_MAX seconds at most (60 by default).
sub voice_ptt {
    my ($file) = @_;
    my $max = $::ORIG_ENV{AI_VOICE_MAX} // 60;
    print "${colors::cyan_color}[press Enter to start talking; then Enter sends now, a pause sends it, Esc cancels, ctrl-C ends]${colors::reset_color}\n";
    my ($job, $done, $stage, $cancelled) = (undef, 0, 0, 0); # stage: 0 waiting for the start, 1 recording, 2 over
    my $stop = sub {
        return if $stage == 2;
        $stage = 2;
        loop::unwatch(\*STDIN);
        voice_stop($job) if $job;
    };
    # Esc: the sentence is dropped, nothing is sent
    my $cancel = sub {
        return if $cancelled or $stage == 2;
        $cancelled = 1;
        if($stage == 1){
            $stop->(); # the recorder ends, then $done
        } else {
            $stage = 2;
            loop::unwatch(\*STDIN);
            $done = 1;
        }
    };
    local $ai::VOICE_DONE = sub {$done = 1};
    # a pause after the speech (voice_meter_start) sends it
    local $ai::VOICE_END = sub {$stop->() if $stage == 1};
    loop::watch(\*STDIN, sub {
        my $buf;
        my $n = sysread(STDIN, $buf, 4096);
        if(!$n){ # the input ended: what is recorded is the request, else nothing
            $stage == 1 ? $stop->() : $cancel->();
            return;
        }
        (my $keys = $buf) =~ s/\e\[[0-9;?]*[ -\/]*[@-~]//g; # arrow keys and the like
        for my $key (split //, $keys){
            if($key eq "\n" or $key eq "\r"){
                if($stage == 0){
                    $job = voice_start($file) or do { $stage = 2; loop::unwatch(\*STDIN); $done = 1; return };
                    $stage = 1;
                    print "${colors::cyan_color}[recording: Enter sends now, Esc cancels]${colors::reset_color}\n";
                    loop::timer($max, sub {$stop->() unless $done});
                } elsif($stage == 1){
                    $stop->();
                    return;
                } else {
                    return;
                }
            } elsif($key eq "\e"){
                $cancel->();
                return;
            }
        }
    });
    loop::run(sub {$done or utils::aborted()});
    loop::unwatch(\*STDIN);
    $stop->() unless $stage == 2;
    voice_stop($job) if utils::aborted() and $job and !$done;
    return 0 if utils::aborted();
    return 'cancel' if $cancelled;
    return -s $file ? 1 : 0;
}

# a multipart/form-data body; each part is [name, value, filename, content type]
sub multipart_body {
    my ($boundary, @parts) = @_;
    my $body = '';
    for my $p (@parts){
        my ($name, $value, $filename, $type) = @$p;
        $body .= "--$boundary\r\n";
        $body .= qq{Content-Disposition: form-data; name="$name"} . (defined $filename ? qq{; filename="$filename"} : '') . "\r\n";
        $body .= "Content-Type: $type\r\n" if $type;
        $body .= "\r\n$value\r\n";
    }
    return $body."--$boundary--\r\n";
}

# the speech model when none is chosen: AI_ASR_MODEL, else the model flm serves (the flm service of
# docker-compose.yaml runs it). A chosen model (the page's speech model) is the one asked for.
our $ASR_MODEL = 'whisper-v3:turbo';
sub asr_model {
    my ($chosen) = @_;
    return $chosen if length($chosen // '');
    my $asr = model_setting('asr_model', 'AI_ASR_MODEL');
    return length($asr) ? $asr : $ASR_MODEL;
}

# the language of the speech: a code such as en, nl or de, or auto (no language is sent and the recognizer detects
# it). The default is en: with the language left to the recognizer, English was heard as Icelandic. The page's choice
# for the account ($chosen) comes first, then AI_ASR_LANGUAGE (empty or auto: none), else en.
our $ASR_LANGUAGE = 'en';
sub asr_language {
    my ($chosen) = @_;
    return $chosen if length($chosen // '') and $chosen =~ m/\A(?:[a-z]{2,3}|auto)\z/;
    my $env = $::ORIG_ENV{AI_ASR_LANGUAGE};
    return 'auto' if defined $env and $env eq '';
    return $env if defined $env and $env =~ m/\A(?:[a-z]{2,3}|auto)\z/;
    return $ASR_LANGUAGE;
}

# the fields every recognizer request has: the model, the language (none for auto), and AI_ASR_PROMPT (words
# the recognizer should spell as given, e.g. "Code me, Perl") when it is set. $language: undef for the default
sub asr_parts {
    my ($chosen, $language) = @_;
    my @parts = (['model', asr_model($chosen)]);
    my $lang = asr_language($language);
    push @parts, ['language', $lang] unless $lang eq 'auto';
    push @parts, ['prompt', $::ORIG_ENV{AI_ASR_PROMPT}] if length($::ORIG_ENV{AI_ASR_PROMPT} // '');
    return @parts;
}

# the speech model an account chose on the page, kept in $BASE_DIR/locale/<account>.speech.json; undef for the default
sub speech_file {
    my ($account) = @_;
    my $file = locale_file($account) // return undef;
    $file =~ s/\.json\z/.speech.json/;
    return $file;
}

# the settings kept for an account, the valid ones only: the model (the speech language is in the locale settings)
sub speech_read {
    my ($account) = @_;
    my $file = speech_file($account) // return {};
    my $data = slurp($file) // return {};
    my $in = eval {$::JSON->decode($data)};
    return {} unless ref $in eq 'HASH';
    my %out;
    my $model = $in->{model};
    $out{model} = $model if defined $model and !ref $model and $model =~ m/\A[A-Za-z0-9_.:\/-]{1,120}\z/;
    return \%out;
}

# writes the settings of an account; none left removes the file. Returns (1) or (undef, what is wrong)
sub speech_write {
    my ($account, $data) = @_;
    my $file = speech_file($account) // return (undef, "no account to keep the speech settings for");
    if (!%$data) {
        unlink($file) if -e $file;
        return (1, undef);
    }
    my $dir = "$BASE_DIR/locale";
    if (!-d $dir) { mkdir($dir) or return (undef, "cannot make $dir: $!") }
    eval {spew($file, $::JSON->encode($data)."\n"); 1}
        or return (undef, "cannot keep the speech settings: ".($@ =~ s/\s+\z//r));
    return (1, undef);
}

sub speech_of {
    my ($account) = @_;
    return speech_read($account)->{model};
}

# keeps the speech model of an account; '' takes the choice back (the default). Returns the model kept, or undef
# and what is wrong with it. The caller checks that the model is one the recognizer lists.
sub speech_set {
    my ($account, $model) = @_;
    speech_file($account) // return (undef, "no account to keep the speech model for");
    $model //= '';
    return (undef, "speech model: letters, digits and . : / - (up to 120)")
        if length $model and $model !~ m/\A[A-Za-z0-9_.:\/-]{1,120}\z/;
    my $data = speech_read($account);
    if (length $model) { $data->{model} = $model } else { delete $data->{model} }
    my ($ok, $err) = speech_write($account, $data);
    return (undef, $err) unless $ok;
    return ($model, undef);
}

# The recognizer of the file route: a recording as a whole file (/voice, the transcribe tool, the preview of a recording, the
# mic's speech models). AI_ASR_FILE_URL when it is set (FastFlowLM, say), else AI_ASR_URL, which the live streams use too.
# undef when neither is set. The live routes (the stream base, /voice/live) use AI_ASR_URL only.
sub asr_file_url {
    my $url = $::ORIG_ENV{AI_ASR_FILE_URL};
    $url = $::ORIG_ENV{AI_ASR_URL} unless length($url // '');
    return length($url // '') ? $url : undef;
}

# the text of a recording, from the speech recognizer; undef when it failed. $chosen: the model the page
# chose (undef: the default, see asr_model); $lang: the language the page chose (undef: the default, see asr_language)
sub transcribe {
    my ($file, $chosen, $lang) = @_;
    my $url = asr_file_url()
        or do { log::error("no speech recognizer set: AI_ASR_FILE_URL or AI_ASR_URL (e.g. http://localhost:52625/v1/audio/transcriptions)"); return };
    open(my $fh, '<:raw', $file) or do { log::error("cannot read $file: $!"); return };
    my $wav = do { local $/; <$fh> };
    close($fh);
    my $boundary = 'aicli'.int(rand(1e9)).'x'.int(rand(1e9));
    my $body = multipart_body($boundary, asr_parts($chosen, $lang), ['response_format', 'json'], ['file', $wav, 'voice.wav', 'audio/wav']);
    my $resp = '';
    utils::http('post', $url, $body, undef, sub {
        my ($ch, $raw) = @_;
        $raw //= $ch;
        $resp .= $raw;
        return length($raw);
    }, [
        "Content-Type: multipart/form-data; boundary=$boundary",
        "Accept: application/json",
        "User-Agent: AI Chat/0.1",
    ]);
    if(utils::aborted()){
        return;
    }
    # say why when the recognizer did not answer (no connection, a timeout, an
    # HTTP error): the reason is the one thing the user needs to see
    if(defined $utils::http_error){
        log::error("${colors::red_color}speech recognizer endpoint $url is not reachable: $utils::http_error".$colors::reset_color);
        return;
    }
    if($utils::http_code >= 300){
        log::error("${colors::red_color}speech recognizer at $url answered HTTP $utils::http_code: ".(length($resp) ? ($resp =~ s/\s+/ /gr) : 'nothing').$colors::reset_color);
        return;
    }
    my $d = eval {$::JSON->decode($resp)};
    if(ref($d) ne 'HASH' or !defined $d->{text}){
        log::error("${colors::red_color}no text from the speech recognizer ($url, HTTP $utils::http_code): ".(length($resp) ? ($resp =~ s/\s+/ /gr) : 'an empty answer').$colors::reset_color);
        return;
    }
    my $text = $d->{text} =~ s/\A\s+|\s+\z//gr;
    return $text;
}

# one utterance: record, transcribe. Returns the text, undef when there is none
# true when a recording has no sound in it: the recognizer makes up a word
# for silence ("you"), so it is not sent. The terminal's file and the page's
# recording (the WAV bytes) are checked the same way.
sub voice_quiet {
    my ($file) = @_;
    my $d = slurp($file) // return 0;
    return wav_quiet($d);
}

# the WAV bytes of a recording with no sound: the loudest sample of the 16-bit
# PCM data must reach at least 100 (about -50 dBFS). Bytes that are not a WAV
# with data count as sound.
sub wav_quiet {
    my ($d) = @_;
    my $at = index($d, 'data');
    return 0 if $at < 0 or length($d) < $at + 8;
    my $pcm = substr($d, $at + 8, unpack('V', substr($d, $at + 4, 4)));
    my $peak = 0;
    for my $sample (unpack('s<*', substr($pcm, 0, length($pcm) - length($pcm) % 2))){
        my $abs = abs($sample);
        $peak = $abs if $abs > $peak;
    }
    return $peak < 100; # about -50 dB
}

# where a recording goes: a directory of this user in the temp dir. The
# recorder is confined by the sandbox to the workspace and the temp dir, the
# session directory is neither. Made 0700; undef (with the reason) when it
# cannot be used.
sub voice_dir {
    my $dir = tmpdir()."/aicli-$<";
    if(!-d $dir){
        mkdir($dir, 0700) or do {
            log::error("cannot make $dir for the recording: $!");
            return;
        };
    }
    my @st = stat($dir);
    if(!@st or $st[4] != $< or ($st[2] & 077)){
        log::error("$dir is not private to this user (owner or mode): not used for the recording");
        return;
    }
    return $dir;
}

our $VOICE_CANCELLED; # set when the last sentence was cancelled

sub voice_once {
    my ($seconds) = @_; # undef: push to talk
    $VOICE_CANCELLED = 0;
    my $dir = voice_dir() or return;
    my $file = "$dir/voice.wav";
    my $got;
    if(defined $seconds){
        print "${colors::cyan_color}[recording $seconds s]${colors::reset_color}\n";
        $got = voice_record($file, $seconds);
    } else {
        $got = voice_ptt($file);
    }
    if(defined $got and $got eq 'cancel'){
        $VOICE_CANCELLED = 1;
        unlink $file;
        print "${colors::cyan_color}[cancelled]${colors::reset_color}\n";
        return;
    }
    my $text;
    if($got and voice_quiet($file)){
        print "${colors::cyan_color}[nothing heard]${colors::reset_color}\n";
    } elsif($got){
        $text = transcribe($file);
    }
    unlink $file; # the speech is not kept on disk
    return unless defined $text and length $text;
    return $text;
}

sub one_shot {
    my ($prompt) = @_;
    $::LOOP  = 1;
    $::ABORT = 0;
    if(!defined $prompt or $prompt !~ m/\S/){
        log::error("no prompt");
        return 1;
    }
    start_status_line();
    local $SIG{INT} = sub {$::ABORT = 1};
    local $BUSY = 1;
    local $ONE_SHOT = 1; # one request and out: no compaction afterwards
    my $ok = eval {
        my $r = chat_completion($prompt);
        # a job the turn started (a picture) ends with this process: it is waited for, and its result gets a turn, which may start
        # the next one. At most AI_JOB_TURNS such turns (see jobs::wake_limit); what still runs after them is waited for all the same
        my $turns = 0;
        while($r and !utils::aborted() and (jobs::running() or jobs::undelivered())){
            loop::run(sub {utils::aborted() or !jobs::running() or jobs::undelivered()});
            last if utils::aborted();
            if($turns++ >= jobs::wake_limit()){
                loop::run(sub {utils::aborted() or !jobs::running()});
                last;
            }
            $r = job_turn();
        }
        $r;
    };
    if($@){
        log::error(${colors::red_color}.($@ =~ s/\s+\z//r).${colors::reset_color});
        return 1;
    }
    return 130 if utils::aborted();
    return $ok ? 0 : 1;
}

# tell readline how much of the screen is its own
sub fit_readline {
    return unless $::T and $TUI->bar();
    my ($rows, $cols) = $TUI->size()
        or return;
    eval {$::T->set_screen_size($rows - $TUI->{footer}, $cols)};
    return;
}

# a queued turn for the results of jobs (the web interface wakes an idle chat with one): it runs only while a result
# waits, since a turn of the user's that came first may have taken it
sub job_turn {
    my $answered = jobs::only_texts(); # OCR texts the user asked for as they are: they are the answer
    return 0 unless jobs::deliver();
    return 1 if $answered;
    return run_turn();
}

sub chat_loop {
    $::LOOP = 1;
    # the web interface (ui.pm) takes the place of the input: no readline, no status line
    my $input_cli_sub = $::UI ? ui::input() : -t STDIN ? input_terminal() : input_stdin();
    start_status_line(bar => (-t STDIN ? 1 : 0)) unless $::UI;
    # Input from a pipe or file: there is no readline to catch the signals.
    # ctrl-C (INT) stops the turn that runs and the next line is read; a
    # second one while that is still stopping, or one while nothing runs,
    # ends the program. TERM always ends it, after the turn was stopped.
    local @SIG{qw(INT TERM)} = (sub {
        my ($sig) = @_;
        if($BUSY and !$::ABORT){
            $::ABORT = 1;
            $::LOOP  = 0 if $sig eq 'TERM';
            return;
        }
        cleanup_chat();
        exit($sig eq 'TERM' ? 143 : 130);
    }) x 2 if !(-t STDIN) or $::UI; # the web interface has no readline either
    while($::LOOP){
        log::info("Waiting for user input...");
        $::ABORT = 0;
        my $chat_request = &{$input_cli_sub}();
        last unless $::LOOP;
        unless(defined $chat_request){
            print "\n" if -t STDIN;
            last;
        }
        # a restart (the web page's button: the input gives it as a hash) makes the failed request again
        my $restart = ref($chat_request) eq 'HASH' && $chat_request->{restart};
        my $job_turn = ref($chat_request) eq 'HASH' && $chat_request->{job_turn};
        my $redo = ref($chat_request) eq 'HASH' && $chat_request->{redo};
        next if !$restart and !$redo and $chat_request =~ m/^\s*$/;
        {
            local $BUSY = 1;
            emit(turn => {state => 'start'});
            eval {($restart ? restart_turn() : $redo ? redo_turn() : $job_turn ? job_turn() : chat_completion($chat_request)); 1}
                or do {
                    my $err = $@ =~ s/\s+\z//r;
                    log::error(${colors::red_color}.$err.${colors::reset_color});
                    emit(failed => {text => $err});
                };
            emit(turn => {state => 'end'});
        }
    }
    return;
}

sub cleanup_chat {
    jobs::end_local();            # the local jobs of this process end with it
    return unless $$ == $MAIN_PID; # never from a forked tool process
    $TUI->close() if $TUI;        # the whole screen scrolls again
    return unless $::T;
    log::info("cleanup terminal");
    $::T->write_history($HISTORY_FILE);
    $::T->clear_message();
    $::T->set_prompt("");
    $::T->redisplay();
    $::T->resize_terminal();
    $::T->free_line_state();
    $::T->cleanup_after_signal();
    $::T = undef;
    return;
}

END {
    ai::cleanup_chat();
    ai::drop_empty_sessions() if $$ == $MAIN_PID;
}

package agent;
# A sub-agent: its own conversation with the model and its own tool loop, for
# one task of the main agent. It is not a process and not a thread: it is a
# state machine whose HTTP request (a curl handle) and tools (forked children)
# live in the event loop, next to those of the other agents, so several of
# them work at the same time. Nothing of it is printed, the status line shows
# what each one does, the final answer goes back to the main agent.

use strict; use warnings;

our $SEQ = 0;
our %RUNNING; # id => agent
our @QUEUE;   # agents waiting for a free slot (AI_MAX_AGENTS)

sub new {
    my ($class, $task, $allowed, $model) = @_;
    my $self = bless {
        id       => ++$SEQ,
        task     => $task,
        model    => $model, # the model of this sub-agent's requests (its id); undef: the page's setting, else the chat's
        allowed  => $allowed, # the tools it may use: a hash of names, undef for all of them but agent and image
        msgs     => [
            {role => 'system', content => ai::to_text(ai::subagent_prompt())},
            {role => 'user',   content => ai::to_text($task)},
        ],
        turns    => 0,
        tools    => 0,
        attempt  => 0,
        activity => 'queued',
        done     => 0,
        result   => undef,
        error    => undef,
    }, $class;
    return $self;
}

# create an agent for a task and start it, or queue it when enough are running
sub launch {
    my ($task, $tools, $model) = @_;
    # the tools the agent may use: a comma separated list of tool names; none given: all of them (but agent and image)
    my @names = grep {length} map {utils::trim($_)} split /,/, ($tools // '');
    my %allowed = map {($_ => 1)} @names;
    my @bad = grep {!$tools::TOOLS->{$_} or $_ eq 'agent' or $_ eq 'image'} @names;
    if (@bad) {
        my $self = agent->new($task);
        $self->{done} = 1;
        $self->{error} = "no sub-agent can have these tools: ".join(', ', @bad);
        return $self;
    }
    # the model: one the server lists for the chat's provider; none given: the page's setting, else the chat's model
    my $id = length($model // '') ? ai::model_pick($model) : undef;
    if (length($model // '') and !defined $id) {
        my $self = agent->new($task);
        $self->{done} = 1;
        $self->{error} = "$model is not a model the server lists for $ai::AI_PROVIDER";
        return $self;
    }
    my $self = agent->new($task, (@names ? \%allowed : undef), $id);
    $self->{t0} = Time::HiRes::time();
    ai::agent_view("agent $self->{id}", "started: ".($task // "").(defined $id ? " (model $id)" : ""));
    $ai::TUI->set("agent $self->{id}", sub {$self->status()});
    my $max = ai::max_agents();
    if($max and keys(%RUNNING) >= $max){
        push @QUEUE, $self;
    } else {
        $self->start();
    }
    return $self;
}

# drive the event loop until these agents are done
sub wait {
    my (@agents) = @_;
    loop::run(sub {!grep {!$_->{done}} @agents});
    return;
}

sub status {
    my ($self) = @_;
    my $t = $self->{tokens} // 0;
    return "agent $self->{id}: $self->{activity}"
        .($self->{turns} ? ", turn $self->{turns}" : "")
        .($t >= 10_000 ? sprintf(", %dk tok", $t / 1000) : $t >= 1000 ? sprintf(", %.1fk tok", $t / 1000) : $t ? ", $t tok" : "");
}

sub start {
    my ($self) = @_;
    $RUNNING{$self->{id}} = $self;
    $self->save();
    $self->request();
    return;
}

sub request {
    my ($self) = @_;
    return $self->finish(undef, "interrupted") if utils::aborted();
    my $budget = $::ORIG_ENV{AI_TOKEN_BUDGET};
    return $self->finish(undef, "token budget used up (AI_TOKEN_BUDGET)")
        if $budget and (ai::load_usage()->{total_tokens} // 0) >= $budget;
    $self->compact();
    my $json = do {
        local $ai::SESSION_MODEL = $self->{model} // (ai::model_setting('agent_model') || $ai::SESSION_MODEL); # the call's model, else the setting, else the chat's of this moment
        local $ai::IN_AGENT = 1; # no agent tool for an agent
        local $ai::AGENT_TOOLS = $self->{allowed}; # the tools this agent was given (undef: all of them)
        local $ai::THINKING_OVERRIDE = $self->{nudged} || delete $self->{calm} ? ai::thinking_again() : $ai::THINKING_OVERRIDE;
        ai::build_request($self->{msgs});
    };
    return $self->finish(undef, "no request format for this model (AI_RAW)") unless defined $json;
    $self->{activity} = 'waiting for model';
    my $st = ai::new_stream(sub {
        my ($kind) = @_;
        $self->{activity} = $kind eq 'think' ? 'thinking' : 'answering';
    });
    my $stamp = ai::request_stamp($json);
    log::notice("REQUEST $stamp attempt ".(($self->{attempt} // 0) + 1)." sub-agent to ".($ai::AI_URL // ''));
    my $info = {t_start => Time::HiRes::time(), streamed => 0, ref => $stamp};
    loop::http(
        method  => 'post',
        url     => $ai::AI_URL,
        data    => $json,
        api_key => $ai::api_key,
        on_data => sub {
            my ($ch, $raw) = @_;
            $raw //= $ch; # WWW::Curl::Easy: <data>, <user_ref>, Net::Curl::Easy: <handle>, <data>
            $info->{t_first} //= Time::HiRes::time();
            $info->{streamed} += length($raw); # what the server sent, for a reply with nothing in it
            &{$st->{feed}}($raw);
            return length($raw);
        },
        on_done => sub {
            my ($req) = @_;
            &{$st->{finish}}();
            $info->{t_end} = Time::HiRes::time();
            $info->{usage} = $st->{usage};
            my ($err, $c) = ai::completion_result($st, defined $req->{error}, $req->{error}, $req->{code}, $req->{headers});
            log::notice(sprintf("REQUEST %s sub-agent: %s, %.1fs", $stamp, ($err ? "error: $err" : 'ok'),
                Time::HiRes::time() - $info->{t_start}));
            $info->{$_} = $c->{$_} for keys %$c;
            $info->{tool_calls} = ai::stream_tool_calls($st);
            $info->{finish} = $st->{finish_reason}; # why the model stopped, for a reply with nothing in it
            $info->{finish_detail} = $st->{finish_detail}; # the loop guard's word, see repetition_of
            $self->response($st->{content}, $err, $info);
        },
    );
    return;
}

sub response {
    my ($self, $resp, $err, $info) = @_;
    if(!defined $err or length($resp)){
        my ($in, $out) = ai::record_usage($self->{msgs}, $resp, $info);
        $self->{tokens} += $in + $out;
    }
    my $answer = ai::strip_thinking($resp) =~ s/\A\s+//r;
    # a reply the server ended as a loop: one copy of the repeats is kept, its calls do not run and nothing is asked again, but for a
    # loop that began in the thinking: once more, with thinking off (as run_turn)
    if (!defined $err and my $loop = ai::repetition_of($info)) {
        if ($loop->{after_reasoning} and !$self->{calmed}++ and !utils::aborted() and defined ai::thinking_again()) {
            log::error("sub-agent: the model got stuck in its thinking: asked again with thinking off");
            $self->{calm} = 1;
            return $self->request();
        }
        my ($kept) = ai::trim_repetition($answer, $loop->{period});
        log::error("sub-agent: the model repeated itself ($loop->{period} characters, kind ".($loop->{kind} // '?')."): the repeats are left out");
        return $self->finish($kept, "the model was repeating itself");
    }
    if(defined $err){
        return $self->finish(undef, "interrupted") if utils::aborted();
        # too long for the model: make room, once, and ask again
        return $self->request()
            if $info->{context} and !length($answer) and !$self->{context_retry}++ and $self->compact(1);
        my $retries = $::ORIG_ENV{AI_RETRIES} // 4;
        if(!length($answer) and $info->{retryable} and $self->{attempt} < $retries){
            my $wait = ai::retry_delay(++$self->{attempt}, $info->{wait});
            if($wait <= ($::ORIG_ENV{AI_RETRY_MAX_WAIT} // 120)){
                $self->{activity} = "retry $self->{attempt} of $retries";
                loop::timer($wait, sub {$_[0] ? $self->finish(undef, "interrupted") : $self->request()});
                return;
            }
        }
        return $self->finish(length($answer) ? $answer : undef, $err);
    }
    $self->{attempt} = 0;
    my $native = $info->{tool_calls} // []; # the calls the server made
    if (!length($answer) and !@$native) {
        # nothing came back: the model is asked once more, plainly, before it is an error
        if (!$self->{nudged}++) {
            push @{$self->{msgs}}, {role => 'user', content => 'Reply now with your final answer as plain text, without a tool call.'};
            return $self->request();
        }
        return $self->finish(undef, "the model gave no answer (finish reason: ".($info->{finish} // 'none')
            .", reasoning ".length($info->{reasoning} // '')." characters, ".($info->{streamed} // 0)." bytes streamed)");
    }
    $self->{nudged} = 0;
    my %m = (role => 'assistant', content => $answer);
    $m{tool_calls} = [map {+{id => $_->{id}, type => 'function',
        function => {name => $_->{name}, arguments => $_->{arguments}}}} @$native]
        if @$native;
    push @{$self->{msgs}}, \%m;
    $self->save();
    my @calls = @$native ? map {ai::native_call($_)} @$native : ai::parse_tool_calls(ai::to_bytes($answer));
    return $self->finish($answer) unless @calls;
    my $max_turns = $::ORIG_ENV{AI_AGENT_MAX_TURNS} // 20;
    return $self->finish($answer, "stopped after $max_turns tool turns (AI_AGENT_MAX_TURNS)")
        if $max_turns and ++$self->{turns} >= $max_turns;
    $self->{queue} = \@calls;
    $self->next_tool();
    return;
}

# Keep the conversation of the agent within the context window: when it is
# over the threshold (or $force), the output of its older tool calls is cut,
# and if that is not enough its oldest steps are dropped. The system prompt
# and the task always stay, so do the last two messages. No summary is asked
# for: an agent has one task and that is still there.
# Returns true when something was removed.
sub compact {
    my ($self, $force) = @_;
    my @m = @{$self->{msgs}};
    return 0 if @m <= 4;
    my $limit  = ai::context_limit();
    my $before = ai::estimate_tokens(@m);
    return 0 unless $force or ($limit and $before > $limit * ($::ORIG_ENV{AI_CONTEXT_THRESHOLD} // 0.8));
    my $target = int(($limit || $before) * 0.5);
    my @head = @m[0, 1];
    my @last = @m[-2, -1];
    my ($pruned, @mid) = ai::prune_tool_results(@m[2 .. $#m - 2]);
    my $dropped = 0;
    while(@mid and ai::estimate_tokens(@head, @mid, @last) > $target){
        shift @mid;
        $dropped++;
    }
    # what is kept starts with something the agent said
    while(@mid and ($mid[0]{role} // '') ne 'assistant'){
        shift @mid;
        $dropped++;
    }
    return 0 unless $pruned or $dropped;
    my @note = $dropped
        ? ({role => 'user', content => "[$dropped earlier steps of your work on this task were removed to save context. Go on from what follows.]"})
        : ();
    $self->{msgs} = [@head, @note, @mid, @last];
    $self->{compacted}++;
    log::info("agent $self->{id}: context ~$before -> ~".ai::estimate_tokens(@{$self->{msgs}})." tokens");
    return 1;
}

# run the tool calls of the last answer one after the other, then ask again
sub next_tool {
    my ($self) = @_;
    while(my $c = shift @{$self->{queue}}){
        my $t0; # set when the call runs: its time is kept then
        my $got = sub {
            my ($result, $err) = @_;
            ai::tool_stat($c->{k}, Time::HiRes::time() - $t0, $err) if defined $t0;
            # a call of the server is answered with a tool message, as its API wants
            push @{$self->{msgs}}, $c->{id}
                ? {role => 'tool', tool_call_id => $c->{id}, content => ai::to_text($err // $result // '')}
                : {role => 'user', content => ai::to_text(ai::tool_response($c->{tool}, $result, $err))};
            $self->save();
        };
        if(utils::aborted()){
            &{$got}("", "[ERROR] not executed, interrupted by user");
            next;
        }
        if(!$c->{args}){
            &{$got}("", ai::malformed_error($c));
            next;
        }
        if($self->{allowed} and !$self->{allowed}{$c->{k}}){
            &{$got}("", "[ERROR] this sub-agent has no $c->{k} tool (its tools: ".join(', ', sort keys %{$self->{allowed}}).")");
            next;
        }
        $self->{activity} = $c->{k};
        $self->{tools}++;
        ai::agent_view("agent $self->{id}", ai::tool_summary($c));
        # in-process tools answer at once, forked ones later from the loop
        my ($in_call, $answered) = (1, 0);
        $t0 = Time::HiRes::time();
        ai::execute_tool_async($c->{k}, $c->{tool}, $c->{args}, sub {
            &{$got}(@_);
            return $answered = 1 if $in_call;
            $self->next_tool();
        });
        $in_call = 0;
        return unless $answered;
    }
    $self->request();
    return;
}

# What the agent did, for whoever wants to know: sessions/<name>/agents/<n>.chat,
# rewritten after every message, so a stuck agent can still be read.
sub save {
    my ($self) = @_;
    eval {
        my $dir = "$ai::AI_SESSION_DIR/agents";
        -d $dir or mkdir $dir or die "$dir: $!\n";
        ai::spew(sprintf("%s/%d-%03d.chat", $dir, $^T, $self->{id}),
            join('', map {$::JSON->encode($_)."\n"} @{$self->{msgs}}));
        1;
    } or log::info("agent transcript not saved: $@");
    return;
}

sub finish {
    my ($self, $result, $err) = @_;
    return if $self->{done};
    @{$self}{qw(done result error activity)} = (1, $result, $err, 'done');
    $self->{t1} = Time::HiRes::time();
    delete $RUNNING{$self->{id}};
    $ai::TUI->unset("agent $self->{id}");
    $self->save();
    # the next one in line
    while(@QUEUE){
        my $next = shift @QUEUE;
        if(utils::aborted()){
            $next->finish(undef, "interrupted");
            next;
        }
        $next->start();
        last;
    }
    return;
}

package model;

use strict; use warnings;

sub transform {
    my (@jstr) = @_;
    my $model = $SESSION_MODEL || $::ORIG_ENV{AI_MODEL};
    my %r = (
        n_predict    => $::ORIG_ENV{AI_TOKENS}      // ai::default_tokens(),
        temperature  => $::ORIG_ENV{AI_TEMPERATURE} // 0.6,
        stream       => $Types::Serialiser::true,
        model        => $model,
    );
    if($model =~ m/qwen/i){
        my $s_t = "<|im_start|>";
        my $e_t = "<|im_end|>";
        my $msg = join("", map {"${s_t}$_->{role}\n$_->{content}${e_t}\n"} @jstr);
        $msg   .= "${s_t}assistant";
        return {%r, prompt => $msg, stop => [$e_t]};
    }
    return;
}

package model::qwen;

package provider;

use strict; use warnings;

*raw = *model::transform;

# request headers for the API when they are not the usual ones (undef: use
# the default, Authorization with the key)
sub headers {
    return;
}

sub req {
    my (@jstr) = @_;
    my $model = $SESSION_MODEL || $::ORIG_ENV{AI_MODEL};
    my $req = {
        ($model ? (model => $model):()),
        max_tokens   => $::ORIG_ENV{AI_TOKENS}      // ai::default_tokens(),
        temperature  => $::ORIG_ENV{AI_TEMPERATURE} // 0.6,
        top_p        => $::ORIG_ENV{AI_TOP_P}       // 0.95,
        top_k        => $::ORIG_ENV{AI_TOP_K}       // 20,
        min_p        => $::ORIG_ENV{AI_MIN_P}       // 0.0,
        stream       => $Types::Serialiser::true,
        messages     => [map {ai::wire_message($_)} ai::current_translation() ? ai::translation_turns(@jstr) : @jstr],
    };
    # token usage in the last chunk of the stream
    $req->{stream_options} = {include_usage => $Types::Serialiser::true}
        if ($::ORIG_ENV{AI_USAGE} // 1);
    # the tools, natively: the server turns the model's calls into tool_calls
    # (a picture turn has no image or convert tool: the picture is already in the message; a second look or a changed copy only
    # repeats it or makes the model work on a copy. It has ocr when the OCR model reads: that reads text better than the chat model,
    # Tesseract does not)
    $req->{tools} = tools::native_list(exclude => ($ai::IN_AGENT ? ['agent', 'image'] : $ai::TURN_PICTURES ? ['image', 'convert', (tools::picture_ocr() ? () : 'ocr')] : []),
        only => ($ai::IN_AGENT && $ai::AGENT_TOOLS ? [keys %$ai::AGENT_TOOLS] : undef))
        if ai::native_calls() and !$ai::PLAIN_ANSWER and !ai::current_translation(); # (a translation model calls none)
    # the one answer after a check of a running job (chat_completion): text only, the tools are still in the request
    $req->{tool_choice} = 'none' if $ai::ANSWER_ONLY and $req->{tools};
    # the reasoning of the model, when it is set (/thinking, the page's menu, the model's thinking tool, AI_THINKING): a level is
    # the request's reasoning_effort (rocm-inference: a thinking budget of --thinking-low, -medium, -high; 2048, 8192, none)
    if(defined(my $th = ai::thinking_setting())){
        $req->{chat_template_kwargs} = {enable_thinking => $th eq 'off' ? $Types::Serialiser::false : $Types::Serialiser::true};
        $req->{reasoning_budget} = $th + 0 if $th =~ m/^\d+$/;
        $req->{reasoning_effort} = $th if $th =~ m/^(?:low|medium|high)$/;
    } elsif ($AI_PROVIDER eq 'local' or $PROVIDERS{$AI_PROVIDER}{local}) {
        # no setting: a local server thinks as long as it likes, so a cap of 2048 tokens
        $req->{reasoning_budget} = 2048;
    }

    return $req;
}

package provider::openrouter;

use strict; use warnings;
use base qw(provider);

*raw = *provider::raw;

sub req {
    my (@jstr) = @_;
    my $req = provider::req(@jstr);
    # Provider-specific options
    $req->{provider} = {only => [split m/ +/m, $::ORIG_ENV{OPENROUTER_PROVIDER}]}
        if length($::ORIG_ENV{OPENROUTER_PROVIDER})//"";
    # a thinking level: OpenRouter's own reasoning object has it
    $req->{reasoning} = {effort => delete $req->{reasoning_effort}} if defined $req->{reasoning_effort};
    return $req;
}


package provider::nvidia;

use strict; use warnings;
use base qw(provider);

*raw = *provider::raw;

sub req {
    my (@jstr) = @_;
    my $req = provider::req(@jstr);
    # thinking on unless the session or AI_THINKING says otherwise (provider::req)
    $req->{chat_template_kwargs} //= {"enable_thinking" => $Types::Serialiser::true};
    # the answer limit of the API for this model, 16384 (AI_TOKENS overrides)
    $req->{max_tokens} = $::ORIG_ENV{AI_TOKENS} // 16384;
    $req->{model} //= 'nvidia/nemotron-3.5-lightning-30b-a3b';
    return $req;
}

package provider::cerebras;

use strict; use warnings;
use base qw(provider);

*raw = *provider::raw;

sub req {
    my (@jstr) = @_;
    my $req = provider::req(@jstr);
    delete $req->{min_p};
    delete $req->{top_k};
    $req->{model} //= 'gpt-oss-120b';
    return $req;
}

package provider::flm;

use strict; use warnings;
use base qw(provider);

*req = *provider::req;
*raw = *provider::raw;

package provider::lemonade;

use strict; use warnings;
use base qw(provider);

*req = *provider::req;
*raw = *provider::raw;


package provider::openai;

use strict; use warnings;
use base qw(provider);

*raw = *provider::raw;

# the newer models want max_completion_tokens, take no top_k/min_p, and only
# the default temperature and top_p unless AI_TEMPERATURE/AI_TOP_P say otherwise
sub req {
    my (@jstr) = @_;
    my $req = provider::req(@jstr);
    $req->{max_completion_tokens} = delete $req->{max_tokens};
    delete $req->{$_} for qw(top_k min_p chat_template_kwargs reasoning_budget);
    delete $req->{temperature} unless defined $::ORIG_ENV{AI_TEMPERATURE};
    delete $req->{top_p} unless defined $::ORIG_ENV{AI_TOP_P};
    return $req;
}

package provider::anthropic;

use strict; use warnings;
use base qw(provider);

# Messages API: the system prompt is a field of its own, the answer streams as
# content_block_delta events (see ai::new_stream). Its tools are not used:
# the tool calls are written in the text, as with every other provider.
sub headers {
    my ($key) = @_;
    return [
        "Accept: application/json",
        "Content-Type: application/json",
        "User-Agent: AI Chat/0.1",
        "x-api-key: $key",
        "anthropic-version: 2023-06-01",
    ];
}

# the content of a message for this API: its text, or with pictures the content
# blocks, the text first and then each picture
sub message_content {
    my ($m) = @_;
    return $m->{content} unless ref($m->{images}) eq 'ARRAY' and @{$m->{images}};
    return ai::picture_text($m) unless ai::current_vision();
    return [{type => 'text', text => $m->{content}},
        map {+{type => 'image', source => {type => 'base64', media_type => $_->{mime}, data => $_->{data}}}} @{$m->{images}}];
}

sub content_blocks {
    my ($c) = @_;
    return ref($c) ? @$c : ({type => 'text', text => $c});
}

sub req {
    my (@msgs) = @_;
    my (@system, @chat);
    for my $m (@msgs) {
        if($m->{role} eq 'system'){
            push @system, $m->{content};
            next;
        }
        my $c = message_content($m);
        # the API wants alternating roles: consecutive ones are joined
        if(@chat and $chat[-1]{role} eq $m->{role}){
            if(ref($chat[-1]{content}) or ref($c)){
                $chat[-1]{content} = [content_blocks($chat[-1]{content}), content_blocks($c)];
            } else {
                $chat[-1]{content} .= "\n\n".$c;
            }
        } else {
            push @chat, {role => $m->{role}, content => $c};
        }
    }
    my $req = {
        model       => $SESSION_MODEL || $::ORIG_ENV{AI_MODEL} || 'claude-sonnet-5-5',
        max_tokens  => $::ORIG_ENV{AI_TOKENS} // 8192, # required by the API
        temperature => $::ORIG_ENV{AI_TEMPERATURE} // 0.6,
        top_k       => $::ORIG_ENV{AI_TOP_K} // 20,
        stream      => $Types::Serialiser::true,
        messages    => \@chat,
    };
    $req->{system} = join("\n\n", @system) if @system;
    return $req;
}

# no raw completion for this API: build_request() gives its error
sub raw {
    return;
}

package provider::local;

use strict; use warnings;
use base qw(provider);

*raw = *provider::raw;

# the sampling values the user did not set are only fallbacks here: the model's own value (its file) wins when it has one.
# A value the user set (its environment variable) is always sent as it is, so nothing is sent for it.
our %SAMPLING_ENV = (temperature => 'AI_TEMPERATURE', top_k => 'AI_TOP_K', top_p => 'AI_TOP_P', min_p => 'AI_MIN_P');

sub req {
    my $req = provider::req(@_);
    my @fallback = grep {!defined $::ORIG_ENV{$SAMPLING_ENV{$_}}} qw(temperature top_k top_p min_p);
    $req->{sampling_fallback} = \@fallback if @fallback;
    return $req;
}


package prompt;

package prompt::default;

BEGIN {
    no warnings 'once';
    #*prompt::default::prompt = *{prompt::coder::prompt};
}

package prompt::coder;

sub prompt {
    my (%o) = @_;
    my %exclude = map {($_ => 1)} @{$o{exclude} // []};
    my $list = "\n\n**TOOLS**\n\n";
    $list .= "You can run tools. To call a tool, write its block exactly as shown below, starting at the\n";
    $list .= "beginning of a line and outside of your thinking. You may call several tools in one answer,\n";
    $list .= "they run in order. Then stop: the results are sent to you in the next message.\n";
    $list .= "\n\nTOOLS SYNTAX, for tool 'TOOL':\n\n";
    $list .= "```\n///TOOL_{HEX}+{T1}+{T2}\n{{path}}\n{T1}[<size of substituted {{path}}>]\n{{content}}\n{T2}[<size of substituted {{content}}>]\nTOOL_{HEX}\n```\nWhere {{path}}, {{content}} is substituted by the LLM\n";
    $list .= "TOOL results: [<TOOL_{HEX}> RESULT_d170\n{{result}}\nRESULT_d170]\n";
    $list .= "TOOL errors: [<TOOL_{HEX}> ERROR_9a78\n{{error}}\nERROR_9a78]\n";
    $list .= "\n\nLIST OF TOOLS:\n\n";
    $list .= join("\n\n", map {
        "name: $_\n".
        "tool: ```\n$tools::TOOLS->{$_}{syntax}\n```\n".
        "description: $tools::TOOLS->{$_}{description}\n".
        "properties:\n"._kv_print($tools::TOOLS->{$_}{properties}, 1).
        ($tools::TOOLS->{$_}{example} ? "example: ```\n$tools::TOOLS->{$_}{example}```\n" : "")
    } grep {!$exclude{$_} and tools::available($_)} sort keys %{$tools::TOOLS});
    $list .= "\n";
    log::info("TOOLS SECTION>>$list<<");
    return $list;
}

sub _kv_print {
    my ($h, $i) = @_;
    $i //= 0;
    my $s = "";
    foreach my $k (sort keys %{$h//{}}){
        if(ref($h->{$k}) eq 'HASH'){
            $s .= (" "x$i)."$k:\n"._kv_print($h->{$k}, $i+1);
        } elsif(ref($h->{$k}) eq 'ARRAY'){
            # a list (a property's enum: the values it takes), not ARRAY(0x...)
            $s .= (" "x$i)."$k: ".join(', ', @{$h->{$k}})."\n";
        } else {
            $s .= (" "x$i)."$k: $h->{$k}\n";
        }
    }
    return $s;
}

#------------------------------------------------------------------------------
# Jobs. A slow tool (an image, a sound, a 3D model, a conversion: the tools flagged job) runs as a job of the event loop: its call
# answers the job's id at once, and the chat goes on. The job's result comes into the chat when it is done, as a user message
# ("[job J1 (generate_image): done]" and the tool's text): between two requests of the turn that runs (so an answer that is being
# written takes it when it is over), or, when the chat is idle, as a turn of its own (the web interface queues it: $jobs::WAKE).
# Jobs run in parallel (AI_MAX_JOBS, 8 by default). A local job ends with the process: its child is killed; an HTTP job's transfer
# is stopped (its connection is closed). A remote one (a 3D model: its service has it) is cancelled in the service when the chat
# ends (end_local); a stop of the turn does not end it.
package jobs;

our %JOB;     # id => {id, tool, input (the arguments by name), state (running, done, failed, cancelled), text, started, ended,
              #        progress, file, delivered; and in a process: finish, cancel, child, wake, remote, args, pid}
our @DELIVER; # the ids of the jobs that ended and whose result is not in the chat yet
our $SEQ = 0;
our $WAKE;    # set by the web interface's worker: queues a turn for an idle chat
our $WAKES = 0; # the wakes of an idle chat since the user last wrote (see wake_limit)
our $FILE;    # the session's job history: the file "jobs" in its directory (see load)
our $SHOWN = 100; # the archived jobs the page's list shows (the newest first)

# A result wakes an idle chat at most AI_JOB_TURNS times in a row without a message of the user: a model that answers each
# result with another job would otherwise go on without end. The result still goes into the chat (the user's next message
# brings it in). 0: an idle chat is never woken for a job.
sub wake_limit {
    my $n = $::ORIG_ENV{AI_JOB_TURNS};
    return defined $n && $n =~ m/\A\d+\z/ ? 0 + $n : 3;
}

# the user wrote: the wakes start again
sub user_wrote { $WAKES = 0; return }

sub running { return scalar grep {$JOB{$_}{state} eq 'running'} keys %JOB }

# The job history of a session is kept in its directory, the file "jobs" (one JSON record per line), so that it is there after aicli
# restarts. A job is archived when it has ended (done, failed, or cancelled); a job that was running when its process ended is
# cancelled by load. A revert takes its exchange's jobs out (drop), and the file goes with them. AI_JOB_HISTORY archived jobs are
# kept at most (200 by default): the oldest go.
sub history_size {
    my $n = $::ORIG_ENV{AI_JOB_HISTORY};
    return defined $n && $n =~ m/\A\d+\z/ ? 0 + $n : 200;
}

# the session's history replaces the jobs of this process (ai::use_session): its records, and the results that ended and are not
# in the chat yet (they come into it with the next message, as they would have)
sub load {
    my ($dir) = @_;
    %JOB = (); @DELIVER = (); $SEQ = 0;
    $FILE = defined $dir ? "$dir/jobs" : undef;
    return unless defined $FILE and -f $FILE;
    my $stamp = (stat $FILE)[9] // time;
    my $changed = 0;
    open(my $fh, '<', $FILE) or return;
    while (defined(my $line = <$fh>)) {
        my $r = eval {$::JSON->decode($line)};
        next unless ref $r eq 'HASH' and ($r->{id} // '') =~ m/\AJ\d+\z/ and ($r->{state} // '') =~ m/\A(?:running|done|failed|cancelled)\z/;
        if ($r->{state} eq 'running') {
            # the process that ran it is gone: the job is stopped (a 3D model may still be in its service, see end_local)
            $r->{state} = 'cancelled';
            $r->{ended} //= $stamp;
            $r->{text} = "the chat ended while the job ran (aicli stopped or restarted): it is not run again"
                .(($r->{tool} // '') eq 'generate_3d' ? ", and a 3D model may still be in its service" : "");
            delete $r->{progress};
            $changed = 1;
        }
        $JOB{$r->{id}} = $r;
        $SEQ = _seq($r->{id}) if _seq($r->{id}) > $SEQ;
    }
    close $fh;
    push @DELIVER, grep {!$JOB{$_}{delivered} and $JOB{$_}{state} =~ m/\A(?:done|failed)\z/}
        sort {_seq($a) <=> _seq($b)} keys %JOB;
    save() if $changed;
    return;
}

# the history written: after each change (a file that can not be written is said, and the chat goes on). The archived jobs
# beyond AI_JOB_HISTORY go first. A directory that is not there (a session not made yet) keeps none.
sub save {
    return unless defined $FILE;
    (my $dir = $FILE) =~ s{/[^/]+\z}{};
    return unless -d $dir;
    my @ids = sort {_seq($a) <=> _seq($b)} keys %JOB;
    my @old = grep {$JOB{$_}{state} ne 'running'} @ids;
    my $keep = history_size();
    if (@old > $keep) {
        my %gone = map {($_ => 1)} splice(@old, 0, @old - $keep);
        delete @JOB{keys %gone};
        @DELIVER = grep {!$gone{$_}} @DELIVER;
        @ids = grep {!$gone{$_}} @ids;
    }
    my $text = join('', map {$::JSON->encode(_record($JOB{$_}))."\n"} @ids);
    eval {ai::spew($FILE, $text); 1} or log::error("the job history is not saved: ".(($@ // '') =~ s/\s+\z//r));
    return;
}

# the files of the jobs in a session's history, by job id, read from its file (the page's history needs them, and the page's
# process does not run the jobs): {id => [files]} for the jobs that wrote any
sub files_in {
    my ($dir) = @_;
    my %file;
    open(my $fh, '<', "$dir/jobs") or return \%file;
    while (defined(my $line = <$fh>)) {
        my $r = eval {$::JSON->decode($line)};
        next unless ref $r eq 'HASH' and defined $r->{id};
        my @f = files_of($r);
        $file{$r->{id}} = \@f if @f;
    }
    close $fh;
    return \%file;
}

# the files of a job's record: its `files`, else its `file` (a record kept before a job had more than one)
sub files_of {
    my ($r) = @_;
    return grep {defined and length} @{$r->{files}} if ref $r->{files} eq 'ARRAY' and @{$r->{files}};
    return defined $r->{file} ? ($r->{file}) : ();
}

# the fields of a record that the history keeps (not the process's: the callbacks, the child, the pid)
sub _record {
    my ($r) = @_;
    my %rec = map {($_ => $r->{$_})} grep {defined $r->{$_}} qw(id tool input state started ended text progress file files delivered);
    $rec{text} = ai::to_text(substr($rec{text}, 0, 65536)) if defined $rec{text};
    $rec{progress} = ai::to_text($rec{progress}) if defined $rec{progress};
    return \%rec;
}

# the arguments of a call by the names the tool has (what the detail shows as the input); a long value is cut
sub _input {
    my ($tool, $args) = @_;
    my %in;
    my @names = tools::arg_names($tools::TOOLS->{$tool} // {});
    for my $i (0 .. $#names) {
        my $v = $args->[$i];
        next unless defined $v and length $v;
        $in{$names[$i]} = ai::to_text(length($v) > 4000 ? substr($v, 0, 4000)."..." : $v);
    }
    return \%in;
}

# the jobs in progress, and the results not yet delivered: the web master keeps an idle worker that has any. The list is
# what the page's status shows (see view), with the time it was made: the page counts the seconds of a running job itself.
# The history is written here too: every change of a job goes through this.
sub _changed {
    save();
    ai::emit(jobs => {pending => running() + scalar(@DELIVER), list => view(), now => Time::HiRes::time()});
    return;
}

# the page's copy of the jobs is sent when a process starts with its session (its history is there from the start)
sub announce { _changed(); return }

# the jobs as the page lists them: the running ones (the oldest first), then the archived ones (the newest first, $SHOWN at most).
# Each: its id, tool, state, when it started and ended, its progress while it runs, its file, and the first line of its text
# (a failure's reason, or a result's name). The whole record comes with detail, when the page opens the job.
sub view {
    my @run = sort {_seq($a) <=> _seq($b)} grep {$JOB{$_}{state} eq 'running'} keys %JOB;
    my @old = sort {_seq($b) <=> _seq($a)} grep {$JOB{$_}{state} ne 'running'} keys %JOB;
    splice(@old, $SHOWN) if @old > $SHOWN;
    return [map {_summary($_)} @run, @old];
}

# said while an OCR job runs: a model that is told only to end its answer makes up a text (gemma 4 did)
our $OCR_WAIT = ". You do not have the text of the picture yet: do not guess it, say only that it is being read";
sub _summary {
    my ($id) = @_;
    my $r = $JOB{$id};
    # the page gets characters: the record keeps the bytes (ai::to_bytes), and the page's JSON encodes them once more
    my ($note) = split /\n/, ai::to_text($r->{text} // ''), 2;
    my @files = map {ai::to_text($_)} files_of($r);
    return {id => $r->{id}, tool => $r->{tool}, state => $r->{state}, started => $r->{started}, ended => $r->{ended},
        note => substr($note // '', 0, 200),
        ($r->{state} eq 'running' && defined $r->{progress} ? (progress => ai::to_text($r->{progress})) : ()),
        ($r->{state} eq 'running' && defined $r->{percent} ? (percent => 0 + $r->{percent}) : ()),
        (defined $r->{file} ? (file => ai::to_text($r->{file})) : ()), (@files > 1 ? (files => \@files) : ())};
}

# a job whole, for the page's detail: its input (the arguments by name), its text (the result, or the failure's reason: 64 KB at
# most), its times and its seconds, its file and the file's size, and all its files with their sizes (`files`), and the seed a generator used
sub detail {
    my ($id) = @_;
    my $r = $JOB{$id} or die "no job $id\n";
    my $end = $r->{ended} // Time::HiRes::time();
    my $file = $r->{file};
    my $size_of = sub { my ($f) = @_; (defined $f and defined $WORKSPACE and -f "$WORKSPACE/$f") ? -s "$WORKSPACE/$f" : undef };
    my $size = $size_of->($file);
    my @files = map {my $s = $size_of->($_); +{path => ai::to_text($_), (defined $s ? (size => $s) : ())}} files_of($r);
    # the page gets characters (see _summary): the text is decoded before it is cut, so a cut never lands inside a character
    return {id => $r->{id}, tool => $r->{tool}, state => $r->{state}, started => $r->{started}, ended => $r->{ended},
        seconds => 0 + sprintf('%.1f', $end - $r->{started}), input => $r->{input} // {},
        text => substr(ai::to_text($r->{text} // ''), 0, 65536),
        ($r->{state} eq 'running' && defined $r->{progress} ? (progress => ai::to_text($r->{progress})) : ()),
        ($r->{state} eq 'running' && defined $r->{percent} ? (percent => 0 + $r->{percent}) : ()),
        (defined $file ? (file => ai::to_text($file)) : ()), (defined $size ? (file_size => $size) : ()), (@files ? (files => \@files) : ()),
        _seed_of($r)};
}

# the seed a finished picture, sound, speech or 3D job used, as its result line names it ("wrote NAME: ..., seed N, ..."): (seed => N),
# or nothing. A string: the page's numbers are exact to 2**53 only
sub _seed_of {
    my ($r) = @_;
    return () unless $r->{state} eq 'done' and ($r->{tool} // '') =~ m/\A(?:generate_image|generate_audio|generate_3d|speech)\z/;
    return ($r->{text} // '') =~ m/\Awrote [^\n]*?: [^\n]*?(?<!expand )\bseed (\d+)/ ? (seed => "$1") : ();
}

# A job the tool started (its tools::job, see tools::_http and tools::_run): its record, at once
sub start {
    my ($tool, $job, %o) = @_;
    my $max = $::ORIG_ENV{AI_MAX_JOBS} // 8;
    die "too many jobs running ($max at most, AI_MAX_JOBS): wait for one, or cancel one (the job tool)\n" if running() >= $max;
    my $id = 'J'.(++$SEQ);
    my $rec = $JOB{$id} = {id => $id, tool => $tool, input => _input($tool, $o{args} // []), state => 'running',
        started => Time::HiRes::time(), pid => $$, finish => $job->{finish}, cancel => $job->{cancel}, wake => $o{wake} // 1,
        remote => $job->{remote} // 0, args => $o{args} // []};
    # a child's job may read its output as it comes (progress: the tool's sub gives the line to show, or undef)
    my $go = $job->{start} // sub {
        my ($done, $note) = @_;
        my $progress = $job->{progress};
        $rec->{child} = loop::spawn($job->{worker}, timeout => $job->{timeout}, on_done => $done, ($progress ? (on_output => sub {
            my $p = $progress->($_[0]);
            return unless defined $p;
            $p = ai::to_text($p);
            $note->(progress => $p) if $p ne ($rec->{progress} // '');
        }) : ()));
    };
    # a start that dies (no program, no connection) fails the job: it takes no slot of the parallel jobs any more. The start gets a
    # note callback (key, value) for the record: a 3D model's service id and its progress
    my $ok = eval {$go->(sub {_finish($id, @_)}, sub { my ($k, $v) = @_; return unless $JOB{$id}; $JOB{$id}{$k} = $v; _changed() }); 1};
    my $err = $@;
    if (!$ok and $rec->{state} eq 'running') {
        $rec->{state} = 'failed';
        $rec->{text}  = ($err =~ s/ at \S+ line \d+\.?\n?\z//r) =~ s/\s+\z//r;
        $rec->{ended} = Time::HiRes::time();
        delete @$rec{qw(finish cancel child)};
        _changed();
        die $err;
    }
    log::error("job $id: $err") if !$ok; # it ended before the start died: its result is in the chat already
    _changed();
    return $rec;
}

# the job ended: its result is kept for the chat; an idle chat is woken for it, a busy one takes it at its next safe point
sub _finish {
    my ($id, @args) = @_;
    my $rec = $JOB{$id} or return;
    return unless $rec->{state} eq 'running'; # cancelled: its end is nobody's
    my $text = eval {$rec->{finish}->(@args)};
    if ($@) {
        $rec->{state} = 'failed';
        $rec->{text}  = ($@ =~ s/ at \S+ line \d+\.?\n?\z//r) =~ s/\s+\z//r;
    } else {
        $rec->{state} = 'done';
        $rec->{text}  = $text // '';
    }
    $rec->{ended} = Time::HiRes::time();
    delete @$rec{qw(finish cancel child)};
    # an OCR text is a block of its own on the page, at the job's end; a file the job wrote is offered on the page, as a tool's call would offer it
    if ($rec->{state} eq 'done') {
        my $ocr = tools::ocr_block($rec->{tool}, $rec->{text});
        ai::emit(ocr => $ocr) if $ocr;
        my @files = eval {tools::offered_files($rec->{tool}, $rec->{args}, $WORKSPACE, $rec->{text})};
        if (@files) {
            $rec->{file}  = $files[0]; # the first, as a record before more files were kept has it
            $rec->{files} = [@files];
            ai::emit(file => {path => $_, v => tools::file_version($WORKSPACE, $_)}) for @files;
        }
    }
    push @DELIVER, $id;
    _changed();
    if ($rec->{wake} and $WAKE and !$ai::BUSY) {
        if ($WAKES < wake_limit()) { $WAKES++; $WAKE->() }
        elsif ($WAKES == wake_limit()) {
            $WAKES++;
            log::notice("the job results wait for the next message: AI_JOB_TURNS (" . wake_limit() . ") turns came from jobs in a row");
        }
    }
    return;
}

# the results not in the chat yet go into it: a user message each, the job's id and state first. Returns how many.
sub deliver {
    return 0 unless @DELIVER;
    my @msgs = map {
        my $r = $JOB{$_};
        $r->{delivered} = 1;
        my $q = $r->{state} eq 'done' ? _question($r) : '';
        +{role => 'user', content => ai::to_text("[job $r->{id} ($r->{tool}): $r->{state}]\n".($r->{text} // ''))
            .(length $q ? "\n(What the user wants with this text: ".ai::to_text($q)." Do that now.)" : '')}
    } @DELIVER;
    @DELIVER = ();
    ai::append_messages(@msgs);
    _changed();
    return scalar @msgs;
}

sub undelivered { return scalar @DELIVER }

# The results to deliver are all OCR texts whose call had no question (ocr's question: what the user wants besides the text): the
# page shows each text, and that is the answer. The model is not asked: told not to, gemma 4 wrote the whole text out once more.
sub only_texts {
    return 0 unless @DELIVER;
    for my $r (map {$JOB{$_}} @DELIVER) {
        return 0 unless $r and $r->{tool} eq 'ocr' and $r->{state} eq 'done' and tools::ocr_split($r->{text});
        return 0 if length _question($r);
    }
    return 1;
}

# the question of an OCR call: what the user wants besides the text ('' for nothing, also for none, / and the like)
sub _question {
    my ($r) = @_;
    return '' unless ($r->{tool} // '') eq 'ocr';
    my $q = utils::trim($r->{input}{question} // '');
    return $q =~ m/\A(?:none|no|empty|null|n\/a|[^\w]*)\z/i ? '' : $q;
}

# The calls of a turn that are all checks of jobs still running (the job tool, asked for one job, not a cancel) need nothing
# from the model: the result comes into the chat by itself when the job is done (see _finish). The turn ends there, and the
# model is not asked again: it asked again and again, each time a request to the local model, while the picture was made.
# The calls are the records the turn ran (@ai::CALLS_RUN: native or in the text). Call it after the calls ran. An empty
# list, a call that is not a check, a job that is not running: false.
sub watching {
    my ($calls) = @_;
    return 0 unless @{$calls // []};
    for my $c (@$calls) {
        return 0 unless ($c->{k} // '') eq 'job' and ref($c->{args}) eq 'ARRAY';
        my ($id, $action) = map {$_ // ''} @{$c->{args}}[0, 1];
        return 0 if $action eq 'cancel' or !length($id);
        return 0 unless $JOB{$id} and $JOB{$id}{state} eq 'running';
    }
    return 1;
}

# The calls of a turn that all started an OCR read (their results, the messages $r, say so): the turn ends there, without another
# request. The text comes into the chat by itself, and a model that still sees the picture writes out a text of its own meanwhile,
# whatever it is told (gemma 4 did). A call that failed, or another tool beside it: false, the model goes on.
sub reading {
    my ($calls, $r) = @_;
    return 0 unless @{$calls // []};
    return 0 if grep {($_->{k} // '') ne 'ocr'} @$calls;
    my $started = () = join("\n", map {ref($_->{content}) ? '' : $_->{content} // ''} @{$r // []}) =~ m/^job J\d+ started \(ocr\):/mg;
    return $started == @$calls ? 1 : 0;
}

sub cancel {
    my ($id) = @_;
    my $rec = $JOB{$id} or die "no job $id\n";
    return "job $id is $rec->{state}" unless $rec->{state} eq 'running';
    $rec->{state} = 'cancelled';
    $rec->{ended} = Time::HiRes::time();
    $rec->{cancel}->() if $rec->{cancel};
    my $child = $rec->{child};
    kill('KILL', -$child->{pid}, $child->{pid}) if $child and $child->{pid};
    delete @$rec{qw(finish cancel child)};
    _changed();
    return "job $id cancelled";
}

# jobs that are no longer wanted (their exchange was taken out of the chat by a revert): a running one is cancelled, its
# result is not kept for the chat, and its record goes (the page does not show it any more)
sub drop {
    for my $id (grep {defined $JOB{$_}} @_) {
        cancel($id) if $JOB{$id}{state} eq 'running';
        @DELIVER = grep {$_ ne $id} @DELIVER;
        delete $JOB{$id};
    }
    _changed();
    return;
}

# the process ends: its running jobs end with it. A local one is killed (its child) or its transfer is stopped. A remote one (a 3D
# model) is cancelled in its service too: nothing would collect its model, so the service's work is stopped. The cancels are sent
# and waited for, at most 10 seconds.
sub end_local {
    for my $id (grep {$JOB{$_}{state} eq 'running' and $JOB{$_}{pid} == $$} keys %JOB) {
        eval {cancel($id)};
    }
    if (loop::transfers()) {
        my $until = Time::HiRes::time() + 10;
        loop::run(sub { !loop::transfers() or Time::HiRes::time() > $until });
    }
    return;
}

sub _seq { my ($id) = @_; my ($n) = $id =~ m/(\d+)/; return $n // 0 }

# the jobs of the chat for the job tool: the running ones, and the last 20 archived (their state lines, without their texts)
sub listing {
    my @run = sort {_seq($a) <=> _seq($b)} grep {$JOB{$_}{state} eq 'running'} keys %JOB;
    my @old = sort {_seq($b) <=> _seq($a)} grep {$JOB{$_}{state} ne 'running'} keys %JOB;
    splice(@old, 20) if @old > 20;
    my @ids = sort {_seq($a) <=> _seq($b)} (@run, @old);
    return "no jobs in this chat" unless @ids;
    return join("\n", map {_line($_)} @ids);
}

# a job's state line: its tool, state, seconds, and a 3D model's progress while it runs
sub _line {
    my ($id) = @_;
    my $rec = $JOB{$id};
    my $secs = ($rec->{ended} // Time::HiRes::time()) - $rec->{started};
    my $line = sprintf("job %s (%s): %s, %.0f s", $id, $rec->{tool}, $rec->{state}, $secs);
    $line .= ", $rec->{progress}" if $rec->{state} eq 'running' and length($rec->{progress} // ''); # a 3D model: its stage and step; a slice job: its stage
    return $line;
}

sub status {
    my ($id) = @_;
    my $rec = $JOB{$id} or die "no job $id\n";
    my $line = _line($id);
    return "$line\nits result comes into the chat by itself when it is done: end your answer, do not ask again"
            .($rec->{tool} eq 'ocr' ? $OCR_WAIT : '')
        if $rec->{state} eq 'running';
    return $line unless length($rec->{text} // '');
    # the model reads the text here: it is not delivered into the chat a second time
    my $n = @DELIVER;
    @DELIVER = grep {$_ ne $id} @DELIVER;
    if (@DELIVER != $n) { $rec->{delivered} = 1; _changed() }
    return "$line\n$rec->{text}";
}

1;

package tools;

# Define available tools for the AI system prompt
# the helper tool's text; tools::helper_place adds what only this server can do when the chat runs on an agent
our $HELPER_TEXT;
BEGIN { # before the table below, which is built in a BEGIN block too
    $HELPER_TEXT = "have work done on another machine, or in the background, by a helper: a second chat of this project with its own"
    ." history, files and git checkout. This is the tool whenever the user speaks of the agent, a remote or other machine, a machine by"
    ." its name, or a helper by its name (\"let builds rebuild it\"): call it at once, with no look at the machines or files first. It"
    ." finds the machine itself: give machine only when the user named one; the helper's bash, git and file tools work there. Use it too"
    ." when the user wants to go on here while something long runs. The helper does not see this chat: put all it needs in the task"
    ." (repository, branch, commands, what to report). The same name again goes on with the helper that knows the work. The report"
    ." comes into this chat by itself: do not wait or poll. The job tool stops it. Files named in files go along to the helper before"
    ." its turn; the files it makes come back into uploads/ of this project and are named in the report";
}

our $TOOLS;
our $TOOLS_RX;

BEGIN {
    $tools::TOOLS = {
    bash => {
        description => "execute a bash script",
        syntax => "///BASH_7c48+EO_dfd7\n{{code}}\nEO_dfd7[LENGTH({{code}})]\nBASH_7c48",
        properties  => {
            "code" => {type => "string", description => "The bash code to execute"},
        },
        required => ["code"],
        example => <<EOb
///BASH_7c48+EO_dfd7
pwd
ls -la
EO_dfd7[10]
BASH_7c48
EOb
    },
    perl => {
        description => "execute a perl script",
        syntax => "///PERL_d8d2+EO_929b\n{{code}}\nEO_929b[LENGTH({{code}})]\nPERL_d8d2",
        properties  => {
            "code" => {type => "string", description => "The perl code to execute"},
        },
        required => ["code"],
    },
    python => {
        description => "run a Python 3 script for numeric work and statistics, with numpy, scipy (stats: distributions, tests, linregress; optimize: curve_fit, roots, minimize; integrate: solve_ivp, quad; linalg; signal; fft), matplotlib and trimesh (3D meshes: load and save STL, OBJ, PLY, GLB; repair, is_watertight, volume, scale, booleans union/difference/intersection). It runs in the workspace (read data files there, such as CSV with numpy.loadtxt or genfromtxt); print what you want to see. A plot: plt.savefig('NAME.png') in the workspace, never plt.show(); the page shows the pictures it wrote. For plain arithmetic use calc",
        syntax => "///PYTHON_6c3f+EO_e4a8\n{{code}}\nEO_e4a8[LENGTH({{code}})]\nPYTHON_6c3f",
        properties  => {
            "code" => {type => "string", description => "The Python 3 script"},
        },
        required => ["code"],
        # only where python3 is (the dev image has numpy, scipy, matplotlib and trimesh with it)
        available => sub {tools::_program('python3') ? 1 : 0},
    },
    read => {
        description => "read a file contents",
        syntax => "///READ_c5a3+EO_d0f1\n{{path}}\nEO_d0f1[LENGTH({{path}})]\nREAD_c5a3",
        properties  => {
            "path" => {type => "string", description => "The path to the file"},
        },
        required => ["path"],
    },
    write => {
        description => "write or overwrite a file",
        syntax => "///WRITE_edf5+EO_d068+EO_ecde\n{{path}}\nEO_d068[LENGTH({{path}})]\n{{content}}\nEO_ecde[LENGTH({{content}})]\nWRITE_edf5",
        properties  => {
            "path"    => {type => "string", description => "The path to the file"},
            "content" => {type => "string", description => "The raw text content to write"},
        },
        required => ["path", "content"],
        example => <<EOb
///WRITE_edf5+EO_d068+EO_ecde
perl_program.pl
EO_d068[15]
#!/usr/bin/perl
print "Hello, World!\\n";
EO_ecde[39]
WRITE_edf5
EOb
    },
    grep => {
        description => "search file with a pattern using grep unix tool",
        syntax => "///GREP_6629+EO_a575+EO_aada\n{{path}}\nEO_a575[LENGTH({{path}})]\n{{regex}}\nEO_aada[LENGTH({{regex}})]\nGREP_6629",
        properties  => {
            "path"  => {type => "string", description => "The file path or directory to scan"},
            "regex" => {type => "string", description => "The grep pattern"},
        },
        required => ["path", "regex"],
    },
    lines => {
        description => "read a file with line numbers, all of it or a range of lines like 10-40. Use this before 'edit'",
        syntax => "///LINES_7b06+EO_3fd1+EO_88ce\n{{path}}\nEO_3fd1[LENGTH({{path}})]\n{{range}}\nEO_88ce[LENGTH({{range}})]\nLINES_7b06",
        properties  => {
            "path"  => {type => "string", description => "The path to the file"},
            "range" => {type => "string", description => "first-last line number, a single line number, or empty for the whole file"},
        },
        required => ["path", "range"],
    },
    find => {
        description => "find files and directories under a path: the entries whose name matches a Perl regular expression (all of them when empty), with their path, sorted. Symbolic links are listed, never followed. Up to 1000 results",
        syntax => "///FIND_f1e0+EO_b2c4+EO_d8a5\n{{path}}\nEO_b2c4[LENGTH({{path}})]\n{{name}}\nEO_d8a5[LENGTH({{name}})]\nFIND_f1e0",
        properties  => {
            "path" => {type => "string", description => "The directory to search, . for the current one"},
            "name" => {type => "string", description => "A Perl regular expression for the name, such as \\.pm\$ (empty for all)"},
        },
        required => ["path", "name"],
    },
    replace => {
        description => "replace a piece of text in a file. The old text must be in the file exactly once, with the same whitespace: include enough lines to make it unique",
        syntax => "///REPLACE_91c4+EO_5a0e+EO_c2b7+EO_f61d\n{{path}}\nEO_5a0e[LENGTH({{path}})]\n{{old}}\nEO_c2b7[LENGTH({{old}})]\n{{new}}\nEO_f61d[LENGTH({{new}})]\nREPLACE_91c4",
        properties  => {
            "path" => {type => "string", description => "The path to the file"},
            "old"  => {type => "string", description => "The exact text to replace"},
            "new"  => {type => "string", description => "The text to put there, empty to remove the old text"},
        },
        required => ["path", "old", "new"],
        example => <<EOb
///REPLACE_91c4+EO_5a0e+EO_c2b7+EO_f61d
perl_program.pl
EO_5a0e
print "Hello, World!\\n";
EO_c2b7
print "Hello, Perl!\\n";
EO_f61d
REPLACE_91c4
EOb
    },
    edit => {
        description => "edit a file with an ed script. Commands, one per line: Na (append after line N), Ni (insert before line N), N,Mc (change lines N to M), each followed by the new lines and a line with only a dot; N,Md (delete); N,Ms/regex/replacement/g (substitute). An address is a line number, \$ for the last line, or /regex/ for the first matching line. Line numbers are those after the previous commands: edit from the bottom of the file to the top. Nothing is written when a command fails",
        syntax => "///EDIT_b3e1+EO_0c7a+EO_d95f\n{{path}}\nEO_0c7a[LENGTH({{path}})]\n{{script}}\nEO_d95f[LENGTH({{script}})]\nEDIT_b3e1",
        properties  => {
            "path"   => {type => "string", description => "The path to the file"},
            "script" => {type => "string", description => "The ed commands"},
        },
        required => ["path", "script"],
        example => <<EOb
///EDIT_b3e1+EO_0c7a+EO_d95f
perl_program.pl
EO_0c7a
12,14c
my \$name = shift // "World";
print "Hello, \$name!\\n";
.
3d
1a
use strict;
.
EO_d95f
EDIT_b3e1
EOb
    },
    delete => {
        description => "delete a file or an empty directory",
        syntax => "///DELETE_5d2a+EO_e410\n{{path}}\nEO_e410[LENGTH({{path}})]\nDELETE_5d2a",
        properties  => {
            "path" => {type => "string", description => "The path to delete"},
        },
        required => ["path"],
    },
    move => {
        description => "move or rename a file or directory, the destination must not exist",
        syntax => "///MOVE_c7f0+EO_1b9d+EO_7e23\n{{from}}\nEO_1b9d[LENGTH({{from}})]\n{{to}}\nEO_7e23[LENGTH({{to}})]\nMOVE_c7f0",
        properties  => {
            "from" => {type => "string", description => "The current path"},
            "to"   => {type => "string", description => "The new path"},
        },
        required => ["from", "to"],
    },
    mkdir => {
        description => "create a directory, with its parents",
        syntax => "///MKDIR_2e9b+EO_ab54\n{{path}}\nEO_ab54[LENGTH({{path}})]\nMKDIR_2e9b",
        properties  => {
            "path" => {type => "string", description => "The directory to create"},
        },
        required => ["path"],
    },
    agent => {
        description => "give a task to a sub-agent and get its final answer. It has the same tools (or only the ones named in tools) but knows nothing of this conversation: put everything it needs in the task (goal, paths, what to report). Several agent calls in one answer work in parallel, use that for independent tasks like exploring different parts of a project",
        syntax => "///AGENT_f2a8+EO_9d31+EO_4e6b+EO_a3c8\n{{task}}\nEO_9d31[LENGTH({{task}})]\n{{tools}}\nEO_4e6b[LENGTH({{tools}})]\n{{model}}\nEO_a3c8[LENGTH({{model}})]\nAGENT_f2a8",
        properties  => {
            "task" => {type => "string", description => "The complete, self-contained task"},
            "tools" => {type => "string", description => "The tools the sub-agent may use, by name, comma separated (e.g. read,grep,list): it gets only those. Empty: all tools but agent"},
            "model" => {type => "string", description => "The model the sub-agent runs on, a model of this server (its id or label). Empty: the default, the user's setting, else the chat's model"},
        },
        required => ["task"],
        # not on FastFlowLM: the NPU runs one request at a time and is kept for voice
        available => sub {!ai::provider_is('flm')},
    },
    fetch => {
        description => "get a web page or file by its URL (http or https). HTML comes back as text, with links as [text](url). With output, the file is saved in the workspace instead (a PDF or a text, such as a data sheet), and the answer names it",
        syntax => "///FETCH_6e1b+EO_c93a+EO_5f08\n{{url}}\nEO_c93a[LENGTH({{url}})]\n{{output}}\nEO_5f08[LENGTH({{output}})]\nFETCH_6e1b",
        properties  => {
            "url"    => {type => "string", description => "The URL"},
            "output" => {type => "string", description => "A workspace file to save it to (a PDF or a text only; a name taken gets the next free one), e.g. slices/tds/NAME.pdf; empty to read the page as text"},
        },
        required => ["url"],
    },
    search => {
        description => "search the web: gives titles, URLs and a line of text for the best results. Use 'fetch' to read one",
        syntax => "///SEARCH_d4a7+EO_15be\n{{query}}\nEO_15be[LENGTH({{query}})]\nSEARCH_d4a7",
        properties  => {
            "query" => {type => "string", description => "What to search for"},
        },
        required => ["query"],
        # only with a SearXNG instance to ask
        available => sub {length($::ORIG_ENV{AI_SEARXNG_URL} // '') ? 1 : 0},
    },
    random_number => {
        description => "pick random whole numbers, from a true random source (not made up): for example a random seed, a dice roll or a random choice by number. The generators (generate_image, generate_audio, generate_3d, speech) already take seed 'random' and name the seed they used, so this tool is for other random numbers",
        syntax => "///RANDOM_NUMBER_8f3e+EO_2c61+EO_b94d+EO_70a5\n{{min}}\nEO_2c61[LENGTH({{min}})]\n{{max}}\nEO_b94d[LENGTH({{max}})]\n{{count}}\nEO_70a5[LENGTH({{count}})]\nRANDOM_NUMBER_8f3e",
        properties  => {
            "min"   => {type => "string", description => "The smallest number it may be (a whole number, may be negative); empty for 0"},
            "max"   => {type => "string", description => "The largest number it may be (a whole number); empty for 2147483647"},
            "count" => {type => "string", description => "How many numbers, from 1 to 100; empty for 1"},
        },
        required => [],
    },
    image_loras => {
        description => "list the LoRAs the image service has for its models, with each one's recipe: turbo (its own 8 steps and guidance) or plain (the model's default steps and guidance). Give a model to narrow it to that one (flux2-dev is the one with LoRAs here). A name from it goes to generate_image's lora argument.",
        syntax => "///IMAGE_LORAS_5e2a+EO_8b71\n{{model}}\nEO_8b71[LENGTH({{model}})]\nIMAGE_LORAS_5e2a",
        properties  => {
            "model" => {type => "string", description => "The image model whose LoRAs to list, such as flux2-dev; empty for all of them"},
        },
        required => [],
        # only with the image service to ask (AI_IMAGE_URL), as generate_image
        available => sub {(length($::ORIG_ENV{AI_IMAGE_URL} // '') and ai::flag_allows('AI_IMAGE', 'image')) ? 1 : 0},
    },
    generate_image => {
        job => 1, # a slow tool: a job of the event loop (package jobs)
        description => "generate an image from a text prompt with a local image model. Only the prompt is needed: leave every other field empty unless the user asked for it (empty is the model's own default). Example: 'an image with FLUX.2 dev and the turbo LoRA' is prompt, model flux2-dev, lora turbo, and nothing else. The models: flux2-klein-4b (the default: FLUX.2 klein 4B, four steps, no guidance, 1024 x 1024 by default; about 40 seconds for 1024 x 1024), z-image-turbo (fast, about 30 seconds for 1024 x 1024), or qwen-image-2.1 (finer and with a transparent background where the picture has none, up to 2048 x 2048; about 2.5 minutes for 1024 x 1024 at its 40 steps), flux2-klein-9b-nvfp4 or flux2-klein-9b (FLUX.2 klein 9B, the NVFP4 (4-bit) or the BF16 weights: four steps, no guidance, 1024 x 1024 by default), or flux2-dev (FLUX.2 dev, the large model: 28 steps by default, 1024 x 1024 by default), or minimax-h3-image (MiniMax-H3-Image: about two and a half minutes for 1024 x 1024) or qwen-image-1 (Qwen-Image 1: 1024 x 1024 by default and 20 steps by default, with true classifier-free guidance; about 17 minutes for 1024 x 1024 at its 20 steps). With a picture of the workspace (image) it edits that picture by the prompt instead (flux2-klein-4b, the default, flux2-klein-9b-nvfp4, flux2-klein-9b, qwen-image-2.1, or flux2-dev, only when the user asks for it, about 5 minutes for 512x512 and 13 for 1024x1024: 'make the cube blue'; the output keeps the picture's shape; no LoRA). The PNG is written to the output name in the workspace. Speed: z-image-turbo is the fastest (about 30 seconds at 1024 x 1024), then flux2-klein-4b (about 40 seconds); qwen-image-2.1 and minimax-h3-image take about 2.5 minutes each at 1024 x 1024, and qwen-image-1 is the slowest (about 17 minutes at its 20 steps); the FLUX.2 9B models and flux2-dev have no time here. The models differ in their limits (the size and steps arguments give each one's); the image argument (an edit) takes only the FLUX.2 models or qwen-image-2.1, and fast is minimax-h3-image's only. Any model can expand a short prompt first (expand true: the server's chat model writes a detailed caption, which the result names; it adds a few seconds); minimax-h3-image does it by default and also picks the aspect ratio. Set expand to true when the user asks for an expanded, detailed or improved prompt. Set expand to false when the user asks for their prompt to be used strictly, exactly or as written: then nothing is added, and the prompt is the user's own words for the picture, copied as written with its articles (a red cube on a table, not red cube on table). For minimax-h3-image, leave fast empty unless the user asks for the fast linears: true runs them (about twice as fast in the sampler; the picture differs a little from the exact path). Empty and false are the exact path, the server's default. The same model, prompt, size, steps and seed give the same image",
        syntax => "///GENERATE_IMAGE_3a7c+EO_1d0e+EO_5b2f+EO_8c44+EO_6e91+EO_a2d7+EO_b7e4+EO_c3d9+EO_f2a9+EO_6b3f+EO_9d41+EO_4c7a\n{{prompt}}\nEO_1d0e[LENGTH({{prompt}})]\n{{output}}\nEO_5b2f[LENGTH({{output}})]\n{{size}}\nEO_8c44[LENGTH({{size}})]\n{{steps}}\nEO_6e91[LENGTH({{steps}})]\n{{seed}}\nEO_a2d7[LENGTH({{seed}})]\n{{model}}\nEO_b7e4[LENGTH({{model}})]\n{{image}}\nEO_c3d9[LENGTH({{image}})]\n{{expand}}\nEO_f2a9[LENGTH({{expand}})]\n{{fast}}\nEO_6b3f[LENGTH({{fast}})]\n{{lora}}\nEO_9d41[LENGTH({{lora}})]\n{{expand_seed}}\nEO_4c7a[LENGTH({{expand_seed}})]\nGENERATE_IMAGE_3a7c",
        properties  => {
            "prompt" => {type => "string", description => "What the image shows. With expand false: the user's own words for it, copied as written, articles included"},
            "output" => {type => "string", description => "The PNG file to write in the workspace; empty for image_<seed>.png. A file of that name already there is kept: the picture goes to the first free name (name-2.png, ...), and the result names it"},
            "size"   => {type => "string", description => "WIDTHxHEIGHT: for z-image-turbo, flux2-dev, flux2-klein-4b, flux2-klein-9b-nvfp4 and flux2-klein-9b multiples of 16 from 64 to 1024, for qwen-image-2.1 multiples of 32 from 256 to 2048, for qwen-image-1 multiples of 16 from 256 to 2048, for minimax-h3-image multiples of 32 from 256 to 2048 each side, at most 2048 x 2048 pixels; empty for 1024x1024 (minimax-h3-image: empty lets its expansion pick the aspect ratio, about one megapixel)"},
            "steps"  => {type => "string", description => "Sampler steps, 1 to 50 for z-image-turbo, flux2-dev, flux2-klein-4b, flux2-klein-9b-nvfp4 and flux2-klein-9b, 1 to 100 for qwen-image-2.1 and qwen-image-1; empty for the model's own (9 for z-image-turbo, 28 for flux2-dev, 4 for the FLUX.2 klein models, 40 for qwen-image-2.1, 20 for qwen-image-1)"},
            "seed"   => {type => "string", description => "A whole number to make the same result again; empty or 'random' for a random one (the result names the seed it used: give that number to repeat it). When the user asks for a random seed, leave it empty or write random, never a number of your own"},
            "model"  => {type => "string", description => "The image model: flux2-klein-4b, z-image-turbo, qwen-image-2.1, qwen-image-1, flux2-klein-9b-nvfp4, flux2-klein-9b, flux2-dev or minimax-h3-image (or another the image service lists); empty for flux2-klein-4b. An edit (image) takes a FLUX.2 model or qwen-image-2.1"},
            "image"  => {type => "string", description => "Leave empty for a new picture (the usual case). Only to edit a picture: a picture file of the workspace (PNG, JPEG, GIF or WebP) to edit by the prompt: the prompt says what changes, the rest stays. Empty for a new picture from the prompt. Its size sets the budget of the output (size), the output keeps the picture's shape"},
            "expand" => {type => "string", description => "Any model, not for an edit. 'true' when the user asks for prompt expansion or a more detailed prompt: the server writes a detailed caption from a short prompt first (it adds visible details; for minimax-h3-image its aspect ratio sizes the picture when no size is given). 'false' when the user asks for their own prompt to be used strictly, exactly or as written: it is sent unchanged, nothing added. Empty: the server's default (expanded for minimax-h3-image, as written for the others)"},
            "lora" => {type => "string", description => "flux2-dev only: the LoRA, by its name as image_loras lists it (for example turbo-comfyui), or just turbo for the turbo LoRA. A LoRA with the turbo recipe takes no steps (8 steps, guidance 2.5 are its own; leave steps empty). Empty for the model as it is"},
            "expand_seed" => {type => "string", description => "Only with the prompt expansion. Leave empty unless the user asks for another expanded caption or names an expansion seed: the seed of the caption the expansion writes (empty: the server's default, so the same prompt gets the same caption; 'random' for another caption, whose seed the result names; or the number the result named, to get that caption again). It is not the picture's seed (seed)"},
            "fast" => {type => "string", description => "minimax-h3-image only. Leave empty unless the user asks for the fast linears: 'true' runs them (hipBLASLt, about twice as fast in the sampler; the picture differs a little from the exact path). Empty and 'false' are the exact path, the server's default"},
        },
        required => ["prompt"],
        # only with the image service to ask (AI_IMAGE_URL: its base address)
        # with AI_IMAGE_URL, and by the flag AI_IMAGE (1 always, 0 never; unset: when the server lists an image model)
        available => sub {(length($::ORIG_ENV{AI_IMAGE_URL} // '') and ai::flag_allows('AI_IMAGE', 'image')) ? 1 : 0},
    },
    speech => {
        job => 1, # a slow tool: a job of the event loop (package jobs)
        description => "speak a text with the local speech model (Qwen3-TTS) in a voice: the WAV file is written to the output name in the workspace. The voice is the name of a voice the server has; the same text, voice, language and seed give the same audio",
        syntax => "///SPEECH_7e2b+EO_a0c3+EO_4f81+EO_d26e+EO_19b7+EO_c5f0\n{{text}}\nEO_a0c3[LENGTH({{text}})]\n{{voice}}\nEO_4f81[LENGTH({{voice}})]\n{{output}}\nEO_d26e[LENGTH({{output}})]\n{{language}}\nEO_19b7[LENGTH({{language}})]\n{{seed}}\nEO_c5f0[LENGTH({{seed}})]\nSPEECH_7e2b",
        properties  => {
            "text"     => {type => "string", description => "What to say"},
            "voice"    => {type => "string", description => "The name of the voice (a voice directory of the server)"},
            "output"   => {type => "string", description => "The WAV file to write in the workspace; empty for speech_<voice>.wav. A file of that name already there is kept: the sound goes to the first free name (name-2.wav, ...), and the result names it"},
            "language" => {type => "string", description => "A language name such as english; empty for english"},
            "seed"     => {type => "string", description => "A whole number to make the same result again; empty or 'random' for a random one (the result names the seed it used: give that number to repeat it). When the user asks for a random seed, leave it empty or write random, never a number of your own"},
        },
        required => ["text", "voice"],
        # only with the speech service to ask (AI_SPEECH_URL: its base address)
        available => sub {length($::ORIG_ENV{AI_SPEECH_URL} // '') ? 1 : 0},
    },
    generate_audio => {
        job => 1, # a slow tool: a job of the event loop (package jobs)
        description => "generate a sound from a text prompt with the local audio model (AudioLDM 2): the WAV file is written to the output name in the workspace, a 16 kHz mono clip of the length asked (1 to 10 seconds; about 50 seconds for a 5 second clip). The same prompt, length, steps and seed give the same sound",
        syntax => "///GENERATE_AUDIO_5e1c+EO_7d3a+EO_e52c+EO_91b8+EO_c04f+EO_2f6e\n{{prompt}}\nEO_7d3a[LENGTH({{prompt}})]\n{{output}}\nEO_e52c[LENGTH({{output}})]\n{{seconds}}\nEO_91b8[LENGTH({{seconds}})]\n{{steps}}\nEO_c04f[LENGTH({{steps}})]\n{{seed}}\nEO_2f6e[LENGTH({{seed}})]\nGENERATE_AUDIO_5e1c",
        properties  => {
            "prompt"  => {type => "string", description => "What the sound is, for example: ocean waves crashing on a beach"},
            "output"  => {type => "string", description => "The WAV file to write in the workspace; empty for audio_<seed>.wav. A file of that name already there is kept: the sound goes to the first free name (name-2.wav, ...), and the result names it"},
            "seconds" => {type => "string", description => "The length of the clip, 1 to 10 seconds; empty for 5"},
            "steps"   => {type => "string", description => "Sampler steps, 1 to 200; empty for 100"},
            "seed"    => {type => "string", description => "A whole number to make the same result again; empty or 'random' for a random one (the result names the seed it used: give that number to repeat it). When the user asks for a random seed, leave it empty or write random, never a number of your own"},
        },
        required => ["prompt"],
        # only with the audio service to ask (AI_AUDIO_URL: its base address)
        # with AI_AUDIO_URL, and by the flag AI_AUDIO (1 always, 0 never; unset: when the server lists an audio model)
        available => sub {(length($::ORIG_ENV{AI_AUDIO_URL} // '') and ai::flag_allows('AI_AUDIO', 'audio')) ? 1 : 0},
    },
    generate_3d => {
        job => 1, # a slow tool: a job of the event loop (package jobs)
        description => "make a 3D model from a picture of one object in the workspace with the local 3D model (TRELLIS.2): the object is cut out (by the picture's transparency, or its background is removed), and the model is written to the output name: a textured binary glTF (.glb, the default), the mesh alone as a .glb (faster), or an STL (.stl) of the mesh for a 3D printer, in millimetres: a closed solid, or hollow with walls of hollow_mm and a drain hole (cheaper to print; resin drains out). It takes minutes: about 4 at resolution 512, about 15 to 20 at 1024 (the default), less without a texture; the service makes one model at a time. The call answers at once with the job's id, and the chat goes on meanwhile: the model is written to the output name when the job is done (the job tool shows its state, and its progress: the stage and step). The same picture, resolution and seed give the same model",
        syntax => "///GENERATE_3D_4c9a+EO_8b13+EO_d7e0+EO_25fa+EO_93c6+EO_e4b8+EO_6a1d+EO_f05c+EO_b3d1+EO_7c2e+EO_5e91+EO_a24c\n{{input}}\nEO_8b13[LENGTH({{input}})]\n{{output}}\nEO_d7e0[LENGTH({{output}})]\n{{resolution}}\nEO_25fa[LENGTH({{resolution}})]\n{{seed}}\nEO_93c6[LENGTH({{seed}})]\n{{background}}\nEO_e4b8[LENGTH({{background}})]\n{{faces}}\nEO_6a1d[LENGTH({{faces}})]\n{{texture_size}}\nEO_f05c[LENGTH({{texture_size}})]\n{{format}}\nEO_b3d1[LENGTH({{format}})]\n{{size_mm}}\nEO_7c2e[LENGTH({{size_mm}})]\n{{hollow_mm}}\nEO_5e91[LENGTH({{hollow_mm}})]\n{{drain_mm}}\nEO_a24c[LENGTH({{drain_mm}})]\nGENERATE_3D_4c9a",
        properties  => {
            "input"        => {type => "string", description => "The picture of the object in the workspace (PNG, JPEG, GIF or WebP): one object, best on a plain background or with the background transparent"},
            "output"       => {type => "string", description => "The file to write in the workspace, .glb (or .stl for the format stl); empty for the picture's name with that extension. A file of that name already there is kept: the model goes to the first free name (name-2.glb, ...), and the result names it"},
            "resolution"   => {type => "string", description => "512 (faster) or 1024 (finer); empty for 1024"},
            "seed"         => {type => "string", description => "A whole number to make the same result again; empty or 'random' for a random one (the result names the seed it used: give that number to repeat it). When the user asks for a random seed, leave it empty or write random, never a number of your own"},
            "background"   => {type => "string", description => "auto (the picture's transparency when it has some, else the background is removed), remove (always remove it) or keep (the whole picture is the object); empty for auto"},
            "faces"        => {type => "string", description => "The faces of the mesh, 1000 to 10000000; empty for 700000"},
            "texture_size" => {type => "string", description => "The width and height of the texture: 512, 1024, 2048 or 4096; empty for 4096"},
            "format"       => {type => "string", description => "glb (a textured model, the default), mesh (a .glb of the mesh alone, no texture: faster) or stl (the mesh as an STL for a 3D printer: z up, standing on z = 0)"},
            "size_mm"      => {type => "string", description => "For stl: the model's largest side in millimetres; empty for 100"},
            "hollow_mm"    => {type => "string", description => "For stl: hollow, with walls this thick in millimetres (less material, cheaper and lighter); empty or 0 for a solid model"},
            "drain_mm"     => {type => "string", description => "With hollow_mm: each hollow gets a drain hole this wide in millimetres, from its lowest point down through the bottom (resin drains, air gets in); 0 for none; empty for 3"},
        },
        required => ["input"],
        # only with the 3D service to ask (AI_3D_URL: its base address), and by the flag AI_3D (1 always, 0 never; unset:
        # when the server lists a 3D model)
        available => sub {(length($::ORIG_ENV{AI_3D_URL} // '') and ai::flag_allows('AI_3D', '3d')) ? 1 : 0},
    },
    job => {
        description => "the jobs of this chat: a slow tool (a picture, a sound, a speech, a 3D model, a conversion) runs as a job, and its call answers the job's id at once; the job's result comes into the chat by itself when it is done, so do not ask a job's state again and again: end your answer and wait for it. With no id: the jobs and their states. With an id: the job's state, and its result when it is done. With action cancel: the job is stopped (a local job's child is killed, an HTTP job's transfer is stopped; a 3D model is cancelled in its service). A 3D model's state has its progress",
        syntax => "///JOB_6b1d+EO_1f8e+EO_9a4c\n{{id}}\nEO_1f8e[LENGTH({{id}})]\n{{action}}\nEO_9a4c[LENGTH({{action}})]\nJOB_6b1d",
        properties  => {
            "id"     => {type => "string", description => "The job's id, as its call answered it (J1, J2, ...); empty for all the jobs"},
            "action" => {type => "string", description => "cancel to stop the job; empty to ask its state"},
        },
        required => [],
        available => sub {$ai::IN_AGENT ? 0 : 1},
    },
    transcribe => {
        description => "write down the speech in a sound file of the workspace (a WAV file) with the local speech recognizer (Whisper): the text comes back. Give the language of the speech as a code such as en, nl or de; the task translate gives the text in English instead",
        syntax => "///TRANSCRIBE_6b2d+EO_7f4e+EO_c1a9+EO_3e57\n{{input}}\nEO_7f4e[LENGTH({{input}})]\n{{language}}\nEO_c1a9[LENGTH({{language}})]\n{{task}}\nEO_3e57[LENGTH({{task}})]\nTRANSCRIBE_6b2d",
        properties  => {
            "input"    => {type => "string", description => "The sound file in the workspace (WAV)"},
            "language" => {type => "string", description => "The language of the speech as a code: en, nl, de, fr, ...; empty for en"},
            "task"     => {type => "string", description => "transcribe (the words as they are said) or translate (into English); empty for transcribe"},
        },
        required => ["input"],
        # only with the speech recognizer to ask (the file route's: AI_ASR_FILE_URL, else AI_ASR_URL, the one /voice uses)
        available => sub {length(ai::asr_file_url() // '') ? 1 : 0},
    },
    voices => {
        description => "list the voices of the speech service, the names the speech tool takes, each with the words of the recording it was made from. Give a filter, a regular expression for the names, to narrow it",
        syntax => "///VOICES_2f8e+EO_a8d4\n{{filter}}\nEO_a8d4[LENGTH({{filter}})]\nVOICES_2f8e",
        properties  => {
            "filter" => {type => "string", description => "A regular expression for the voice names; empty for all"},
        },
        required => [],
        available => sub {length($::ORIG_ENV{AI_SPEECH_URL} // '') ? 1 : 0},
    },
    create_voice => {
        description => "make a new voice for the speech tool from a recording of one person speaking (a WAV file of 0.5 to 60 seconds in the workspace) and the exact words said in it. The voice gets the name given and the speech tool can use it at once",
        syntax => "///CREATE_VOICE_8a1c+EO_5c3f+EO_e9b2+EO_14d6\n{{input}}\nEO_5c3f[LENGTH({{input}})]\n{{name}}\nEO_e9b2[LENGTH({{name}})]\n{{text}}\nEO_14d6[LENGTH({{text}})]\nCREATE_VOICE_8a1c",
        properties  => {
            "input" => {type => "string", description => "The recording in the workspace (WAV, 0.5 to 60 seconds)"},
            "name"  => {type => "string", description => "The name of the new voice: letters, digits, '-', '_' and '.', starting with a letter, a digit or '_'; not the name of a voice there already"},
            "text"  => {type => "string", description => "The words said in the recording, exactly (at most 1000 characters)"},
        },
        required => ["input", "name", "text"],
        available => sub {length($::ORIG_ENV{AI_SPEECH_URL} // '') ? 1 : 0},
    },
    list => {
        description => "list a directory: type (d, f, l), size and name of every entry",
        syntax => "///LIST_a41d+EO_6c08\n{{path}}\nEO_6c08[LENGTH({{path}})]\nLIST_a41d",
        properties  => {
            "path" => {type => "string", description => "The directory, . for the current one"},
        },
        required => ["path"],
    },
    image => {
        description => "look at an image file in the workspace (PNG, JPEG, GIF or WebP; a bigger one is made smaller): the picture comes with the next message, so you can read the text in it or describe what it shows",
        syntax => "///IMAGE_4e0b+EO_a1f7\n{{path}}\nEO_a1f7[LENGTH({{path}})]\nIMAGE_4e0b",
        properties  => {
            "path" => {type => "string", description => "The image file"},
        },
        required => ["path"],
        # only for a model that takes pictures: AI_VISION=1 says it is one, AI_VISION=0 that it is not; unset, the
        # server's model list says so (the capability "vision"). A text model can not read them, and the picture
        # would stay in the conversation
        available => sub {ai::vision_allowed() ? 1 : 0},
    },
    look => {
        description => "ask a vision model about a picture of the workspace (PNG, JPEG, GIF or WebP) and get its answer: the picture is sent to that model only, you get its text. For a medical picture (an X-ray, a scan, a skin photo, a lab report) use ask_medical with the picture instead, when it is offered. The question is what to ask (empty: describe the picture). Leave the model empty: the user's settings choose it (by default you look yourself, when you see pictures). Only when the user asks for a particular vision model, give its id as the server's models list shows it",
        syntax => "///LOOK_6d2e+EO_a83f+EO_0c51+EO_e7b9\n{{path}}\nEO_a83f[LENGTH({{path}})]\n{{question}}\nEO_0c51[LENGTH({{question}})]\n{{model}}\nEO_e7b9[LENGTH({{model}})]\nLOOK_6d2e",
        properties  => {
            "path"     => {type => "string", description => "The picture file in the workspace"},
            "question" => {type => "string", description => "What to ask about the picture; empty: a description"},
            "model"    => {type => "string", description => "Empty, unless the user asks for a particular vision model: then its id, as models lists it"},
        },
        required => ["path"],
        # a sub-agent has no look (its request would hold the event loop); needs a vision model in the server's list
        available => sub {(!$ai::IN_AGENT and ai::vision_models()) ? 1 : 0},
    },
    ask_medical => {
        description => "ask a medical model (one the server lists with the capability medical, such as MedGemma) a medical question, and get its answer: symptoms, lab values, drugs, conditions, what an X-ray, scan or skin photo shows. Use it for medical questions instead of a web search, and pass its answer on with its caveats; it is not a diagnosis. Only for questions about health: never for anything else (materials, 3D printing, code, chemistry, general facts), which it does not know better than you, and calling it takes the server time to load that model. The question goes alone, with no history: put what it needs to know in it (age, values, units). A picture of the workspace (PNG, JPEG, GIF or WebP) can go with it when the medical model sees pictures. The model is empty for the first medical model listed",
        syntax => "///ASK_MEDICAL_7c15+EO_3f8a+EO_9d2e+EO_c461\n{{question}}\nEO_3f8a[LENGTH({{question}})]\n{{picture}}\nEO_9d2e[LENGTH({{picture}})]\n{{model}}\nEO_c461[LENGTH({{model}})]\nASK_MEDICAL_7c15",
        properties  => {
            "question" => {type => "string", description => "The medical question, with what the model needs to know"},
            "picture"  => {type => "string", description => "A picture file in the workspace to ask about; empty for none"},
            "model"    => {type => "string", description => "The medical model's id, as models lists it; empty for the first one"},
        },
        required => ["question"],
        # a sub-agent has no ask_medical (its request would hold the event loop); needs a medical model in the server's list,
        # and a chat model that is not one itself (it answers the question on its own)
        available => sub {(!$ai::IN_AGENT and ai::medical_models() and !ai::current_medical()) ? 1 : 0},
    },
    translate => {
        description => "translate with a translation model (one the server lists with the capability translation, such as TranslateGemma) and get the translation only, with no explanation: a text, a picture's text (image: a PNG or JPEG of the workspace, such as a photo of a sign or a page; the model must see pictures), or a document of the workspace (file: Word .doc or .docx, OpenDocument, PowerPoint .pptx, Excel .xlsx, RTF, PDF or plain text; translated in parts). Give one of text, image or file. The languages are codes (nl, de, pt-BR, zh-TW) or English names (Dutch, German); the source is empty when it is not known. Each part goes alone, with no history. The model is empty for the smallest translation model listed (the fastest). Output, when given, is a workspace file the translation is written to (for a long document)",
        syntax => "///TRANSLATE_4e2b+EO_8a1c+EO_d37f+EO_15e9+EO_b6a0+EO_2c7d+EO_9e41+EO_f3a8\n{{text}}\nEO_8a1c[LENGTH({{text}})]\n{{target}}\nEO_d37f[LENGTH({{target}})]\n{{source}}\nEO_15e9[LENGTH({{source}})]\n{{model}}\nEO_b6a0[LENGTH({{model}})]\n{{image}}\nEO_2c7d[LENGTH({{image}})]\n{{file}}\nEO_9e41[LENGTH({{file}})]\n{{output}}\nEO_f3a8[LENGTH({{output}})]\nTRANSLATE_4e2b",
        properties  => {
            "text"   => {type => "string", description => "The text to translate; empty when image or file is given"},
            "target" => {type => "string", description => "The language to translate into: a code (nl, de-DE) or an English name (Dutch)"},
            "source" => {type => "string", description => "The text's language, a code or an English name; empty when not known"},
            "model"  => {type => "string", description => "The translation model's id, as models lists it, or a loose part of it (27b); empty for the smallest, the fastest. A bigger one for a hard or long text when asked"},
            "image"  => {type => "string", description => "A picture of the workspace (PNG or JPEG) whose text to translate; empty for none"},
            "file"   => {type => "string", description => "A document of the workspace to translate (.doc, .docx, .odt, .pptx, .xlsx, .rtf, .pdf, .txt); empty for none"},
            "output" => {type => "string", description => "A workspace file to write the translation to; empty to get it as the answer"},
        },
        required => ["target"],
        # a sub-agent has no translate (its request would hold the event loop); needs a translation model in the server's list,
        # and a chat model that is not one itself
        available => sub {(!$ai::IN_AGENT and ai::translation_models() and !ai::current_translation()) ? 1 : 0},
    },
    read_document => {
        description => "read the text of a document of the workspace: Word (.doc, .docx), OpenDocument (.odt, .ods, .odp), PowerPoint (.pptx, and .ppt), Excel (.xlsx, and .xls as CSV), RTF or PDF (one with a text layer; a scan needs ocr). Uploaded documents are in uploads/. The text comes back as the answer (a long one cut, with the length said), or is written whole to output, a workspace file (then read it in parts with read or lines)",
        syntax => "///READ_DOCUMENT_7a3e+EO_6d0b+EO_c418\n{{path}}\nEO_6d0b[LENGTH({{path}})]\n{{output}}\nEO_c418[LENGTH({{output}})]\nREAD_DOCUMENT_7a3e",
        properties  => {
            "path"   => {type => "string", description => "The document in the workspace"},
            "output" => {type => "string", description => "A text file to write the document's whole text to; empty to get the text as the answer"},
        },
        required => ["path"],
        # not to sub-agents: it waits for catdoc or pdftotext in the chat process; their read gives a document's text too
        available => sub {$ai::IN_AGENT ? 0 : 1},
    },
    convert => {
        job => 1, # a slow tool: a job of the event loop (package jobs)
        timeout => 600, # seconds for ImageMagick's child (AI_CONVERT_TIMEOUT), not AI_TOOL_TIMEOUT: it runs in the background
        description => "convert a picture with ImageMagick and write it to the output name: a smaller size (the proportions are kept, a picture is never made bigger), a crop, a turn, another format (by the name: png, jpg, gif, webp, bmp, tif), the quality of jpg and webp, and the colours: gray (black and white) or sepia. The metadata (GPS, camera) is removed and the picture turned upright. Input and output are in the workspace",
        syntax => "///CONVERT_5d1a+EO_c7e2+EO_0b93+EO_4a6f+EO_e18c+EO_7d20+EO_b5f9+EO_3c61+EO_b1f7\n{{input}}\nEO_c7e2[LENGTH({{input}})]\n{{output}}\nEO_0b93[LENGTH({{output}})]\n{{width}}\nEO_4a6f[LENGTH({{width}})]\n{{height}}\nEO_e18c[LENGTH({{height}})]\n{{crop}}\nEO_7d20[LENGTH({{crop}})]\n{{rotate}}\nEO_b5f9[LENGTH({{rotate}})]\n{{quality}}\nEO_3c61[LENGTH({{quality}})]\n{{colour}}\nEO_b1f7[LENGTH({{colour}})]\nCONVERT_5d1a",
        properties  => {
            "input"   => {type => "string", description => "The picture to read"},
            "output"  => {type => "string", description => "The file to write: its name ends in .png, .jpg, .gif, .webp, .bmp or .tif, and that sets the format"},
            "width"   => {type => "string", description => "The largest width in pixels; empty to keep the width"},
            "height"  => {type => "string", description => "The largest height in pixels; empty to keep the height"},
            "crop"    => {type => "string", description => "The part to keep, as WIDTHxHEIGHT+X+Y, such as 800x600+0+0; empty for none"},
            "rotate"  => {type => "string", description => "90, 180 or 270 degrees clockwise; empty for none"},
            "quality" => {type => "string", description => "From 1 to 100, for jpg and webp; empty for the default"},
            "colour"  => {type => "string", description => "gray (black and white) or sepia; empty to keep the colours. Nothing else changes the colours"},
        },
        required => ["input", "output"],
        # only where the ImageMagick program is installed
        available => sub {tools::_magick() ? 1 : 0},
    },
    openscad => {
        # not a job: a render takes a second or so, and the model needs the errors at once; its child has AI_TOOL_TIMEOUT
        description => "render an OpenSCAD file (.scad) of the workspace to an STL for a 3D printer, and check it. Write the .scad with the write tool first. The result has OpenSCAD's errors and warnings with their lines (correct the file and call again), the size in mm, the volume, the number of separate bodies (more than expected: parts that float or do not touch), closed cavities, and a picture NAME.png with four views (from above, from behind and below, front, top): look at it before you say the part is right. Millimetres, z up, the flat side on z = 0. Put the dimensions in variables at the top, overlap solids that are joined, let cuts stick out 0.01 mm or more, add what sticks into a hole (a nub, a rib) after the hole is cut (difference() of the whole would cut it away too), and leave a gap between parts that fit together (about 0.2 mm). For an object of several parts, choose the part by a variable and render each to its own output with defines. For a computed shape (a maze, a pattern of many points), write a program that writes the .scad. The BOSL2 library is installed: include <BOSL2/std.scad>, then such as include <BOSL2/threading.scad>. Never compute a screw thread yourself: trapezoidal_threaded_rod(d=outside diameter, l=length, pitch=4, thread_depth=1.5, thread_angle=30, blunt_start=false, anchor=BOTTOM) is a solid rod with a thread, d over its crests: the rod itself is the neck of a jar (union it on the body, then bore the jar narrower than d - 2*thread_depth). The cap is a wider cylinder minus the same rod with internal=true and \$slop=half of the clearance, and nothing else: a plain bore as wide as d would cut its thread away. Also screws.scad (screw(\"M4\", length=12), screw_hole, nut), joiners.scad (dovetail, snap_pin, rabbit_clip), hinges.scad, gears.scad, bottlecaps.scad. Parts that go together: check them with openscad_fit",
        syntax => "///OPENSCAD_3e7d+EO_b84c+EO_16fa+EO_d5e9\n{{input}}\nEO_b84c[LENGTH({{input}})]\n{{output}}\nEO_16fa[LENGTH({{output}})]\n{{defines}}\nEO_d5e9[LENGTH({{defines}})]\nOPENSCAD_3e7d",
        properties  => {
            "input"   => {type => "string", description => "The .scad file to render"},
            "output"  => {type => "string", description => "The .stl file to write; empty for the input's name with .stl. A file of that name is replaced (and its .png)"},
            "defines" => {type => "string", description => "Variables of the file to set for this render, one name=value per line, such as part=\"lid\" (a text needs its quotes) or wall=2; empty for none"},
        },
        required => ["input"],
        # only where the OpenSCAD program is installed
        available => sub {tools::_openscad() ? 1 : 0},
    },
    openscad_fit => {
        # not a job, as openscad
        description => "check that two parts that go together fit, from their .stl files (render each with the openscad tool first). Part 1 stays as its file has it; place is where part 2 goes on it when they are put together (the files lie as they are printed, so a lid printed upside down is turned back). The result says whether they overlap (how much and where) or how far part 2 can move each way before they touch, which is the clearance, how far it can turn (a nub or a key in its groove stops it: a part that turns freely has none there), and whether it is held along z (a screw cap must be, a lid that lifts off must not). It looks at one place: check a part that moves in the other (a nub in a track, a slider) at several, its corners too. A part centred on its own z axis (a screw cap) is tried at every turn about it, so a thread needs no turn worked out. Millimetres, as in the .stl files",
        syntax => "///OPENSCAD_FIT_5c1e+EO_4a90+EO_e27c+EO_71b3\n{{part1}}\nEO_4a90[LENGTH({{part1}})]\n{{part2}}\nEO_e27c[LENGTH({{part2}})]\n{{place}}\nEO_71b3[LENGTH({{place}})]\nOPENSCAD_FIT_5c1e",
        properties  => {
            "part1" => {type => "string", description => "The .stl file of the part that stays, such as box.stl"},
            "part2" => {type => "string", description => "The .stl file of the part that goes on or in it, such as lid.stl"},
            "place" => {type => "string", description => "Where part 2 goes: OpenSCAD's translate, rotate and mirror with numbers, the last one applied first, such as translate([0, 50, 32]) rotate([180, 0, 0]); empty when its file has it in place"},
        },
        required => ["part1", "part2"],
        available => sub {tools::_openscad() ? 1 : 0},
    },
    slice_inspect => {
        job => 1, # stl2goo runs in the background (package jobs)
        timeout => 900, # seconds for stl2goo's child (AI_SLICE_INSPECT_TIMEOUT)
        description => "first step of making a resin print (.goo for an Elegoo Saturn 4) from .stl files of the workspace: stl2goo makes a job folder slices/NAME with the orientations it can print each part in, scored (lower is better), with numbers it measured (supports needed, trapped resin, suction cups, base contact, hours) and a picture per orientation. Look at the pictures (the image tool) and the numbers, then call slice_plan with your choice. Prefer an orientation that is printable_now (no supports); slice_plan adds supports (only where the part would fail) to one that needs them, and can lift a part on a raft. A part's holes are never closed. Each part has mesh: what stl2goo repaired and the problems left. When a part has mesh.units (its size looks like the wrong unit: under 5 mm or over 1 m), ask the user which unit the file is in, or pick the option that fits the plate, and inspect again with that scale",
        syntax => "///SLICE_INSPECT_7a3e+EO_41c9+EO_8d2b+EO_c5f0+EO_19e7+EO_b2a4+EO_6e3d+EO_6b1f\n{{stl}}\nEO_41c9[LENGTH({{stl}})]\n{{scene}}\nEO_8d2b[LENGTH({{scene}})]\n{{name}}\nEO_c5f0[LENGTH({{name}})]\n{{printer}}\nEO_19e7[LENGTH({{printer}})]\n{{resin}}\nEO_b2a4[LENGTH({{resin}})]\n{{layer}}\nEO_6e3d[LENGTH({{layer}})]\n{{scale}}\nEO_6b1f[LENGTH({{scale}})]\nSLICE_INSPECT_7a3e",
        properties  => {
            "stl"     => {type => "string", description => "The .stl file of the part; several parts on one plate: one file per line"},
            "scene"   => {type => "string", description => "Instead of stl: a scene .json file (parts, copies, rotations); empty for none"},
            "name"    => {type => "string", description => "The job's name (letters, digits, . _ -); empty for the first file's name"},
            "printer" => {type => "string", description => "The printer profile; empty for elegoo-saturn-4 (or elegoo-saturn-4-ultra)"},
            "resin"   => {type => "string", description => "The resin profile; empty for default"},
            "layer"   => {type => "string", description => "The layer height in mm; empty for the resin's (0.05)"},
            "scale"   => {type => "string", description => "A factor for every stl part, from 0.001 to 1000 (25.4: a file in inches, 10: in cm, 0.001: in µm); empty for 1. Not with a scene: give each part its own \"scale\" there"},
        },
        required => ["stl"],
        available => sub {tools::_stl2goo() ? 1 : 0},
    },
    slice_plan => {
        job => 1,
        timeout => 900, # AI_SLICE_PLAN_TIMEOUT
        description => "second step of a resin print: the choices for a job of slice_inspect. stl2goo hollows a part when it saves resin (hollow auto; always offered in the report), adds drain holes to every closed cavity, adds the supports an orientation needs (supports auto), places the parts, checks the plan and writes slices/NAME/report.html, which tells the user the one thing to check and why. A clean plan has a plan_hash for slice_export; a plan with problems names them: choose again. Show the user the report and export only when they agree",
        syntax => "///SLICE_PLAN_2c8f+EO_a71d+EO_5b3e+EO_e90c+EO_37f4+EO_c4a2+EO_8f61+EO_0d5b\n{{job}}\nEO_a71d[LENGTH({{job}})]\n{{orient}}\nEO_5b3e[LENGTH({{orient}})]\n{{cosmetic}}\nEO_e90c[LENGTH({{cosmetic}})]\n{{supports}}\nEO_37f4[LENGTH({{supports}})]\n{{hollow}}\nEO_c4a2[LENGTH({{hollow}})]\n{{notes}}\nEO_8f61[LENGTH({{notes}})]\n{{choices}}\nEO_0d5b[LENGTH({{choices}})]\nSLICE_PLAN_2c8f",
        properties  => {
            "job"      => {type => "string", description => "The job: its name (a folder in slices/) or its folder"},
            "orient"   => {type => "string", description => "The orientation id of each part (c0, c3, ...), comma separated in the order of the parts, or auto; empty for auto"},
            "cosmetic" => {type => "string", description => "Every side of the part with visible detail (relief, engraving, text) or that must stay smooth: +x -x +y -y +z -z, comma separated, for every part; empty for none. Look at the renders and name every decorated side, not only the top: the plan keeps them off the plate and away from support tips, and ranks orientations by how layer lines fall on them"},
            "supports" => {type => "string", description => "auto, none, or presupported (the file has its own supports); empty for auto"},
            "hollow"   => {type => "string", description => "auto (hollow when it saves at least 10 ml and a quarter of the resin), yes or no; empty for auto. A hollow part gets 2 mm walls and drain holes"},
            "notes"    => {type => "string", description => "Why you chose this, in a few sentences, for the report (shown as your rationale)"},
            "choices"  => {type => "string", description => "Instead of the fields above, all choices as a JSON object: {\"parts\":[{\"orient\":\"c1\",\"cosmetic\":[\"+z\"]}],\"supports\":\"auto\",\"hollow\":\"auto\",\"lattice\":\"auto\",\"notes\":\"...\"}; empty for none. lattice auto|yes|no: struts inside a hollow part instead of supports under its inner roof. Per part, \"design\":\"own\" marks the user's own design (default \"downloaded\", never changed); the plan then lists proposals (id, why, numbers) and applies one only when it is planned again with \"accept\":[\"<id>\"]. Set design own only when the user says they designed the part, and accept a proposal only after the user agrees"},
        },
        required => ["job"],
        available => sub {tools::_stl2goo() ? 1 : 0},
    },
    slice_export => {
        job => 1,
        timeout => 3600, # AI_SLICE_EXPORT_TIMEOUT: slicing a full plate takes minutes
        description => "last step of a resin print: slice the job's checked plan into slices/NAME/NAME.goo for the printer. Needs the plan_hash slice_plan gave for a clean plan; give it only after the user agreed to the report. The result has the layers, the print time and the resin used",
        syntax => "///SLICE_EXPORT_e5b1+EO_9c47+EO_2a8e\n{{job}}\nEO_9c47[LENGTH({{job}})]\n{{plan_hash}}\nEO_2a8e[LENGTH({{plan_hash}})]\nSLICE_EXPORT_e5b1",
        properties  => {
            "job"       => {type => "string", description => "The job: its name (a folder in slices/) or its folder"},
            "plan_hash" => {type => "string", description => "The plan_hash of the clean plan, as slice_plan gave it"},
        },
        required => ["job", "plan_hash"],
        available => sub {tools::_stl2goo() ? 1 : 0},
    },
    slice_calibrate => {
        job => 1,
        timeout => 900, # AI_SLICE_CALIBRATE_TIMEOUT
        description => "first the exposure matrix (matrix yes) to bracket the exposure, then the calibration plate to confirm it. the calibration plate of a resin (once per resin and layer height): without job, stl2goo makes slices/calib-RESIN-LAYER with the plate's .goo and a report with a labelled drawing (arms 1-10 mm, pins 0.3-1.5 mm, holes 0.5-2.5 mm; a v2 plate also ramps 10-45 deg and islands 4-144 mm2, a v3 plate also walls 0.2-1.2 mm). The user prints it and sends one photo from above. Look at it (the image tool), then call again with job and what survived: the longest arm that is whole (and every shorter one), the thinnest pin that stands (and every thicker one), the smallest open hole (and every bigger one), on a v2 plate also the shallowest whole ramp (and every steeper one) and the largest island still on its tip (and every smaller one), on a v3 plate also the thinnest whole wall (and every thicker one), each a size from the report or none, and how the plate printed: ok, under (soft or missing features), over (closed holes, bloated edges) or adhesion (the base came off the build plate). Tell the user what you read and let them confirm before you give it. stl2goo writes the constants into the resin profile (or, for a plate that printed wrong, changes the exposure for a new plate). A matrix's job takes only tile, plate and notes (the plate's sizes are refused, with the keys it takes as the options). When the user measured a hole of row C (a caliper or a pin gauge), give it as hole_measured_d_mm and hole_measured_mm with plate ok: stl2goo then grows every enclosed hole up to 10 mm by half the difference. Ask for such a measurement, but never give one you estimated from the photo",
        syntax => "///SLICE_CALIBRATE_6b2e+EO_d41a+EO_3c97+EO_a58e+EO_17f0+EO_e2c3+EO_5d84+EO_9a1b+EO_7b3d+EO_e81f+EO_4c19+EO_c6e7+EO_40fd+EO_8e27+EO_b5d0+EO_2d7c+EO_f3a1\n{{printer}}\nEO_d41a[LENGTH({{printer}})]\n{{resin}}\nEO_3c97[LENGTH({{resin}})]\n{{layer}}\nEO_a58e[LENGTH({{layer}})]\n{{job}}\nEO_17f0[LENGTH({{job}})]\n{{cantilever_mm}}\nEO_e2c3[LENGTH({{cantilever_mm}})]\n{{pin_d_mm}}\nEO_5d84[LENGTH({{pin_d_mm}})]\n{{hole_d_mm}}\nEO_9a1b[LENGTH({{hole_d_mm}})]\n{{slope_deg}}\nEO_7b3d[LENGTH({{slope_deg}})]\n{{island_mm2}}\nEO_e81f[LENGTH({{island_mm2}})]\n{{wall_mm}}\nEO_4c19[LENGTH({{wall_mm}})]\n{{plate}}\nEO_c6e7[LENGTH({{plate}})]\n{{notes}}\nEO_40fd[LENGTH({{notes}})]\n{{matrix}}\nEO_8e27[LENGTH({{matrix}})]\n{{tile}}\nEO_b5d0[LENGTH({{tile}})]\n{{hole_measured_d_mm}}\nEO_2d7c[LENGTH({{hole_measured_d_mm}})]\n{{hole_measured_mm}}\nEO_f3a1[LENGTH({{hole_measured_mm}})]\nSLICE_CALIBRATE_6b2e",
        properties  => {
            "printer"       => {type => "string", description => "To make a plate: the printer profile; empty for elegoo-saturn-4"},
            "resin"         => {type => "string", description => "To make a plate: the resin profile; empty for default"},
            "layer"         => {type => "string", description => "To make a plate: the layer height in mm; empty for the resin's first"},
            "job"           => {type => "string", description => "After the photo: the job of the plate or matrix (calib-RESIN-LAYER or matrix-RESIN-LAYER, as the first call gave it); empty to make one"},
            "cantilever_mm" => {type => "string", description => "After the photo: the longest arm (row A) that came out whole with every shorter one: 1, 2, 3, 4, 5, 6, 8, 10 or none"},
            "pin_d_mm"      => {type => "string", description => "After the photo: the thinnest pin (row B) standing with every thicker one: 0.3, 0.4, 0.5, 0.6, 0.8, 1.0, 1.2, 1.5 or none"},
            "hole_d_mm"     => {type => "string", description => "After the photo: the smallest open hole (row C) with every bigger one open: 0.5, 0.6, 0.8, 1.0, 1.2, 1.5, 2.0, 2.5 or none"},
            "slope_deg"     => {type => "string", description => "After the photo, plate v2: the shallowest ramp (row D) whose unsupported underside came out smooth and whole, with every steeper ramp whole too: 10, 15, 20, 25, 30, 35, 40, 45 (degrees from level) or none; empty for a v1 plate (no row D)"},
            "island_mm2"    => {type => "string", description => "After the photo, plate v2: the largest island (row E) still on its one support tip, with every smaller one there too: 4, 9, 16, 25, 36, 64, 100, 144 (mm2) or none; empty for a v1 plate (no row E)"},
            "wall_mm"       => {type => "string", description => "After the photo, plate v3: the thinnest wall (row F) standing whole to its full height, with every thicker one whole too: 0.2, 0.3, 0.4, 0.5, 0.6, 0.8, 1.0, 1.2 or none; empty for a v1 or v2 plate (no row F)"},
            "plate"         => {type => "string", description => "After the photo: ok, under, over or adhesion; for a matrix also all_same (every tile looks the same)"},
            "notes"         => {type => "string", description => "After the photo: what you saw, in a few sentences, for the report"},
            "matrix"        => {type => "string", description => "To make: yes for the exposure matrix (tiles T1-T8, the pixels dimmed from 100% to 58%) instead of the calibration plate; empty for the plate"},
            "tile"          => {type => "string", description => "After the photo of a matrix: the best tile, T1 to T8, only with plate ok"},
            "hole_measured_d_mm" => {type => "string", description => "Only when the user measured a hole of row C with a caliper or a pin gauge, never estimated from the photo: that hole's size on the plate, 0.5, 0.6, 0.8, 1.0, 1.2, 1.5, 2.0 or 2.5; with hole_measured_mm, plate ok; empty otherwise"},
            "hole_measured_mm"   => {type => "string", description => "The diameter the user measured of that hole, in mm (above 0, below twice its size); with hole_measured_d_mm"},
        },
        required => [],
        available => sub {tools::_stl2goo() ? 1 : 0},
    },
    slice_profile => {
        # not a job: its child has AI_TOOL_TIMEOUT, as bash has
        description => "the printer and resin profiles of the slice tools: list them, show one, or make a new resin profile from a resin's datasheet (the values you read in it, as JSON, on top of a base resin). stl2goo checks every value against the printer's limits; an exposure from a datasheet is marked not printed yet, and plans with it say so until the calibration plate printed. New profiles are kept in slices/profiles of the workspace (or AI_STL2GOO_PROFILES); give the id as resin to slice_inspect. For a resin with no profile: search for its data sheet (TDS) PDF, fetch it with output slices/tds/NAME.pdf, then slice_profile datasheet with path and url; check each value against its line, add the exposure you choose (families.<printer>.layers), then slice_profile new with that data",
        syntax => "///SLICE_PROFILE_4d9a+EO_b13c+EO_7e52+EO_c08f+EO_2f6d+EO_91a4+EO_3a6c+EO_d7f2\n{{action}}\nEO_b13c[LENGTH({{action}})]\n{{id}}\nEO_7e52[LENGTH({{id}})]\n{{from}}\nEO_c08f[LENGTH({{from}})]\n{{data}}\nEO_2f6d[LENGTH({{data}})]\n{{replace}}\nEO_91a4[LENGTH({{replace}})]\n{{path}}\nEO_3a6c[LENGTH({{path}})]\n{{url}}\nEO_d7f2[LENGTH({{url}})]\nSLICE_PROFILE_4d9a",
        properties  => {
            "action"  => {type => "string", description => "list, printer (show a printer profile), resin (show a resin profile), datasheet (the values of a resin's data sheet, each with the line it came from, and data for new) or new (a new resin profile); empty for list"},
            "id"      => {type => "string", description => "The profile id to show, or the new resin's id (lower case: a-z 0-9 . _ -, such as elegoo-abs-like-grey)"},
            "from"    => {type => "string", description => "For new: the resin it starts from; empty for default"},
            "data"    => {type => "string", description => "For new: the resin's fields as a JSON object, such as {\"name\":\"...\",\"resin\":\"...\",\"tds\":\"URL\",\"density_g_ml\":1.1,\"price_per_l\":30,\"families\":{\"elegoo-saturn-4\":{\"layers\":{\"0.05\":{\"exposure_s\":2.5}},\"bottom\":{\"layers\":5,\"exposure_s\":35}}}}. Only values the datasheet gives; the rest comes from the base"},
            "replace" => {type => "string", description => "For new: yes to overwrite a profile with that id; empty for no"},
            "path"    => {type => "string", description => "For datasheet: the data sheet in the workspace, a .pdf or its text (such as slices/tds/NAME.pdf)"},
            "url"     => {type => "string", description => "For datasheet: the URL it was fetched from (kept as the profile's source); empty for none"},
        },
        required => [],
        available => sub {tools::_stl2goo() ? 1 : 0},
    },
    strength_check => {
        job => 1,
        timeout => 3600, # AI_STRENGTH_CHECK_TIMEOUT: the default cell size takes minutes, as slice_export
        description => "how strong a printed part is in use: linear static stress and safety factors of a part under the loads it will carry (a hook with a bag on it), not during the print. Give the .stl, where the part is held (fix: a side -x +x -y +y -z +z, or box:x0,y0,z0,x1,y1,z1 in the model's mm) and each load (load: WHERE=FX,FY,FZ in newtons, the total for that place; 1 kg hanging is about 9.81 N; -z is down only when the part is used in the orientation of the file). Give the resin's profile id or strength_mpa from its datasheet; never invent a material value: without a strength there is no safety factor, and then say it is unknown and ask for the resin or its datasheet. Show the user report.html and setup.png first: orange is held, purple is loaded; ask whether that is right before you trust a number. Then safety.ok: true, false or null (null means cannot tell, not ok); quote safety.checked when it is not null, else safety.governing; pass on safety.note and risks. Static loads only: no impact, fatigue, creep, heat or air pressure; about 30 % at best. Never tell the user a part is safe for people or for lifting. It changes nothing in the model",
        syntax => "///STRENGTH_CHECK_af7e+EO_41d1+EO_d373+EO_b729+EO_ac0e+EO_634f+EO_7084+EO_2359+EO_044d+EO_e86a+EO_1efe+EO_8a83+EO_586a+EO_a779+EO_ace4+EO_eafd\n{{stl}}\nEO_41d1[LENGTH({{stl}})]\n{{fix}}\nEO_d373[LENGTH({{fix}})]\n{{load}}\nEO_b729[LENGTH({{load}})]\n{{name}}\nEO_ac0e[LENGTH({{name}})]\n{{notes}}\nEO_634f[LENGTH({{notes}})]\n{{resin}}\nEO_7084[LENGTH({{resin}})]\n{{strength_mpa}}\nEO_2359[LENGTH({{strength_mpa}})]\n{{elongation_pct}}\nEO_044d[LENGTH({{elongation_pct}})]\n{{modulus_mpa}}\nEO_e86a[LENGTH({{modulus_mpa}})]\n{{nu}}\nEO_1efe[LENGTH({{nu}})]\n{{safety}}\nEO_8a83[LENGTH({{safety}})]\n{{layer_dir}}\nEO_586a[LENGTH({{layer_dir}})]\n{{interlayer}}\nEO_a779[LENGTH({{interlayer}})]\n{{cell}}\nEO_ace4[LENGTH({{cell}})]\n{{scale}}\nEO_eafd[LENGTH({{scale}})]\nSTRENGTH_CHECK_af7e",
        properties  => {
            "stl"            => {type => "string", description => "The .stl file of the part, in the workspace"},
            "fix"            => {type => "string", description => "Where the part is held, one per line: a side (-x +x -y +y -z +z) or box:x0,y0,z0,x1,y1,z1 in the model's mm"},
            "load"           => {type => "string", description => "The loads, one per line: WHERE=FX,FY,FZ in newtons, the total for that place (WHERE as for fix). 1 kg hanging is about 9.81 N; -z is down only when the part is used in the file's orientation"},
            "name"           => {type => "string", description => "The folder under strength/ (letters, digits, . _ -, up to 64); empty for the file's name. Each part its own name"},
            "notes"          => {type => "string", description => "Your reading of the request, in a few sentences, shown in the report as your words (at most 2000 characters)"},
            "resin"          => {type => "string", description => "The resin profile id, such as default: its strength and elongation are used; empty for none"},
            "strength_mpa"   => {type => "string", description => "The tensile strength of the material in MPa, from its datasheet; empty when the resin gives it. Never guess it"},
            "elongation_pct" => {type => "string", description => "The elongation at break in %, from the datasheet; empty when the resin gives it"},
            "modulus_mpa"    => {type => "string", description => "The tensile modulus in MPa, from the datasheet; empty when the resin gives it"},
            "nu"             => {type => "string", description => "Poisson's ratio; empty for 0.35"},
            "safety"         => {type => "string", description => "The safety factor wanted; empty for 2.5"},
            "layer_dir"      => {type => "string", description => "The print's layer direction in the model's axes, X,Y,Z; empty for 0,0,1"},
            "interlayer"     => {type => "string", description => "The strength between layers as a fraction of the strength within a layer; empty for 0.7"},
            "cell"           => {type => "string", description => "The cell size in mm, 0.05 to 5; empty for the default (minutes for a large part)"},
            "scale"          => {type => "string", description => "A factor from the file's units to mm, 0.001 to 1000 (25.4 for inches); empty for 1"},
        },
        required => ["stl", "fix", "load"],
        available => sub {tools::_strength() ? 1 : 0},
    },
    qr_decode => {
        description => "read the QR codes in a picture of the workspace (PNG, JPEG, GIF, BMP or TIFF): the text each code holds, one per line. A picture with no QR code is an error. A small or blurred one can be read after a convert to a bigger size, or to gray",
        syntax => "///QR_DECODE_3b1e+EO_5a0c\n{{input}}\nEO_5a0c[LENGTH({{input}})]\nQR_DECODE_3b1e",
        properties  => {
            "input" => {type => "string", description => "The picture file in the workspace"},
        },
        required => ["input"],
        # only where the zbarimg program (the zbar tools) is installed
        available => sub {tools::_program('zbarimg') ? 1 : 0},
    },
    qr_encode => {
        description => "write a text as a QR code: a PNG file in the workspace, which the page shows. The size is the pixels of each square of the code, from 1 to 32 (8 by default). The level is the error correction: L, M (the default), Q or H; the higher, the more of the code can be lost, and the bigger the code. A text of up to about 2900 bytes fits at level L, less at the higher levels",
        syntax => "///QR_ENCODE_9d42+EO_6f21+EO_8e47+EO_2d9b+EO_c306\n{{text}}\nEO_6f21[LENGTH({{text}})]\n{{output}}\nEO_8e47[LENGTH({{output}})]\n{{size}}\nEO_2d9b[LENGTH({{size}})]\n{{level}}\nEO_c306[LENGTH({{level}})]\nQR_ENCODE_9d42",
        properties  => {
            "text"   => {type => "string", description => "What the code holds: a text, a link, a number"},
            "output" => {type => "string", description => "The file to write in the workspace; its name ends in .png. Empty for qr.png; a name already taken gets the next free one"},
            "size"   => {type => "string", description => "Pixels per square, from 1 to 32; empty for 8"},
            "level"  => {type => "string", description => "Error correction: L, M, Q or H; empty for M"},
        },
        required => ["text"],
        # only where the qrencode program is installed
        available => sub {tools::_program('qrencode') ? 1 : 0},
    },
    ocr => {
        job => sub {_ocr_is_job(@_)}, # a slow tool when the model reads (a job of the service); tesseract runs at once
        description => "read the text in a picture of the workspace (PNG, JPEG, GIF, WebP, BMP or TIFF; the first frame of a GIF, WebP, BMP or TIFF) with the OCR model of the server: it reads scans, photos, handwriting and tables, the text in order, and answers the tables in Markdown or HTML. Use it whenever the user wants the text of a picture, also of one that came with the message. The prompt says what to extract (for example: only the table; empty for all the text). The model is a job: the text comes into the chat when it is done. Tesseract (engine tesseract) is quick and for plain printed text: its language (a name such as eng, the default, nld, deu or fra, or several joined with +, such as eng+nld) and page mode (0 to 13: 3, the default, finds the layout itself; 6 is one block of text, 7 one line, 11 scattered text) apply to it only. The engine: model, tesseract, or empty for the model when the server has one, else Tesseract",
        syntax => "///OCR_b8e4+EO_1d7a+EO_9f3c+EO_e25b+EO_4b7e+EO_a1c9+EO_c3f8+EO_5d2b\n{{input}}\nEO_1d7a[LENGTH({{input}})]\n{{language}}\nEO_9f3c[LENGTH({{language}})]\n{{mode}}\nEO_e25b[LENGTH({{mode}})]\n{{engine}}\nEO_4b7e[LENGTH({{engine}})]\n{{prompt}}\nEO_a1c9[LENGTH({{prompt}})]\n{{question}}\nEO_c3f8[LENGTH({{question}})]\n{{model}}\nEO_5d2b[LENGTH({{model}})]\nOCR_b8e4",
        properties  => {
            "input"    => {type => "string", description => "The picture file in the workspace"},
            "language" => {type => "string", description => "Tesseract only: the language, eng (the default), nld, deu or fra, or several joined with +, such as eng+nld"},
            "mode"     => {type => "string", description => "Tesseract only: the page mode, from 0 to 13; empty for 3"},
            "engine"   => {type => "string", description => "model (the server's OCR model), tesseract, or empty: the model when the server has one, else tesseract"},
            "prompt"   => {type => "string", description => "The model only: what to extract from the picture, at most 1000 characters; empty for all the text"},
            "question" => {type => "string", description => "The model only: what the user wants besides the text itself, in the user's words (translate it to English, the total of the receipt, a summary). You are asked that when the text is there. Empty when the user only wants the text written out: it is shown to the user as it is, and that is the answer"},
            "model"    => {type => "string", description => "The OCR model that reads, when the user names one (a part of its name will do, such as surya or nanonets); empty for the user's own choice in the settings, else the server's first"},
        },
        required => ["input"],
        # with the OCR model (AI_OCR_URL, or AI_IMAGE_URL, and the flag AI_OCR), or with the tesseract program installed (its language data for the language asked for, too)
        available => sub {(tools::_program('tesseract') or (length(_ocr_base()) and ai::flag_allows('AI_OCR', 'ocr'))) ? 1 : 0},
    },
    theme => {
        description => "change the colours of the web interface to one of: ".join(', ', @THEMES)
            .". A look only, for fun or for reading; nothing else changes. Only in the web interface",
        syntax => "///THEME_5c2e+EO_9a71\n{{name}}\nEO_9a71[LENGTH({{name}})]\nTHEME_5c2e",
        properties  => {
            "name" => {type => "string", enum => [@THEMES], description => "One of the names"},
        },
        required => ["name"],
        # a look of the web page: the terminal has none, and a sub-agent is not asked
        available => sub {($EVENT_SINK and !$IN_AGENT) ? 1 : 0},
    },
    thinking => {
        description => "set how long you think before you answer, from your next request on (the next steps of this answer too): "
            ."off, low (a short budget), medium, high (the longest), or default (as configured). It stays for this session until you "
            ."or the user change it, and the user sees it. Think more for a hard problem, less for a quick question",
        syntax => "///THINKING_4b1e+EO_c58d\n{{level}}\nEO_c58d[LENGTH({{level}})]\nTHINKING_4b1e",
        properties  => {
            "level" => {type => "string", enum => [qw(off low medium high default)], description => "The level"},
        },
        required => ["level"],
        # the session's setting: a sub-agent does not change the one of the chat it works for
        available => sub {$IN_AGENT ? 0 : 1},
    },
    rename_session => {
        description => "rename this session (its name in the web interface's list). It is done when this answer is over, not at once. Only in the web interface",
        syntax => "///RENAME_SESSION_8f2c+EO_6e3a\n{{name}}\nEO_6e3a[LENGTH({{name}})]\nRENAME_SESSION_8f2c",
        properties  => {
            "name" => {type => "string", description => "The new name: no spaces, use '-' or '_' (e.g. test-session); letters, digits, '.', '_' or '-', starting with a letter, a digit or '_'; not the name of another session"},
        },
        required => ["name"],
        # the page's list is the master's: a sub-agent does not rename the session it works in
        available => sub {($EVENT_SINK and !$IN_AGENT) ? 1 : 0},
    },
    list_sessions => {
        description => "list the sessions of this session's project (the newest first), with their age and the first thing said in each; this one is marked. Give a filter, a regular expression for the names, to narrow it. Only in the web interface",
        syntax => "///LIST_SESSIONS_3b7d+EO_0e8a\n{{filter}}\nEO_0e8a[LENGTH({{filter}})]\nLIST_SESSIONS_3b7d",
        properties  => {
            "filter" => {type => "string", description => "A regular expression for the names; empty for all"},
        },
        required => [],
        available => sub {($EVENT_SINK and !$IN_AGENT) ? 1 : 0},
    },
    create_session => {
        description => "make an empty session in this session's project, for a new topic; switch_session goes to it in a later answer. Give a name (letters, digits, '.', '_' or '-', not the name of another session), or leave it empty for a generated one. Only in the web interface",
        syntax => "///CREATE_SESSION_9d4e+EO_b7c2\n{{name}}\nEO_b7c2[LENGTH({{name}})]\nCREATE_SESSION_9d4e",
        properties  => {
            "name" => {type => "string", description => "The name of the new session: no spaces, use '-' or '_' (e.g. test-session); empty for a generated one"},
        },
        required => [],
        available => sub {($EVENT_SINK and !$IN_AGENT) ? 1 : 0},
    },
    switch_session => {
        description => "switch the page to another session of this project (one listed by list_sessions). It is done when this answer is over, not at once. Only in the web interface",
        syntax => "///SWITCH_SESSION_5a1f+EO_9c3b\n{{name}}\nEO_9c3b[LENGTH({{name}})]\nSWITCH_SESSION_5a1f",
        properties  => {
            "name" => {type => "string", description => "The name of the session, as list_sessions shows it (names have no spaces)"},
        },
        required => ["name"],
        available => sub {($EVENT_SINK and !$IN_AGENT) ? 1 : 0},
    },
    models => {
        description => "list the models the provider of this chat has (all of them, page by page), with the context size when it is known, the current one marked. Give a filter, a regular expression for the ids or the kinds (chat, image, speech, embedding, 3d, ...), to narrow it: the lists are long. Use it to find a model by name, then switch with model",
        syntax => "///MODELS_3c9a+EO_6d0f\n{{filter}}\nEO_6d0f[LENGTH({{filter}})]\nMODELS_3c9a",
        properties  => {
            "filter" => {type => "string", description => "A regular expression for the model ids; empty for all"},
        },
        required => [],
        # a sub-agent cannot wait for the list, and does not switch the model
        available => sub {$ai::IN_AGENT ? 0 : 1},
    },
    model => {
        description => "switch the model of this chat to another one the provider has: give its id exactly, as models lists it. The next answer comes from that model; the conversation is kept",
        syntax => "///MODEL_7e21+EO_4a19\n{{id}}\nEO_4a19[LENGTH({{id}})]\nMODEL_7e21",
        properties  => {
            "id" => {type => "string", description => "The id of the model, as models lists it"},
        },
        required => ["id"],
        available => sub {$ai::IN_AGENT ? 0 : 1},
    },
    devel => {
        description => "find what a development language has installed, with versions, when you do not know the exact name: perl (modules: a filter is required, a regular expression for the module names), python (packages), lua (rocks), c and c++ (compilers, and libraries known to pkg-config), bash (the common tools on the PATH). Filters are regular expressions for the names; at most 40 lines come back. If you know the module name, run perl -MName -e 'print \$Name::VERSION' instead",
        syntax => "///DEVEL_9c3e+EO_5b7a+EO_e21d\n{{language}}\nEO_5b7a[LENGTH({{language}})]\n{{filter}}\nEO_e21d[LENGTH({{filter}})]\nDEVEL_9c3e",
        properties  => {
            "language" => {type => "string", description => "perl, python, lua, c or bash"},
            "filter"   => {type => "string", description => "A regular expression for the names; empty for all"},
        },
        required => ["language"],
    },
    calc => {
        description => "a scientific calculator: work out arithmetic exactly instead of in your head. One expression, or several separated by ; or new lines, with name = expr to keep a value for the next ones. Operators + - * / % ^ (or **), brackets, n! for a factorial; functions sqrt cbrt exp ln log(x) (base 10) log(x, base) log2 log10 sin cos tan asin acos atan atan2(y, x) sinh cosh tanh asinh acosh atanh abs floor ceil round(x) round(x, digits) trunc sign min max sum mean median stdev (of a sample) var hypot pow fact ncr npr gcd lcm; constants pi e tau phi. No units: convert them in the expression. Each result has 15 significant digits",
        syntax => "///CALC_3e9a+EO_a71c+EO_5d2b\n{{expression}}\nEO_a71c[LENGTH({{expression}})]\n{{angles}}\nEO_5d2b[LENGTH({{angles}})]\nCALC_3e9a",
        properties  => {
            "expression" => {type => "string", description => "What to work out, such as (2.5 * 1.08^3) / 7 or r = 12.5; pi * r^2"},
            "angles"     => {type => "string", description => "deg for the trigonometric functions in degrees; empty for radians"},
        },
        required => ["expression"],
    },
    datetime => {
        description => "the current date and time: the weekday, the date and the clock with its time zone, and the same in UTC. The clock is in the user's time zone when one is set, else this machine's. Give zone to see the time in another zone too. Give time (YYYY-MM-DD HH:MM) with from (the zone it is read in, the user's zone when empty) to convert a clock time: the answer is in zone, else the user's zone, and in UTC. Ask it for anything about today, the date or the time: the system prompt does not say them, and a date you know can be out of date",
        syntax => "///DATETIME_4b8e+EO_6d1a+EO_b842+EO_0f9c\n{{zone}}\nEO_6d1a[LENGTH({{zone}})]\n{{time}}\nEO_b842[LENGTH({{time}})]\n{{from}}\nEO_0f9c[LENGTH({{from}})]\nDATETIME_4b8e",
        properties  => {
            "zone" => {type => "string", description => "An IANA time zone to show the time in too, such as America/New_York; empty for none"},
            "time" => {type => "string", description => "A clock time to convert, as YYYY-MM-DD HH:MM (seconds optional); empty for none"},
            "from" => {type => "string", description => "The IANA time zone the time is read in, such as Europe/Amsterdam; empty for the user's zone"},
        },
        required => [],
    },
    location => {
        description => "the location the user set in the page's settings: the place (a city and its position), the time zone and the units (temperatures, measures). Ask it when the user asks where they are or what their place or time zone is, and before an answer that depends on the place (the weather, the local time, the nearest shop). Nothing is looked up: it tells what the user set, and says so when they set nothing",
        syntax => "///LOCATION_c7e1\nLOCATION_c7e1",
        properties  => {},
        required => [],
    },
    remote_list => {
        description => "the devices of this account that call in (remote agents): which are connected, and the tools each one offers. A remote_call runs one of these tools on its machine. Ask it before a remote_call: the agents and their tools come and go",
        syntax => "///REMOTE_LIST_9c41\nREMOTE_LIST_9c41",
        properties  => {},
        required => [],
        # only in the web interface, for a project of an account, with a broker to ask
        # with the helpers, the helpers tool lists the machines and their typed tools: one tool for one question
        available => sub {(_remote_available() and !$ai::HELPERS) ? 1 : 0},
    },
    remote_call => {
        description => "run one of the fixed tools a remote agent announced (remote_list or helpers shows them; most agents have none): it runs on that machine with the arguments given, and its output is the result. For any other work on a machine give a task to a helper. The arguments are a JSON object with the names and types that remote_list gives, for example {\"name\": \"x\"}; empty for none. The agent checks the arguments again, so a refused one says what is wrong with it",
        syntax => "///REMOTE_CALL_b72e+EO_5d0b+EO_e8a7+EO_3f19\n{{agent}}\nEO_5d0b[LENGTH({{agent}})]\n{{tool}}\nEO_e8a7[LENGTH({{tool}})]\n{{arguments}}\nEO_3f19[LENGTH({{arguments}})]\nREMOTE_CALL_b72e",
        properties  => {
            "agent"     => {type => "string", description => "the agent's name, as remote_list shows it"},
            "tool"      => {type => "string", description => "the tool's name, as remote_list shows it"},
            "arguments" => {type => "string", description => "a JSON object of the tool's arguments, for example {\"name\": \"x\"}; empty for none"},
        },
        required => ["agent", "tool"],
        available => sub {_remote_available() ? 1 : 0},
    },
    helper => {
        job => 1, # a job (package jobs): the call answers at once, the helper's report is the result when it is done
        description => $HELPER_TEXT,
        syntax => "///HELPER_3e8a+EO_6a1c+EO_0b7f+EO_d25e+EO_5b9f\n{{name}}\nEO_6a1c[LENGTH({{name}})]\n{{task}}\nEO_0b7f[LENGTH({{task}})]\n{{machine}}\nEO_d25e[LENGTH({{machine}})]\n{{files}}\nEO_5b9f[LENGTH({{files}})]\nHELPER_3e8a",
        properties  => {
            "name"    => {type => "string", description => "The helper's name: letters, digits, - or _, for example builds. The same name is the same helper with its history"},
            "task"    => {type => "string", description => "What the helper does, in full: the repository, the commands, what to report"},
            "machine" => {type => "string", description => "Optional: this server, or an agent's name (or a unique part of it, or a tag). Empty when the helper keeps its machine"},
            "files"   => {type => "string", description => "Files of this project the helper needs, comma separated paths (for example docs/spec.pdf, data.csv); empty for none. They are sent before the helper starts"},
        },
        required => ["name", "task"],
        # only in the web interface, for a chat of an account's project, and not from a helper
        available => sub {($ai::HELPERS and !$ai::IN_AGENT and $ai::IS_HELPER eq '') ? 1 : 0},
    },
    restart_agent => {
        job => 1, # a job (package jobs): the call answers when the agent is back (or refuses at once)
        description => "restart the agent program on a machine of the user (not this server, and not the machine itself): for example after its image was updated, or when it misbehaves. Use it only when the user asks for it. With update yes the machine fetches the newest version and rebuilds the agent's image first (it takes minutes). A session or helper that runs there is ended by a restart, unless force is yes: then a busy agent is restarted anyway",
        syntax => "///RESTART_AGENT_6d2a+EO_1a4c+EO_7e90+EO_c3b2\n{{machine}}\nEO_1a4c[LENGTH({{machine}})]\n{{force}}\nEO_7e90[LENGTH({{force}})]\n{{update}}\nEO_c3b2[LENGTH({{update}})]\nRESTART_AGENT_6d2a",
        properties  => {
            "machine" => {type => "string", description => "Optional: an agent's name (or a unique part of it, or a tag). Empty: the agent this chat runs on, else the one connected agent"},
            "force"   => {type => "string", description => "yes to restart it even while a session or a helper runs there; empty for no"},
            "update"  => {type => "string", description => "yes: the machine fetches the newest version and rebuilds the agent's image first; empty for no"},
        },
        required => [],
        # the same as the helper tool: in the web interface, for a chat of an account's project, and not from a helper
        available => sub {($ai::HELPERS and !$ai::IN_AGENT and $ai::IS_HELPER eq '') ? 1 : 0},
    },
    helpers => {
        description => "look up, without giving any work: which machines are connected and what they have, and what each helper is doing or did before (its state, last task and report). With a name: its last three tasks with their reports, for a question about what it found or why something failed. With a search text too: the lines of its history that contain the text. To have something done, call helper directly, not this first",
        syntax => "///HELPERS_c41d+EO_9f02+EO_4b6e\n{{name}}\nEO_9f02[LENGTH({{name}})]\n{{search}}\nEO_4b6e[LENGTH({{search}})]\nHELPERS_c41d",
        properties  => {
            "name"   => {type => "string", description => "A helper's name, as the helper tool took it; empty for the list of machines and helpers"},
            "search" => {type => "string", description => "Text to find in the helper's history (not case sensitive); empty for its last tasks"},
        },
        required => [],
        available => sub {($ai::HELPERS and !$ai::IN_AGENT and $ai::IS_HELPER eq '') ? 1 : 0},
    },
    };

    # derive from the syntax: the tag (BASH_7c48, also the name of the sub that
    # implements the tool) and the sentinels that close each argument
    my @tags;
    foreach my $t (values %{$tools::TOOLS}){
        my ($header) = split m/\n/, $t->{syntax};
        my ($tag, @sentinels) = split m/\+/, $header =~ s/^\/\/\///r;
        $t->{tag}       = $tag;
        $t->{sentinels} = \@sentinels;
        push @tags, quotemeta($tag);
    }
    # a tool call starts with its header line: $1 the tag, $2 the sentinels
    # the /// is optional, and so is a code fence before the header: a model that
    # writes its call in a fence gets it run, not dropped
    $TOOLS_RX = '^[ \t]*(?:`{3}[^\n]*\n[ \t]*)?(?:///)?('.join('|', sort @tags).')((?:\+\w+)*)[ \t]*\n';
}

sub rx {
    $TOOLS_RX;
}

# the arguments of a tool, in the order of its syntax: {{path}}, {{content}}, ...
sub arg_names {
    my ($t) = @_;
    # each argument shows up twice in a syntax (its length in a sentinel, then
    # its text): keep the first place of each, in order
    my (%seen, @names);
    while ($t->{syntax} =~ m/\{\{(\w+)\}\}/g){
        push @names, $1 unless $seen{$1}++;
    }
    return @names;
}

# the tools as the API takes them natively (OpenAI style "tools" of a request):
# the same names and descriptions as the text syntax, sorted so that the
# request stays the same from one call to the next
sub native_list {
    my (%o) = @_;
    my %exclude = map {($_ => 1)} @{$o{exclude} // []};
    my %only = map {($_ => 1)} @{$o{only} // []}; # only these, when given
    my @list;
    foreach my $k (sort keys %$TOOLS){
        next if $exclude{$k} or !available($k) or (%only and !$only{$k});
        my $t = $TOOLS->{$k};
        push @list, {type => 'function', function => {
            name        => $k,
            description => $t->{description},
            parameters  => {
                type       => 'object',
                properties => $t->{properties},
                required   => $t->{required} // [],
            },
        }};
    }
    return \@list;
}

# the arguments (an arrayref, bytes, in the order of the syntax) of a native
# call, from its JSON arguments; undef when they do not fit the tool
sub native_args {
    my ($name, $json) = @_;
    my $t = $TOOLS->{lc $name} or return;
    my $in = eval {$::JSON->decode(length($json // '') ? $json : '{}')};
    return unless ref($in) eq 'HASH';
    my %required = map {($_ => 1)} @{$t->{required} // []};
    my @args;
    foreach my $a (arg_names($t)){
        my $v = $in->{$a};
        # a JSON boolean where the schema asks for a string (a model writes false, not "false"): the words the schema names
        $v = $v ? 'true' : 'false' if ref($v) =~ m/Boolean\z/;
        if(!defined $v or ref($v)){
            return if $required{$a};
            $v = '';
        }
        push @args, ai::to_bytes("$v");
    }
    return \@args;
}

# is a tool there to be used (and to be told about in the prompt)
sub available {
    my ($name) = @_;
    my $t = $TOOLS->{$name}
        or return 0;
    return $t->{available} ? ($t->{available}->() ? 1 : 0) : 1;
}

our $ASYNC; # true: _run hands back a job for the event loop instead of waiting
our $RUNNING; # the tool whose handler runs (execute_tool's job, execute_tool_async): the time limit of its children

# The seconds a forked child of the tool may run (0: no limit). A job tool (job => 1) runs in the background, so
# its children have the tool's own limit: AI_<TOOL>_TIMEOUT, else the row's timeout, else AI_TOOL_TIMEOUT. Any
# other tool (bash, perl, grep) has AI_TOOL_TIMEOUT (120 s by default).
sub tool_timeout {
    my ($name) = @_;
    my $default = $::ORIG_ENV{AI_TOOL_TIMEOUT} // 120;
    my $t = defined $name ? $TOOLS->{$name} : undef;
    return $default unless $t and $t->{job};
    my $env = $::ORIG_ENV{'AI_'.uc($name).'_TIMEOUT'};
    return 0 + $env if defined $env and $env =~ m/\A\d+(?:\.\d+)?\z/;
    return $t->{timeout} // $default;
}

# Run a worker in a fork, give back its output. Dies with the reason and the
# output so far when it did not end well. Options: cleanup (a sub, called when
# the child is gone), filter (a sub: the output as the tool keeps it), exit_ok (exit codes besides 0 that are fine), timeout
# (seconds, 0 for no limit; else tool_timeout() of the tool that runs).
# With $ASYNC nothing is started: the job comes back, see execute_tool_async.
sub _run {
    my ($worker_sub, %o) = @_;
    my $timeout = $o{timeout} // tool_timeout($RUNNING);
    my $finish = sub {
        my ($out, $exit, $sig, $why) = @_;
        $o{cleanup}->() if $o{cleanup};
        $out = $o{filter}->($out) if $o{filter};
        return $out unless $why or $sig or ($exit and !grep {$exit == $_} @{$o{exit_ok} // []});
        $out =~ s/\n\z//;
        die "$why, output: $out\n" if $why;
        die "killed by signal $sig, output: $out\n" if $sig;
        die "exit code: $exit, output: $out\n";
    };
    return bless({worker => $worker_sub, timeout => $timeout, finish => $finish}, 'tools::job')
        if $ASYNC;
    return &{$finish}(utils::fork_run($worker_sub, timeout => $timeout));
}

# An HTTP request of a tool, in the event loop: waited for by the main agent,
# a job for a sub-agent (like _run for children). $finish gets the request
# when it is over and returns the result or dies. Web tools have their own
# proxy (utils::proxy_for('web')), not the one of the LLM API.
sub _http {
    my ($finish, %req) = @_;
    $req{proxy}   = utils::proxy_for('web') // '' unless exists $req{proxy};
    $req{timeout} //= $::ORIG_ENV{AI_WEB_TIMEOUT} // 30;
    $req{connect_timeout} //= 10;
    $req{follow}  //= 5;
    $req{max_size} //= $::ORIG_ENV{AI_WEB_MAX_SIZE} // 2_000_000;
    $req{headers} //= [
        "User-Agent: ".($::ORIG_ENV{AI_WEB_USER_AGENT} // "Mozilla/5.0 (compatible; aicli)"),
        "Accept: text/html,application/xhtml+xml,application/json,text/plain;q=0.9,*/*;q=0.5",
        "Accept-Language: ".($::ORIG_ENV{AI_WEB_LANGUAGE} // "en"),
    ];
    my $transfer; # the request once it is started: a job's cancel stops it (its connection is closed)
    my $start = sub {
        my ($done) = @_;
        $transfer = loop::http(%req, on_done => $done);
    };
    return bless({start => $start, finish => $finish, cancel => sub { loop::http_abort($transfer, 'cancelled') }}, 'tools::job')
        if $ASYNC;
    my ($over, $r);
    &{$start}(sub {($r, $over) = ($_[0], 1)});
    loop::run(sub {$over});
    return &{$finish}($r);
}

# what went wrong with a web request, dies; a body cut at max_size is fine
sub _http_check {
    my ($r) = @_;
    return if !defined $r->{error} or $r->{too_big};
    # a body the service or its web server (nginx: client_max_body_size) does not take: the size, not nginx's page
    die sprintf("the service refused the request as too large (HTTP 413): %.1f MB were sent, more than the service or the web"
        ." server in front of it takes (nginx: client_max_body_size)\n", length($r->{data} // '') / 1e6)
        if ($r->{code} // 0) == 413;
    my $body = $r->{body} // '';
    $body =~ s/\s+/ /g;
    die "$r->{error}".($r->{code} ? "" : " ($r->{url})").(length($body) ? ": ".substr($body, 0, 300) : "")."\n";
}

# fetch: a page of the web as text
sub fetch_6e1b {
    my ($t_args) = @_;
    my $url = utils::trim($t_args->[0] // '');
    my $out = utils::trim($t_args->[1] // '');
    $url = "https://$url" if $url =~ m{^[\w.-]+\.[a-z]{2,}(?:[/:?]|$)}i and $url !~ m{^\w+://};
    die "need an http or https URL\n" unless $url =~ m{^https?://[^\s/]+}i and $url !~ m/\s/;
    return _fetch_save($url, $out) if length $out;
    return _http(sub {
        my ($r) = @_;
        _http_check($r);
        my $type = $r->{headers}{'content-type'} // '';
        die "not a text: $type\n"
            if $type =~ m{^\s*(?:image|audio|video|font)/|application/(?:octet-stream|pdf|zip|gzip|x-tar)}i;
        my $body = $r->{body};
        $body = ai::html_to_text($body, $type)
            if $type =~ m/html/i or (!length($type) and $body =~ m/\A\s*<(?:!doctype|html)\b/i);
        # the text is cut at AI_WEB_MAX_TEXT bytes, its head kept: a page stays in the chat, and a large one makes each turn's
        # prefill long (the context is reused, but the page is prefilled once, and again when the model changes)
        my $max = $::ORIG_ENV{AI_WEB_MAX_TEXT} // 20000;
        if($max and length($body) > $max){
            my $head = substr($body, 0, $max);
            $head =~ s/[ \t\n]+[^ \t\n]{0,200}\z//;  # at a space: not in a word, nor in the bytes of a character
            return "URL: $r->{url_final}\n\n$head\n[... cut here: ".(length($body) - length($head))
                .($r->{too_big} ? " or more" : "")." bytes of the page's text are left out (AI_WEB_MAX_TEXT) ...]\n";
        }
        return "URL: $r->{url_final}\n\n$body"
            .($r->{too_big} ? "\n[... cut here, there is more than $r->{max_size} bytes ...]\n" : "");
    }, url => $url);
}

# fetch with output: the file saved whole in the workspace, a PDF or a text only (application/pdf, text/*, and
# application/octet-stream for a URL whose path ends in .pdf: some CDNs serve PDFs so). AI_WEB_SAVE_MAX (20 MB) is its
# limit: a body cut there is an error, never a partial file. The name is checked before the request; a name taken by the
# end gets the next free one (free_name), the old content of a file it replaces would go to the undo journal (_write_whole)
sub _fetch_save {
    my ($url, $out) = @_;
    my $dest = _path($out);
    die "can not write $dest: it is a link or a directory\n" if -l $dest or -d $dest;
    my $max = $::ORIG_ENV{AI_WEB_SAVE_MAX} // 20_000_000;
    die "AI_WEB_SAVE_MAX is a number of bytes: $max\n" unless $max =~ m/\A\d+\z/ and $max > 0;
    return _http(sub {
        my ($r) = @_;
        die "the file is larger than AI_WEB_SAVE_MAX ($max bytes), nothing saved: $url\n" if $r->{too_big};
        _http_check($r);
        my $type = $r->{headers}{'content-type'} // '';
        my ($mime) = lc($type) =~ m{\A\s*([^;\s]+)};
        $mime //= '';
        my ($path) = ($r->{url_final} // $url) =~ m{\A\w+://[^/?#]*([^?#]*)};
        my $pdf = $mime eq 'application/pdf' || ($mime eq 'application/octet-stream' && ($path // '') =~ m/\.pdf\z/i);
        die "not a PDF or a text, nothing saved: ".(length $type ? $type : 'no content type')."\n" unless $pdf or $mime =~ m{\Atext/};
        my $body = $r->{body} // '';
        die "the answer is no PDF (it does not start with %PDF-), nothing saved\n" if $pdf and substr($body, 0, 5) ne '%PDF-';
        my $to = _path(free_name($out));
        die "can not write $to: it is a link or a directory\n" if -l $to or -d $to;
        my ($dir) = $to =~ m{\A(.*)/[^/]*\z}s;
        if(length($dir // '') and !-d $dir){
            utils::load_cpan("File::Path");
            File::Path::make_path($dir, {error => \my $e});
            die "cannot make the folder $dir\n" unless -d $dir;
        }
        _write_whole($to, $body, 'fetch', $to);
        return "wrote $to: ".($pdf ? 'a PDF' : $mime).", ".length($body)." bytes from $r->{url_final}\n";
    }, url => $url, max_size => $max);
}

# search: ask a SearXNG instance (AI_SEARXNG_URL), it must allow format=json.
# It is yours and near: no proxy, unless AI_SEARXNG_PROXY says so.
sub search_d4a7 {
    my ($t_args) = @_;
    my $query = utils::trim($t_args->[0] // '') =~ s/\s+/ /gr;
    die "no query\n" unless length($query);
    my $base = $::ORIG_ENV{AI_SEARXNG_URL} // '';
    die "no search engine is set up (AI_SEARXNG_URL)\n" unless length($base);
    $base =~ s{/+\z}{};
    $base =~ s{/search\z}{};
    my $proxy = $::ORIG_ENV{AI_SEARXNG_PROXY} // '';
    $proxy = '' if $proxy =~ m/^(?:none|off|direct|no)$/i;
    my $max = $::ORIG_ENV{AI_SEARCH_RESULTS} // 8;
    my $q = $query =~ s/([^A-Za-z0-9_.~-])/sprintf("%%%02X", ord($1))/ger;
    return _http(sub {
        my ($r) = @_;
        die "the search engine refuses format=json, enable it in the SearXNG settings (search: formats: [html, json])\n"
            if $r->{code} == 403;
        _http_check($r);
        my $data = eval {JSON::XS->new->utf8->decode($r->{body})};
        die "the search engine did not answer with JSON\n" unless ref($data) eq 'HASH';
        my @results = grep {ref($_) eq 'HASH' and length($_->{url} // '')} @{$data->{results} // []};
        return "no results for: $query\n" unless @results;
        splice(@results, $max) if $max and @results > $max;
        my $n = 0;
        return join("\n", map {
            my ($title, $text) = map {($_ // '') =~ s/\s+/ /gr =~ s/^ | $//gr} $_->{title}, $_->{content};
            $text = substr($text, 0, 300)."..." if length($text) > 300;
            ai::to_bytes(++$n.". $title\n   $_->{url}\n".(length($text) ? "   $text\n" : ""));
        } @results);
    }, url => "$base/search?q=$q&format=json", proxy => $proxy, follow => 2,
       headers => ["Accept: application/json", "User-Agent: aicli"]);
}

# the name of the picture generate_image writes: the output, or image_<seed>.png (the seed as tool_seed gave it)
sub image_output {
    my ($out, $seed) = @_;
    return length($out // '') ? $out : 'image_'.(length($seed // '') ? $seed + 0 : 42).'.png';
}

# the name of the WAV speech writes: the output, or speech_<voice>.wav
sub speech_output {
    my ($out, $voice) = @_;
    return length($out // '') ? $out : 'speech_'.($voice // '').'.wav';
}

# the name of the WAV generate_audio writes: the output, or audio_<seed>.wav (the seed as tool_seed gave it)
sub audio_output {
    my ($out, $seed) = @_;
    return length($out // '') ? $out : 'audio_'.(length($seed // '') ? $seed + 0 : 0).'.wav';
}

# the name of the model generate_3d writes: the output, or the picture's name with the extension (glb or stl; model.glb when the
# picture's name has nothing left)
sub model3d_output {
    my ($out, $input, $ext) = @_;
    return $out if length($out // '');
    (my $stem = $input // '') =~ s{\A.*/}{};
    $stem =~ s/\.[^.]*\z//;
    return (length($stem) ? $stem : 'model').'.'.($ext // 'glb');
}

# the tools that write a file as a whole, and the argument that names it
our %WRITES = (write => 'path', fetch => 'output', convert => 'output', generate_image => 'output', speech => 'output', generate_audio => 'output', qr_encode => 'output', generate_3d => 'output');

# The workspace file a call of these tools wrote, relative to the workspace $base. undef when the call
# names no file, or the file is not there (outside the workspace, or gone). What the page offers for
# download (and shows, for a picture). A generated file's name is the one its result gives ("wrote
# NAME: ..."), since a name already taken gets another (see free_name); the others are the arguments.
our %NAMED_BY_RESULT = (fetch => 1, generate_image => 1, speech => 1, generate_audio => 1, convert => 1, qr_encode => 1, generate_3d => 1);

# the version of a workspace file, for the page's address of it: a changed file gets a new address, so
# the browser does not keep showing the old picture
sub file_version {
    my ($base, $rel) = @_;
    return '' unless length($base // '') and length($rel // '');
    my @st = stat("$base/$rel");
    return @st ? "$st[9]-$st[7]" : '';
}

# the files a bash call made: the "[aicli file] NAME" lines that handle_llm_response adds to its result
# (the model sees them as well)
sub result_files {
    my ($r) = @_;
    return map {m/\A\[aicli file\] (.+)\z/ ? $1 : ()} split /\n/, ($r // '');
}

sub without_result_files {
    my ($r) = @_;
    (my $t = $r // '') =~ s/\n\[aicli file\] [^\n]*//g;
    return $t;
}

# The pictures and sounds of the workspace, not hidden, not links: {path => version}. Two scans tell the
# files a bash call changed (picture_changes). undef when there are too many files to look at.
our $PICTURES_MAX = 5000;
sub workspace_pictures {
    my ($base) = @_;
    return unless length($base // '');
    utils::load_cpan("File::Find");
    my (%now, $n, $many);
    $n = 0;
    File::Find::find({
        no_chdir   => 1,
        preprocess => sub { grep {!/\A\./} @_ },
        wanted     => sub {
            return if $many;
            if (++$n > $PICTURES_MAX) { $many = 1; return }
            return unless -f $_ and !-l $_ and $_ =~ m/\.(?:png|jpe?g|gif|webp|bmp|tiff?|wav|mp3|ogg)\z/i;
            (my $rel = $_) =~ s{\A\Q$base\E/}{};
            $now{$rel} = file_version($base, $rel);
        },
    }, $base);
    return if $many;
    return \%now;
}

# the picture and sound files that are new or changed between two scans (see workspace_pictures)
sub picture_changes {
    my ($before, $after) = @_;
    return () unless $before and $after;
    return grep {!defined $before->{$_} or $before->{$_} ne $after->{$_}} sort keys %$after;
}
sub offered_file {
    my ($k, $args, $base, $result) = @_;
    return unless $WRITES{$k} and ref($args) eq 'ARRAY' and length($base // '');
    my $t = $TOOLS->{$k} or return;
    my $file;
    if ($NAMED_BY_RESULT{$k}) {
        ($file) = ($result // '') =~ m/\Awrote (.+?): /;
    } else {
        my @names = arg_names($t);
        my %v;
        @v{@names} = map {utils::trim($_ // '')} @$args;
        $file = $v{$WRITES{$k}};
    }
    return _offer_rel($base, $file);
}

# a name offered on the page, relative to the workspace $base: where it really leads (_resolve: `..` and links), undef for
# none, a name out of the workspace (`..`, an absolute path elsewhere, a link out) or a name that is no file there
sub _offer_rel {
    my ($base, $file) = @_;
    return unless length($base // '') and length($file // '');
    utils::load_cpan("File::Spec");
    my $root = eval {_resolve($base)} // return;
    my $real = eval {_resolve(File::Spec->rel2abs($file, $base))} // return;
    my $rel = File::Spec->abs2rel($real, $root);
    return if $rel =~ m{\A\.\.(?:/|\z)} or $rel eq '.';
    return -f "$base/$rel" ? $rel : undef;
}

# Every file a call offers on the page, in order and each once: the one of offered_file, then each "[aicli file] NAME"
# line of its result (any tool may name files so; bash gets them from handle_llm_response), each checked as offered_file's
# (in the workspace, a file that is there)
sub offered_files {
    my ($k, $args, $base, $result) = @_;
    return () unless length($base // '');
    my (@files, %seen);
    for my $f ((eval {offered_file($k, $args, $base, $result)}), map {_offer_rel($base, utils::trim($_))} result_files($result)) {
        push @files, $f if defined $f and !$seen{$f}++;
    }
    return @files;
}

# The name a generated file is written under: the name asked for when no file of it is there, else the
# first free one of name-2.png, name-3.png, ... A picture made before is never replaced by a new one
# (the chat shows the earlier one, and it stays as it was).
sub free_name {
    my ($name) = @_;
    return $name unless -e $name or -l $name;
    my ($stem, $ext) = $name =~ m/\A(.*)(\.[^.\/]+)\z/s or return $name;
    for my $n (2 .. 9999) {
        my $try = "$stem-$n$ext";
        return $try unless -e $try or -l $try;
    }
    die "no free name next to $name\n";
}

# A file a tool writes whole: the old content goes to the undo journal first (_changing), the new
# bytes go to a temp name next to it, and replace the file only when all of them were written.
sub _write_whole {
    my ($path, $bytes, $tool, $name) = @_;
    (my $tmp = $path) =~ s{([^/]*)\z}{.aicli-$tool-$$-$1};
    my $ok = eval {
        open(my $fh, '>:raw', $tmp) or die "cannot write $name: $!\n";
        print {$fh} $bytes or die "cannot write $name: $!\n";
        close($fh) or die "cannot write $name: $!\n";
        _changing($path, $tool, undef, binary => 1);
        rename($tmp, $path) or die "cannot write $name: $!\n";
        1;
    };
    my $err = $@;
    unlink $tmp if -e $tmp;
    die $err unless $ok;
    return;
}

# The image service's LoRAs by model: {model => [{name, recipe}, ...]}, only the models that have some (GET /v1/models?kind=image)
sub _image_lora_list {
    my ($base) = @_;
    local $tools::ASYNC = 0;  # (asked at once, also from generate_image's job: a short GET of the service's model list)
    my $proxy = $::ORIG_ENV{AI_IMAGE_PROXY} // '';
    $proxy = '' if $proxy =~ m/^(?:none|off|direct|no)$/i;
    my $body = _http(sub { _http_check($_[0]); return $_[0]{body} // '' },
        url => "$base/v1/models?kind=image", proxy => $proxy, follow => 0, timeout => 30,
        headers => ["Accept: application/json", "User-Agent: aicli"]);
    my $list = eval { JSON::XS::decode_json($body) };
    die "the image service gave no model list\n" unless ref($list) eq 'HASH' and ref($list->{data}) eq 'ARRAY';
    my %loras;
    for my $m (grep {ref($_) eq 'HASH'} @{$list->{data}}) {
        next unless ref($m->{loras}) eq 'ARRAY' and @{$m->{loras}};
        $loras{$m->{id} // ''} = [grep {ref($_) eq 'HASH' and defined $_->{name}} @{$m->{loras}}];
    }
    return \%loras;
}

# generate_image's lora, read forgivingly (a small model writes the model's name, 'turbo', 'yes' or 'flux2-dev: turbo-comfyui' for
# it): an exact name of the model's LoRAs is taken as it is; else the part after a colon, a name that contains the word given or
# the word a name contains, and for 'turbo', 'yes', 'true' or the model's name, its one LoRA or its one turbo LoRA. Returns the
# LoRA (name, recipe); dies naming the LoRAs there are when none fits.
sub _image_lora_pick {
    my ($base, $model, $want) = @_;
    my @have = @{ _image_lora_list($base)->{$model} // [] };
    die "lora: $model has no LoRAs on this image service: leave lora empty\n" unless @have;
    my $w = lc $want;
    $w =~ s/\A.*:\s*//;
    $w =~ s/\A\s+|\s+\z//g;
    my ($exact) = grep {lc($_->{name}) eq $w} @have;
    return $exact if $exact;
    my @turbo = grep {($_->{recipe} // '') eq 'turbo'} @have;
    if ($w =~ m/\A(?:yes|true|on|1|lora|default|\Q$model\E)\z/i) {
        return $have[0] if @have == 1;
        return $turbo[0] if @turbo == 1;
    }
    my @like = grep {my $n = lc $_->{name}; length $w and (index($n, $w) >= 0 or index($w, $n) >= 0 or grep {length($_) > 2 and index($n, $_) >= 0} split /[^a-z0-9]+/, $w)} @have;
    return $like[0] if @like == 1;
    return $turbo[0] if @turbo == 1 and $w =~ m/turbo|fast/;
    die "lora: '$want' is not one of $model\'s LoRAs: ".join(', ', map {"$_->{name} ($_->{recipe})"} @have)."\n";
}

# random_seed(): a random seed from 0 to 2**31 - 1 (fits every service's seed), from /dev/urandom; Perl's rand when that cannot be read
# (said on stderr)
sub random_seed {
    my $n = _random_u32();
    return $n & 0x7fffffff;
}
sub _random_u32 {
    my $fh;
    if (open($fh, '<:raw', '/dev/urandom')) {
        my $got = read($fh, my $buf, 4);
        close($fh) or warn "close /dev/urandom: $!\n";
        return unpack('N', $buf) if defined $got && $got == 4;
        warn "read /dev/urandom: ".(defined $got ? "$got of 4 bytes" : $!)."; Perl's rand is used\n";
    } else {
        warn "open /dev/urandom: $!; Perl's rand is used\n";
    }
    return int(rand(2**32));
}
# tool_seed($seed): a generator's seed argument: empty, 'random' (or 'any', 'rand', '?'): a random one; else a whole number
sub tool_seed {
    my ($seed) = @_;
    $seed = utils::trim($seed // '');
    $seed = '' if $seed =~ m/\A(?:none|null|nil|n\/a|-|default|auto|random|rand|any|\?)\z/i;
    return random_seed() unless length $seed;
    die "seed: a whole number, or random\n" unless $seed =~ m/\A\d+\z/;
    return $seed + 0;
}

# random_number: whole numbers from min to max (both included), from /dev/urandom, without bias (rejection sampling)
sub random_number_8f3e {
    my ($t_args) = @_;
    my ($min, $max, $count) = map {utils::trim($t_args->[$_] // '')} 0 .. 2;
    $min   = 0          unless length $min;
    $max   = 2147483647 unless length $max;
    $count = 1          unless length $count;
    for ([min => $min], [max => $max]) {
        die "$_->[0]: a whole number\n" unless $_->[1] =~ m/\A-?\d{1,15}\z/;
    }
    die "count: a whole number from 1 to 100\n" unless $count =~ m/\A\d+\z/ and $count >= 1 and $count <= 100;
    ($min, $max) = ($max, $min) if $min > $max;
    my $span = $max - $min + 1;
    die "max - min: at most 4294967295 apart\n" if $span > 4294967296;
    my @n;
    while (@n < $count) {
        my $u = _random_u32();
        my $limit = 4294967296 - (4294967296 % $span);   # (the values past the last whole span would favour the low numbers)
        next if $u >= $limit;
        push @n, $min + $u % $span;
    }
    return join(' ', @n)."\n";
}

# image_loras: the LoRAs of the image service's models (GET /v1/models?kind=image lists them with their recipes), one line a model
sub image_loras_5e2a {
    my ($t_args) = @_;
    my $model = utils::trim($t_args->[0] // '');
    die "model: the name of an image model, such as flux2-dev\n"
        if length $model and $model !~ m/\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/;
    my $base = $::ORIG_ENV{AI_IMAGE_URL} // '';
    die "no image service is set up (AI_IMAGE_URL)\n" unless length $base;
    $base =~ s{/+\z}{};
    my $loras = _image_lora_list($base);
    my @lines;
    for my $id (sort keys %$loras) {
        next if length $model and $id ne $model;
        push @lines, "$id: ".join(', ', map {"$_->{name} ($_->{recipe})"} @{$loras->{$id}});
    }
    return length $model && !@lines ? "no LoRAs for $model on this image service\n"
        : !@lines ? "no LoRAs on this image service\n" : join("\n", @lines)."\n";
}

# generate_image: text to image through the image service (AI_IMAGE_URL), the PNG written to the workspace. The default model is
# flux2-klein-4b, a job of the service (see _image_job); z-image-turbo is POST /v1/images/generations. With a picture of the
# workspace (image) it is an edit of that picture by the prompt (flux2-klein-4b, the default, or qwen-image-2.1): POST
# /v1/images/edits with the picture in base64. The server makes one image at a time; a 1024 x 1024 image takes about 30
# seconds (about 40 with flux2-klein-4b, 2.5 minutes with qwen-image-2.1).
# A picture the image tool made goes to the model with the next message, as the image tool's own picture does (image_4e0b): the model
# gets it without a second call. The turn has no image tool from here on (request, $ai::TURN_PICTURES).
sub attach_generated {
    my ($to, $png) = @_;
    return if $tools::ASYNC;  # a sub-agent cannot look at pictures (image_4e0b)
    push @tools::IMAGES, {path => ai::to_text($to), mime => 'image/png', data => MIME::Base64::encode_base64($png, '')};
    $ai::TURN_PICTURES = 1;
    return;
}

sub generate_image_3a7c {
    my ($t_args) = @_;
    my ($prompt, $out, $size, $steps, $seed, $model, $image, $expand, $fast, $lora, $expand_seed) = map {utils::trim($t_args->[$_] // '')} 0 .. 10;
    # (a small model writes 'none', 'null' or '-' for a field it means to leave empty)
    for my $v (\$out, \$size, \$steps, \$seed, \$model, \$image, \$expand, \$fast, \$lora, \$expand_seed) { $$v = '' if $$v =~ m/\A(?:none|null|nil|n\/a|-|default|auto)\z/i }
    die "no prompt\n" unless length $prompt;
    my $base = $::ORIG_ENV{AI_IMAGE_URL} // '';
    die "no image service is set up (AI_IMAGE_URL)\n" unless length $base;
    $base =~ s{/+\z}{};
    # (the steps' and the size's limits are the model's: the service checks them; 100 is the largest any of them takes)
    die "steps: a whole number from 1 to 100\n"
        if length $steps and ($steps !~ m/\A\d+\z/ or $steps < 1 or $steps > 100);
    $seed = tool_seed($seed);   # (empty or random: a random one, which the result names)
    die "model: the name of an image model, such as z-image-turbo or qwen-image-2.1\n"
        if length $model and $model !~ m/\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/;
    # forgiving, for a small model that fills every field: what does not apply is dropped, not refused. A LoRA with no model is
    # flux2-dev's (the one with LoRAs); 'none', 'null', '-', 'no' or 'false' is an empty field, and for the LoRA so is 'no turbo',
    # 'without a LoRA', 'no-lora' or 'off' (looked up as a name, 'no turbo' would find the turbo LoRA)
    $lora = '' if $lora =~ m{\A(?:no|false|0|off|disabled?|empty|(?:no|not|none|without|w/o)[\s(,:].*|(?:no|without)[-_]?(?:turbo|loras?))\z}is;
    $image = '' if $image =~ m/\A(?:no|false|0)\z/i;
    my $eff_model = length $model ? $model : length $lora ? 'flux2-dev' : 'flux2-klein-4b';
    $fast   = '' if $eff_model ne 'minimax-h3-image';
    $expand = '' if length $image;   # (an edit's prompt is the change to make: the server does not expand it)
    die "expand: 'true' or 'false', or empty for the server's default\n" if length $expand and $expand !~ m/\A(?:true|false)\z/i;
    # the expansion's seed (its caption's): only with an expansion. Given without expand, it asks for one; with expand false, or an
    # edit, it has nothing to seed and goes. Empty: the server's default (the same prompt, the same caption)
    $expand_seed = '' if length $image or $expand =~ m/\Afalse\z/i;
    if (length $expand_seed) {
        $expand_seed = lc $expand_seed if $expand_seed =~ m/\Arandom\z/i;
        die "expand_seed: a whole number, or random (or empty for the server's default)\n" unless $expand_seed =~ m/\A(?:\d{1,18}|random)\z/;
        $expand = 'true' unless length $expand;
    }
    die "fast: 'true' or 'false', or empty for the server's default\n" if length $fast and $fast !~ m/\A(?:true|false)\z/i;
    # an image that names a folder (such as '/') or the output itself: a new picture (a file that is not there is still refused)
    $image = '' if length $image and ($image eq $out or $image =~ m{/\z} or eval { -d _path($image) });
    $size = "${size}x$size" if $size =~ m/\A\d+\z/;  # (one number: a square)
    $out =~ s{\A.*/}{} if length $out and !eval { _path($out); 1 };  # (an output outside the workspace, such as /cat.png: its name in it)
    my $recipe = '';
    if (length $lora) {
        die "lora: the LoRAs are for flux2-dev (the model is '$eff_model')\n" if $eff_model ne 'flux2-dev';
        my $pick = _image_lora_pick($base, $eff_model, $lora);
        ($lora, $recipe) = ($pick->{name}, $pick->{recipe} // '');
        # the turbo recipe's steps are its own, 8. Another number says that the turbo LoRA is not what was asked (a model wrote turbo and
        # 28 steps for 'no LoRA, 28 steps'): one of the two is wrong, and only the caller knows which
        die "lora $lora always runs 8 steps, but steps is $steps: for $steps steps leave lora empty, for the turbo LoRA leave steps empty."
            ." If the user asked for no LoRA, or did not name one, leave lora empty\n" if $recipe eq 'turbo' and length $steps and $steps != 8;
        $steps = '' if $recipe eq 'turbo';
    }
    if (length $size and $eff_model eq 'minimax-h3-image') {  # the pipeline's sizes: refused here, before anything is asked
        my ($sw, $sh) = $size =~ m/\A(\d+)x(\d+)\z/ or die "size: WIDTHxHEIGHT, not '$size'\n";
        die "size: minimax-h3-image takes multiples of 32 from 256 to 2048 each side, at most 2048 x 2048 pixels, not $size\n"
            unless $sw % 32 == 0 && $sh % 32 == 0 && $sw >= 256 && $sh >= 256 && $sw <= 2048 && $sh <= 2048;
    }
    # an edit: the picture is read here, so that a bad name or file is refused before anything is asked
    my $picture;
    if (length $image) {
        die "an edit takes flux2-klein-4b, flux2-klein-9b-nvfp4, flux2-klein-9b, flux2-dev or qwen-image-2.1 (the models that edit here): model is '$eff_model'\n"
            unless $eff_model =~ m/\A(?:flux2-klein-4b|flux2-klein-9b-nvfp4|flux2-klein-9b|flux2-dev|qwen-image-2\.1)\z/;
        die "an edit takes no LoRA: leave lora empty\n" if length $lora;
        my $in = _path($image);
        die "no such file: $image\n" unless -f $in;
        my $max = $::ORIG_ENV{AI_IMAGE_MAX} // 20_000_000;
        die "$image is bigger than $max bytes (AI_IMAGE_MAX): make it smaller with convert first\n" if $max and -s $in > $max;
        $picture = _read_bytes($in);
        die "$image is not a picture (PNG, JPEG, GIF or WebP)\n" unless _image_type($picture);
    }
    my %body = (model => $eff_model, prompt => $prompt, response_format => 'b64_json');
    $body{image} = MIME::Base64::encode_base64($picture, '') if defined $picture;
    $body{size}  = $size if length $size;    # the server checks the size
    $body{steps} = $steps + 0 if length $steps;
    $body{seed}  = $seed;
    # minimax-h3-image without a size: the server sizes the picture by the expansion's aspect ratio (about 1 megapixel)
    # an edit with flux2-dev without a size: the picture's own (at most 1024 x 1024 pixels), as a small one is not made slower
    $body{size} //= '1024x1024' unless $eff_model eq 'minimax-h3-image' or (defined $picture and $eff_model eq 'flux2-dev');
    # expand: the server's prompt expansion, for every model ('true' expands, 'false' keeps the prompt as written, empty: the
    # server's default, which expands for minimax-h3-image only); not for an edit
    $body{expand} = lc($expand) eq 'true' ? \1 : \0 if length $expand;
    $body{expand_seed} = $expand_seed =~ m/\A\d+\z/ ? 0 + $expand_seed : $expand_seed if length $expand_seed;
    $body{fast} = lc($fast) eq 'true' ? \1 : \0 if length $fast;   # the server's linears: its default when absent
    $body{lora} = $lora if length $lora;   # the server's LoRA of that name (its recipe; the server checks the steps)
    my $name = image_output($out, $seed);
    die "the output must be a .png file\n" unless $name =~ m/\.png\z/i;
    _path($name); # refused here, before anything is asked, when it is outside the workspace
    my $data = JSON::XS->new->utf8->canonical->encode(\%body);
    my $proxy = $::ORIG_ENV{AI_IMAGE_PROXY} // '';   # the service is near: no proxy, unless AI_IMAGE_PROXY says so
    $proxy = '' if $proxy =~ m/^(?:none|off|direct|no)$/i;
    # qwen-image-1, the FLUX.2 models and minimax-h3-image: a job of the service, followed until its PNG is there (see _image_job): its picture takes
    # minutes, and a request that waits that long is cut off by the web server in front of the service. An edit with flux2-dev or
    # flux2-klein-9b too (the other edits are one request, below)
    return _image_job(base => $base, data => JSON::XS->new->utf8->canonical->encode({%body, response_format => 'png'}), proxy => $proxy,
                    name => $name, size => $body{size}, seed => $body{seed}, model => $eff_model,
                    (defined $picture ? (edit => $image, refused => sprintf("the image service refused the edit of %s (%.1f MB; an HTTP 413 says"
                        ." that it is too large: make the picture smaller with convert first)", $image, length($picture) / 1e6)) : ()))
        if defined $picture ? $eff_model =~ m/\Aflux2-(?:dev|klein-9b)\z/
            : ($eff_model eq 'qwen-image-1' or $eff_model =~ m/\Aflux2-/ or $eff_model eq 'minimax-h3-image');
    my $url = "$base/".(defined $picture ? 'v1/images/edits' : 'v1/images/generations');
    return _http(sub {
        my ($r) = @_;
        if (defined $picture and ($r->{code} // 0) == 413) {
            die sprintf("the image service refused the picture as too large (HTTP 413): %s is %.1f MB, more than the service or the web"
                ." server in front of it takes (nginx: client_max_body_size). Make the picture smaller with convert first\n",
                $image, length($picture) / 1e6);
        }
        _http_check($r);
        my $reply = eval {JSON::XS->new->utf8->decode($r->{body})};
        my $b64 = ref($reply) eq 'HASH' && ref($reply->{data}) eq 'ARRAY' && ref($reply->{data}[0]) eq 'HASH'
            ? $reply->{data}[0]{b64_json} : undef;
        unless (length($b64 // '')) {  # what came back, so that the chat says why
            my $said = $r->{body} // '';
            $said =~ s/\s+/ /g;
            die "the image service sent no image (HTTP ".($r->{code} // 0)."): ".(length($said) ? substr($said, 0, 300) : 'an empty answer')."\n";
        }
        my $png = MIME::Base64::decode_base64($b64);
        die "the image service sent no PNG\n" unless (_image_type($png) // '') eq 'image/png';
        # the name is taken now, as the picture is written: a picture of that name already there stays
        my $to = free_name($name);
        my $path = _path($to);
        die "can not write $to: it is a link or a directory\n" if -l $path or -d $path;
        _write_whole($path, $png, 'generate_image', $to);
        attach_generated($to, $png);
        my $what = defined $picture ? " (an edit of $image)" : length $model ? " ($model)" : '';
        # the caption the server expanded the prompt to, when it did
        my $revised = ref($reply) eq 'HASH' && ref($reply->{data}) eq 'ARRAY' && ref($reply->{data}[0]) eq 'HASH'
            ? $reply->{data}[0]{revised_prompt} : undef;
        my $shown = $body{size} // (ref($reply) eq 'HASH' ? $reply->{size} : undef) // '?';  # (the server's size, when it chose it)
        return ai::to_bytes("wrote $to: $shown, seed $body{seed}, ".length($png)." bytes$what\n"
            .(defined $revised && length $revised ? "expanded prompt: $revised\n" : ''));
    }, url => $url, method => 'post', data => $data, proxy => $proxy,
       timeout => $::ORIG_ENV{AI_IMAGE_TIMEOUT} // 3600, max_size => 64_000_000, follow => 0,
       headers => ["Content-Type: application/json", "Accept: application/json", "User-Agent: aicli"]);
}

# The image jobs (generate_image with qwen-image-1, a FLUX.2 model or minimax-h3-image): a job of the image service, not a request that waits for the picture.
# POST /v1/images/jobs answers the job's id; a timer asks its state every AI_IMAGE_POLL seconds (5 by default) until it is done, then its
# PNG (the content) is written to the workspace. A qwen-image-1 picture takes about 17 minutes (20 steps, longer on a shared GPU), a
# FLUX.2 one about 40 seconds. AI_IMAGE_TIMEOUT (3600 seconds by default) gives up on it: the service is asked to stop it too. The job's
# progress (its step, and its percent as the bar shows it) is the chat's job note, as a 3D model's stage is. The audio job (generate_audio)
# is this job too, with the options jobs (/v1/audio/jobs), env (AI_AUDIO: its POLL and TIMEOUT), what, accept, refused, busy and finish.
sub _image_job {
    my (%o) = @_;
    my ($base, $data, $proxy, $name, $size, $seed, $model) = @o{qw(base data proxy name size seed model)};
    # the audio job (generate_audio) is the same job with its own path, environment (AI_AUDIO_POLL and AI_AUDIO_TIMEOUT), words and file
    my $jobs = $o{jobs} // '/v1/images/jobs';
    my $env = $o{env} // 'AI_IMAGE';
    my $what = $o{what} // 'image';
    my $accept = $o{accept} // 'image/png';
    my $finish = $o{finish} // sub { _finish_qi1($_[0], $name, $size, $seed, $model, $o{edit}) };
    my $every = $::ORIG_ENV{"${env}_POLL"} // 5;
    my $limit = $::ORIG_ENV{"${env}_TIMEOUT"} // 3600;
    # a state poll that the service does not answer in time (it is busy between its steps, or loading a model) is asked again
    my $poll_timeout = $::ORIG_ENV{"${env}_POLL_TIMEOUT"} // 120;
    my $poll_retries = $::ORIG_ENV{"${env}_POLL_RETRIES"} // 5;
    my %common = (proxy => $proxy, follow => 0, connect_timeout => 10);
    my @H = ("Accept: application/json", "User-Agent: aicli");
    my ($jid, $stopped, $stop_watch);
    my $post_timeout = $::ORIG_ENV{"${env}_POST_TIMEOUT"} // 60;
    # the request's model and seed: a start whose answer did not come in time is looked for by them in the service's job list
    my $req = eval {JSON::XS->new->utf8->decode($data)} // {};
    # the job's id: followed, unless the chat was stopped meanwhile (the job the service just started is cancelled then)
    my $got_id = sub {
        my ($id, $done, $started) = @_;
        return $started->($id) unless utils::aborted() or $stopped;
        loop::http(%common, url => "$base$jobs/$id", method => 'delete', timeout => 30, keep_on_abort => 1,
            headers => [@H], on_done => sub {
            my $note = ($_[0]{code} // 0) == 200 ? "the image job $id is cancelled in the service"
                : "the image job $id is not cancelled (HTTP ".($_[0]{code} // 0).")";
            $done->({error => "interrupted ($note)"});
        });
    };
    # the start's answer did not come in time (the service was busy: a model's load, a text stage): the service may have the job
    # anyway, so its job list is asked for one of this model and seed made since the start (asked again while it does not answer
    # either, up to poll_retries times); found, it is followed as if the start had answered its id
    my $find;
    $find = sub {
        my ($t_post, $done, $started, $tries) = @_;
        return $done->({error => "interrupted"}) if utils::aborted() or $stopped;
        loop::http(%common, url => "$base$jobs", method => 'get', timeout => $poll_timeout, max_size => 4_000_000, keep_on_abort => 1,
            headers => [@H], on_done => sub {
            if (($_[0]{error} // '') =~ m/timed out|timeout was reached/i and $tries < $poll_retries) {
                return loop::timer($every, sub { $find->($t_post, $done, $started, $tries + 1) });
            }
            my ($list, $err) = _qi1_reply($_[0], "the $what service's job list");
            return $done->({error => "the $what service did not answer the job's start in $post_timeout s"
                                     ." (${env}_POST_TIMEOUT), and its job list could not be read: $err"}) if $err;
            my ($job) = grep {
                ref($_) eq 'HASH' and ($_->{model} // '') eq ($req->{model} // '')
                and (!defined $req->{seed} or (ref($_->{options}) eq 'HASH' and ($_->{options}{seed} // '') eq $req->{seed}))
                and ($_->{created} // 0) >= $t_post - 120  # (the two clocks may differ a little)
            } @{ref($list->{data}) eq 'ARRAY' ? $list->{data} : []};
            return $done->({error => "the $what service did not answer the job's start in $post_timeout s (${env}_POST_TIMEOUT),"
                                     ." and it lists no such job: it was not started"}) unless $job;
            my $id = $job->{id} // '';
            return $done->({error => "the $what service gave no job id"}) unless $id =~ m/\A[\w.-]+\z/;
            log::info("the $what job's start was not answered in $post_timeout s; the service has it as $id: followed");
            $got_id->($id, $done, $started);
        });
    };
    # the start: its POST answers the id (or the error); a stop before that cancels the job the service just started
    my $post = sub {
        my ($done, $started) = @_;
        my $t_post = time;
        loop::http(%common, url => "$base$jobs", method => 'post', data => $data, timeout => $post_timeout, keep_on_abort => 1,
            max_size => 1_000_000, headers => ["Content-Type: application/json", @H], on_done => sub {
            return $find->($t_post, $done, $started, 0)
                if ($_[0]{error} // '') =~ m/timed out|timeout was reached/i and !($_[0]{code} // 0);
            my ($job, $err) = _qi1_reply($_[0], $o{refused} // 'the image service refused the picture', $o{busy});
            return $done->({error => $err}) if $err;
            my $id = $job->{id} // '';
            return $done->({error => "the $what service gave no job id"}) unless $id =~ m/\A[\w.-]+\z/;
            $got_id->($id, $done, $started);
        });
    };
    my $job_obj = bless({
        start => sub {  # the start answers the id; then the watch follows the job until it is done (its outcome is the job's)
            my ($done, $note) = @_;
            $post->($done, sub {
                ($jid) = @_;
                $stop_watch = _watch_qi1(base => $base, id => $jid, common => \%common, every => $every, limit => $limit,
                                         poll_timeout => $poll_timeout, poll_retries => $poll_retries,
                                         done => $done, note => $note, jobs => $jobs, accept => $accept, what => $what, env => $env,
                                         reading => $o{reading});
            });
        },
        finish => $finish,
        remote => 1, # the service has the job: it is cancelled there when the chat ends (jobs::end_local)
        cancel => sub { # the job is cancelled in the service: its watch ends; a start still waiting for the id cancels it when the id comes
            $stopped = 1;
            $stop_watch->() if $stop_watch;
            return unless length($jid // '');
            loop::http(%common, url => "$base$jobs/$jid", method => 'delete', timeout => 30, keep_on_abort => 1,
                headers => [@H], on_done => sub {});
        },
    }, 'tools::job');
    return _wait_job($job_obj);
}

# an image job's progress as the job shows it: its text ("step 2 of 4", or "decoding" once every step has run) and its percent. The
# server gives the percent of a FLUX.2 job (the text stage 5, the steps 5 to 95, the decode 95 to 100); qwen-image-1's is its steps' share.
# No progress yet: "queued", and no percent. A model that is loading (stage loading): "loading the model" and its percent.
sub _image_progress {
    my ($p) = @_;
    # the model is loading (FLUX.2 dev, on the service's thread): its part of the load, no steps yet
    return ('loading the model', int(($p->{percent} // 0) + 0.5)) if ref $p eq 'HASH' and ($p->{stage} // '') eq 'loading';
    # the prompt being expanded (the server's chat model writes the caption first), and FLUX.2 dev's start (its LoRA, its text stage)
    return ('expanding the prompt', undef) if ref $p eq 'HASH' and ($p->{stage} // '') eq 'expanding';
    return ('preparing (the LoRA, the text stage)', int(($p->{percent} // 0) + 0.5)) if ref $p eq 'HASH' and ($p->{stage} // '') eq 'preparing';
    return ('queued', undef) unless ref $p eq 'HASH' and $p->{steps};
    my $text = ($p->{stage} // '') eq 'decode' ? 'decoding' : "step $p->{step} of $p->{steps}";
    my $pct = $p->{percent} // 100 * $p->{step} / $p->{steps};
    return ($text, int($pct + 0.5));
}

# the watch of a picture job (its id in the service): its state asked on a timer until it is done, then its content (the PNG) is
# fetched. done gets the content's reply with the job's state, or the error. The job's cancel stops the watch at its next state.
# A service that is away (the connection refused, or 502 to 504 of the web server in front: it restarts, for example) is asked again,
# as _watch_3d does, with a progress note: the service keeps its jobs over a restart. Only the job's limit ends that.
sub _watch_qi1 {
    my (%o) = @_;
    my ($base, $id, $common, $every, $limit, $done, $note) = @o{qw(base id common every limit done note)};
    my ($jobs, $accept, $what) = ($o{jobs} // '/v1/images/jobs', $o{accept} // 'image/png', $o{what} // 'image');
    my ($poll_timeout, $poll_retries) = ($o{poll_timeout} // 120, $o{poll_retries} // 5);
    $note //= sub {};
    my $t0 = Time::HiRes::time();
    my ($poll, $wait, $stop);
    my $polls_missed = 0;  # state polls in a row that the service did not answer in time
    my @H = ("Accept: application/json", "User-Agent: aicli");
    my $end = sub {
        undef $poll;
        my $d = $done;
        undef $done;
        $d->(@_) if $d;
    };
    $wait = sub {
        loop::timer($every, sub { # a stop of the turn is no reason to stop asking: the job goes on
            return $end->({error => "cancelled"}) if $stop;
            $poll->();
        });
    };
    # past the job's limit the chat gives up on it, and the service is asked to stop it too: true when it did
    my $over = sub {
        return 0 unless $limit and Time::HiRes::time() - $t0 > $limit;
        loop::http(%$common, url => "$base$jobs/$id", method => 'delete', timeout => 30, keep_on_abort => 1,
            headers => [@H], on_done => sub {});
        $end->({error => "not done after $limit seconds ($o{env}_TIMEOUT): $_[0]"});
        return 1;
    };
    # the service is away (no connection, or the web server in front has none): the job is asked for again. True when it is
    my $away = sub {
        my ($r) = @_;
        my $code = $r->{code} // 0;
        return 0 if $r->{too_big} or !($code == 0 or $code == 502 or $code == 503 or $code == 504);
        $note->(progress => 'the service did not answer: asking again');
        $over->('the service does not answer') or $wait->();
        return 1;
    };
    $poll = sub {
        loop::http(%$common, url => "$base$jobs/$id", method => 'get', timeout => $poll_timeout, max_size => 1_000_000, keep_on_abort => 1,
            headers => [@H], on_done => sub {
            return $end->({error => "cancelled"}) if $stop;
            # no answer in time: the poll is asked again after the interval, up to poll_retries in a row; the job goes on
            if (($_[0]{error} // '') =~ m/timed out|timeout was reached/i) {
                return $wait->() if ++$polls_missed <= $poll_retries;
            } elsif ($away->($_[0])) {
                return;
            }
            $polls_missed = 0;
            my ($state, $err) = _qi1_reply($_[0], "the state of the $what job");
            return $end->({error => $err}) if $err;
            my $status = $state->{status} // '';
            if ($status eq 'queued' or $status eq 'in_progress') {
                return if $over->('cancelled in the service');
                # a job with no progress of its own (the OCR model's): "reading" while it runs
                my ($text, $pct) = $o{reading} && $status eq 'in_progress' ? ($o{reading}, undef) : _image_progress($state->{progress});
                $note->(progress => $text);
                $note->(percent => $pct);
                return $wait->();
            }
            return $end->({error => "failed: ".($state->{error} // 'no reason given')}) unless $status eq 'completed';
            loop::http(%$common, url => "$base$jobs/$id/content", method => 'get', timeout => 300, max_size => 64_000_000,
                keep_on_abort => 1, headers => ["Accept: $accept", "User-Agent: aicli"], on_done => sub {
                my ($r) = @_;
                return $end->({error => "cancelled"}) if $stop;
                return if $away->($r);  # (its state is asked again, then its content)
                $end->({%$r, job => $state});
            });
        });
    };
    $wait->();
    return sub { $stop = 1 };
}

# the PNG of a picture job, written to the workspace under the name the call gave (a taken name goes to the next free one)
sub _finish_qi1 {
    my ($r, $name, $size, $seed, $model, $edit) = @_;   # (edit: the picture an edit was made of)
    die "$r->{error}\n" if defined $r->{error};
    my $png = $r->{body} // '';
    die "the image service sent no PNG\n" unless (_image_type($png) // '') eq 'image/png';
    my $to = free_name($name);
    my $path = _path($to);
    die "can not write $to: it is a link or a directory\n" if -l $path or -d $path;
    _write_whole($path, $png, 'generate_image', $to);
    attach_generated($to, $png);
    # (a MiniMax picture with no size asked: the server's, from the job's state; an edit with none: the PNG's own, from its header)
    my $shown = $size // $r->{job}{options}{size} // (length $png >= 24 ? join('x', unpack('N2', substr($png, 16, 8))) : '?');
    # the expansion, when it ran: its seed (a random one too: the number to give for the same caption) and the caption it wrote
    my $es = ref($r->{job}{options}) eq 'HASH' ? $r->{job}{options}{expand_seed} : undef;
    my $caption = $r->{job}{revised_prompt};
    return ai::to_bytes("wrote $to: $shown, seed $seed, ".length($png)." bytes (".($model // 'qwen-image-1').(defined $edit ? ", an edit of $edit" : '').")"
        .(defined $es ? ", expand seed $es" : '')."\n"
        .(defined $caption && length $caption ? "expanded prompt: $caption\n" : ''));
}

# the WAV of an audio job, written to the workspace under the name the call gave (a taken name goes to the next free one): what the
# synchronous request wrote, as before
sub _finish_wav {
    my ($r, $name, $seconds, $seed) = @_;
    die "$r->{error}\n" if defined $r->{error};
    my $wav = $r->{body} // '';
    die "the audio service sent no WAV\n" unless substr($wav, 0, 4) eq 'RIFF';
    my $to = free_name($name); # as for the picture and the speech: a file of that name already there stays
    my $path = _path($to);
    die "can not write $to: it is a link or a directory\n" if -l $path or -d $path;
    _write_whole($path, $wav, 'generate_audio', $to);
    return ai::to_bytes("wrote $to: ".length($wav)." bytes of WAV (seconds $seconds, seed $seed)\n");
}

# the reply of an image service request as JSON, or the reason it is not one (an HTTP error with its message; 429: the service's open jobs
# are at their limit)
sub _qi1_reply {
    my ($r, $what, $busy) = @_;
    my $code = $r->{code} // 0;
    my $reply = eval {JSON::XS->new->utf8->decode($r->{body} // '')};
    my $msg = ref($reply) eq 'HASH' && ref($reply->{error}) eq 'HASH' ? $reply->{error}{message} : undef;
    return (undef, ($busy // "the image service is busy with other images").": try again when they are done".(length($msg // '') ? " ($msg)" : ''))
        if $code == 429;
    # loop::http sets {error} for any status but 200, a 202 (the job is accepted) too: so the code decides, a 2xx is an answer
    return (undef, "$what: ".($msg // $r->{error} // "HTTP $code"))
        if $code < 200 or $code >= 300;
    return (undef, "$what: the image service did not answer with JSON") unless ref($reply) eq 'HASH';
    return ($reply, undef);
}

# speech: text to speech through the rocm-inference service (AI_SPEECH_URL): POST /v1/audio/speech, the WAV written to the
# workspace. The server answers with the audio itself (not JSON).
sub speech_7e2b {
    my ($t_args) = @_;
    my ($text, $voice, $out, $lang, $seed) = map {utils::trim($t_args->[$_] // '')} 0 .. 4;
    die "no text\n" unless length $text;
    die "no voice: give the name of a voice the server has\n" unless length $voice;
    die "the voice name has letters, digits, '-', '_' and '.' only\n" unless $voice =~ m/\A[A-Za-z0-9_.-]+\z/ && $voice !~ m/\A\.{1,2}\z/;
    my $base = $::ORIG_ENV{AI_SPEECH_URL} // '';
    die "no speech service is set up (AI_SPEECH_URL)\n" unless length $base;
    $base =~ s{/+\z}{};
    my $name = speech_output($out, $voice);
    die "the output must be a .wav file\n" unless $name =~ m/\.wav\z/i;
    $seed = tool_seed($seed);   # (empty or random: a random one, which the result names)
    my %body = (input => $text, voice => $voice, response_format => 'wav');
    $body{language} = $lang if length $lang;
    $body{seed} = $seed;
    _path($name); # refused here, before anything is asked, when it is outside the workspace
    my $data = JSON::XS->new->utf8->canonical->encode(\%body);
    my $proxy = $::ORIG_ENV{AI_SPEECH_PROXY} // '';   # the service is near: no proxy, unless AI_SPEECH_PROXY says so
    $proxy = '' if $proxy =~ m/^(?:none|off|direct|no)$/i;
    return _http(sub {
        my ($r) = @_;
        _http_check($r);
        my $wav = $r->{body} // '';
        die "the speech service sent no WAV\n" unless substr($wav, 0, 4) eq 'RIFF';
        my $to = free_name($name); # as for the picture: a file of that name already there stays
        my $path = _path($to);
        die "can not write $to: it is a link or a directory\n" if -l $path or -d $path;
        _write_whole($path, $wav, 'speech', $to);
        return ai::to_bytes("wrote $to: ".length($wav)." bytes of WAV (voice $voice, seed $seed)\n");
    }, url => "$base/v1/audio/speech", method => 'post', data => $data, proxy => $proxy,
       timeout => $::ORIG_ENV{AI_SPEECH_TIMEOUT} // 3600, max_size => 268_435_456, follow => 0,
       headers => ["Content-Type: application/json", "Accept: audio/wav", "User-Agent: aicli"]);
}

# generate_audio: text to audio through the audio service (AI_AUDIO_URL): a job of the service (POST /v1/audio/jobs, AudioLDM 2), the
# WAV written to the workspace when it is done. The server makes one clip at a time; a 5 second clip takes about 50 seconds.
sub generate_audio_5e1c {
    my ($t_args) = @_;
    my ($prompt, $out, $seconds, $steps, $seed) = map {utils::trim($t_args->[$_] // '')} 0 .. 4;
    die "no prompt\n" unless length $prompt;
    my $base = $::ORIG_ENV{AI_AUDIO_URL} // '';
    die "no audio service is set up (AI_AUDIO_URL)\n" unless length $base;
    $base =~ s{/+\z}{};
    die "seconds: a number from 1 to 10\n"
        if length $seconds and ($seconds !~ m/\A\d+(?:\.\d+)?\z/ or $seconds < 1 or $seconds > 10);
    die "steps: a whole number from 1 to 200\n"
        if length $steps and ($steps !~ m/\A\d+\z/ or $steps < 1 or $steps > 200);
    $seed = tool_seed($seed);   # (empty or random: a random one, which the result names)
    my %body = (model => 'audioldm2', prompt => $prompt);
    $body{seconds} = $seconds + 0 if length $seconds;   # the server's defaults: 5 seconds, 100 steps
    $body{steps}   = $steps + 0 if length $steps;
    $body{seed}    = $seed;
    my $name = audio_output($out, $seed);
    die "the output must be a .wav file\n" unless $name =~ m/\.wav\z/i;
    _path($name); # refused here, before anything is asked, when it is outside the workspace
    my $data = JSON::XS->new->utf8->canonical->encode(\%body);
    my $proxy = $::ORIG_ENV{AI_AUDIO_PROXY} // '';   # the service is near: no proxy, unless AI_AUDIO_PROXY says so
    $proxy = '' if $proxy =~ m/^(?:none|off|direct|no)$/i;
    # a job of the service (POST /v1/audio/jobs), followed until its WAV is there (see _image_job): a 5 second clip takes about 50
    # seconds, and a request that waits that long is cut off by the web server in front of the service
    return _image_job(base => $base, data => $data, proxy => $proxy, jobs => '/v1/audio/jobs', env => 'AI_AUDIO', what => 'audio',
                      accept => 'audio/wav', refused => 'the audio service refused the clip',
                      busy => 'the audio service is busy with other clips',
                      finish => sub { _finish_wav($_[0], $name, $body{seconds} // 5, $body{seed}) });
}

# A job (start, finish) as _http makes one: waited for by the main agent, handed back as it is for a sub-agent
sub _wait_job {
    my ($job) = @_;
    return $job if $ASYNC;
    my ($over, @r);
    &{$job->{start}}(sub {@r = @_; $over = 1});
    loop::run(sub {$over});
    return &{$job->{finish}}(@r);
}

# the reply of a 3D service request as JSON, or the reason it is not one (an HTTP error with its message)
sub _model3d_reply {
    my ($r, $what) = @_;
    my $reply = eval {JSON::XS->new->utf8->decode($r->{body} // '')};
    my $msg = ref($reply) eq 'HASH' && ref($reply->{error}) eq 'HASH' ? $reply->{error}{message} : undef;
    return (undef, "the 3D service is busy with another model: try again when it is done".(length($msg // '') ? " ($msg)" : ''))
        if ($r->{code} // 0) == 429;
    return (undef, "$what: ".($msg // $r->{error})) if defined $r->{error} and !$r->{too_big};
    return (undef, "$what: the 3D service did not answer with JSON") unless ref($reply) eq 'HASH';
    return ($reply, undef);
}

# the answer of a job's DELETE (a cancel in the service): true when the service took it (2xx)
sub _cancelled_3d {
    my ($r) = @_;
    my $code = $r->{code} // 0;
    return $code >= 200 && $code < 300;
}

# the error of a start refused as too large (HTTP 413): the service, or the web server in front of it (nginx's
# client_max_body_size, 8 MB in the rocm-inference image), takes less than the request; base64 makes it a third bigger
# than the picture. AI_3D_MAX only stops a picture before it is sent, the server's limit is the one that counts
sub _model3d_too_large {
    my ($input, $bytes, $sent) = @_;
    return sprintf("the 3D service refused the picture as too large (HTTP 413): %s is %.1f MB, %.1f MB in the request"
        ." (base64 makes it a third bigger), more than the service or the web server in front of it takes"
        ." (nginx: client_max_body_size). Make the picture smaller with convert first: width and height 2048 is plenty,"
        ." the model sees the object at 1024 pixels at most", $input, $bytes / 1e6, $sent / 1e6);
}

# The 3D jobs of the chat (generate_3d): WATCH3D while a watch on the event loop follows one, by its id in the service
my %WATCH3D;
sub watching_3d { return scalar keys %WATCH3D }  # the number of 3D jobs a watch on the event loop follows (for the tests)

# generate_3d: a picture to a 3D model through the 3D service (AI_3D_URL, TRELLIS.2): a textured GLB, the mesh alone as a GLB
# (texture false), or an STL of the mesh for a 3D printer (format stl). A job of minutes: the job is started (POST: the picture in
# base64 and the options), and the tool answers the chat's job id at once (J<n>, as for the other jobs). The service keeps the job
# under its own id (3d_ and 32 hex digits); the chat only has the job's id: the `job` tool shows its state and its progress. A watch
# on the event loop follows the job and writes the model to the workspace when it is done, so the chat goes on meanwhile.
# A stop of the chat's turn (ctrl-C) during the start cancels the job; after the start a stop does not: the watch and its requests
# are kept. The end of the chat cancels a running job in the service (jobs::end_local): nothing would collect its model.
sub generate_3d_4c9a {
    my ($t_args) = @_;
    my ($input, $out, $res, $seed, $bg, $faces, $tex, $fmt, $size, $hollow, $drain) = map {utils::trim($t_args->[$_] // '')} 0 .. 10;
    die "no input: name the picture of the object\n" unless length $input;
    my $base = $::ORIG_ENV{AI_3D_URL} // '';
    die "no 3D service is set up (AI_3D_URL)\n" unless length $base;
    $base =~ s{/+\z}{};
    die "resolution: 512 or 1024\n" if length $res and $res !~ m/\A(?:512|1024)\z/;
    $seed = tool_seed($seed);   # (empty or random: a random one, which the result names)
    $bg = lc $bg;
    die "background: auto, remove or keep\n" if length $bg and $bg !~ m/\A(?:auto|remove|keep)\z/;
    die "faces: a whole number from 1000 to 10000000\n"
        if length $faces and ($faces !~ m/\A\d+\z/ or $faces < 1000 or $faces > 10_000_000);
    die "texture_size: 512, 1024, 2048 or 4096\n" if length $tex and $tex !~ m/\A(?:512|1024|2048|4096)\z/;
    $fmt = length $fmt ? lc $fmt : 'glb';
    die "format: glb, mesh or stl\n" unless $fmt =~ m/\A(?:glb|mesh|stl)\z/;
    die "size_mm: a number of millimetres from 1 to 10000\n"
        if length $size and ($size !~ m/\A\d+(?:\.\d+)?\z/ or $size < 1 or $size > 10000);
    die "size_mm is for the format stl\n" if length $size and $fmt ne 'stl';
    # a hollow STL: the walls' thickness (0 or empty: solid) and the drain holes' width (the service's default 3; 0: none)
    for ([hollow_mm => $hollow], [drain_mm => $drain]) {
        die "$_->[0]: a number of millimetres from 0 to 1000\n"
            if length $_->[1] and ($_->[1] !~ m/\A\d+(?:\.\d+)?\z/ or $_->[1] > 1000);
    }
    $hollow = 0 unless length $hollow;
    die "hollow_mm is for the format stl\n" if $hollow > 0 and $fmt ne 'stl';
    die "drain_mm is for a hollow model (hollow_mm)\n" if length $drain and $hollow == 0;
    my $ext = $fmt eq 'stl' ? 'stl' : 'glb';
    my $in = _path($input);
    die "no such file: $input\n" unless -f $in;
    my $max = $::ORIG_ENV{AI_3D_MAX} // 20_000_000;
    die "$input is bigger than $max bytes (AI_3D_MAX): make it smaller with convert first\n" if $max and -s $in > $max;
    my $picture = _read_bytes($in);
    die "$input is not a picture (PNG, JPEG, GIF or WebP)\n" unless _image_type($picture);
    my $name = model3d_output($out, $input, $ext);
    die "the output must be a .$ext file\n" unless $name =~ m/\.\Q$ext\E\z/i;
    _path($name); # refused here, before anything is asked, when it is outside the workspace
    # no model is named: the service's own default (its fast one, where it has one; an older service uses trellis-2)
    my %body = (image => MIME::Base64::encode_base64($picture, ''), seed => $seed);
    $body{resolution} = $res + 0 if length $res;
    $body{remove_background} = {auto => 'auto', remove => 'true', keep => 'false'}->{$bg} if length $bg;
    $body{faces} = $faces + 0 if length $faces;
    $body{texture_size} = $tex + 0 if length $tex;
    $body{texture} = JSON::XS::false if $fmt eq 'mesh';
    $body{format} = 'stl' if $fmt eq 'stl';
    $body{size_mm} = $size + 0 if length $size;
    $body{hollow_mm} = $hollow + 0 if $hollow > 0;
    $body{drain_mm} = $drain + 0 if length $drain;
    my $data = JSON::XS->new->utf8->canonical->encode(\%body);
    my $proxy = $::ORIG_ENV{AI_3D_PROXY} // '';   # the service is near: no proxy, unless AI_3D_PROXY says so
    $proxy = '' if $proxy =~ m/^(?:none|off|direct|no)$/i;
    my $limit = $::ORIG_ENV{AI_3D_TIMEOUT} // 3600;
    my $every = $::ORIG_ENV{AI_3D_POLL} // 5;
    my %common = (proxy => $proxy, follow => 0, connect_timeout => 10);
    # the start: its POST answers the id (or the error); a stop before that cancels the job the service just started. A cancel of the
    # chat's job while the POST waits for the id is kept ($stopped): the job is cancelled when the id comes (the POST is not stopped,
    # its answer is the id)
    my ($jid, $stopped, $stop_watch);
    my $post = sub {
        my ($done, $started) = @_;
        loop::http(%common, url => "$base/v1/3d/generations", method => 'post', data => $data, timeout => 600, keep_on_abort => 1,
            max_size => 1_000_000, headers => ["Content-Type: application/json", "Accept: application/json", "User-Agent: aicli"],
            on_done => sub {
            return $done->({error => _model3d_too_large($input, length $picture, length $data)}) if ($_[0]{code} // 0) == 413;
            # no answer at all (a timeout, or the web server in front gave up: 502 to 504): the service may have started the job, and
            # there is no id to watch or cancel it by. Said as that: it is not a refusal
            my $code = $_[0]{code} // 0;
            return $done->({error => "the 3D service did not answer the start (".($_[0]{error} // "HTTP status $code")."): the job may be"
                ." running there, with no job id here, so it is neither watched nor cancelled: look for it in the 3D service"})
                if $code == 0 or $code == 502 or $code == 503 or $code == 504;
            my ($job, $err) = _model3d_reply($_[0], 'the 3D service refused the picture');
            return $done->({error => $err}) if $err;
            my $id = $job->{id} // '';
            return $done->({error => "the 3D service gave no job id"}) unless $id =~ m/\A[\w.-]+\z/;
            return $started->($id) unless utils::aborted() or $stopped;
            loop::http(%common, url => "$base/v1/3d/generations/$id", method => 'delete', timeout => 30, keep_on_abort => 1,
                headers => ["Accept: application/json", "User-Agent: aicli"], on_done => sub {
                my $note = _cancelled_3d($_[0]) ? "the 3D job $id is cancelled in the service"
                    : "the 3D job $id is not cancelled (HTTP ".($_[0]{code} // 0).": ".($_[0]{error} // 'no answer').")";
                $done->({error => "interrupted ($note)"});
            });
        });
    };
    my $job_obj = bless({
        start => sub {  # the start answers the id; then the watch follows the job until it is done (its outcome is the job's)
            my ($done, $note) = @_;
            $post->($done, sub {
                ($jid) = @_;
                $stop_watch = _watch_3d(base => $base, id => $jid, common => \%common, every => $every, limit => $limit, ext => $ext,
                                        name => $name, done => $done, note => $note);
            });
        },
        finish => sub { _finish_3d($_[0], $ext, $name, \%body) },
        remote => 1, # the service has the job: it is cancelled there when the chat ends (jobs::end_local)
        cancel => sub { # the job is cancelled in the service: its watch ends (the job's failure is nobody's), and a start still
            # waiting for the id cancels it when the id comes
            $stopped = 1;
            $stop_watch->() if $stop_watch;
            return unless length($jid // '');
            loop::http(%common, url => "$base/v1/3d/generations/$jid", method => 'delete', timeout => 30, keep_on_abort => 1,
                headers => ["Accept: application/json", "User-Agent: aicli"], on_done => sub {});
        },
    }, 'tools::job');
    return _wait_job($job_obj); # a job of the chat (package jobs) and of a sub-agent; a direct call waits for the model
}

# the watch of a 3D job (its id in the service): its state asked on a timer (AI_3D_POLL seconds) until it is done, an interrupted
# job resumed once (the service continues it from its stage outputs), its model downloaded; done gets the reply (the model with the
# job's state, or the error). Nothing waits for it: it goes on while the event loop runs. A stop of the chat's turn does not stop it:
# its requests are kept (keep_on_abort; its timer asks on after a stop as well). note: the job's record gets its progress (note =>
# text) while it runs.
# A state that gets no answer (a timeout, 502 to 504) is asked again, with a progress note: the job goes on in the service. Only the
# job's limit (AI_3D_TIMEOUT) ends a watch that gets no answers, and a busy service (429) or a failed state ends it as before.
# Returns the stop of the watch: its next state ends it (the job's cancel asks the service to cancel the job itself).
sub _watch_3d {
    my (%o) = @_;
    my ($base, $id, $common, $every, $limit, $ext, $name, $done, $note) = @o{qw(base id common every limit ext name done note)};
    $note //= sub {};
    my $t0 = Time::HiRes::time();
    my ($poll, $wait, $resumed, $stop, $over);
    my $end = sub {
        undef $poll;
        delete $WATCH3D{$id};
        my $d = $done;
        undef $done;
        $d->(@_) if $d;
    };
    $wait = sub {
        loop::timer($every, sub { # a stop of the turn is no reason to stop asking: the job goes on
            return $end->({error => "cancelled"}) if $stop;
            $poll->();
        });
    };
    # The job's own limit (AI_3D_TIMEOUT) is the only time bound of the watch: past it the chat gives up on the job, and the service is
    # asked to stop it too. The end says whether it did: a job the service still runs is one nobody collects. True when it gave up
    # (the end comes from the DELETE's answer)
    $over = sub {
        return 0 unless $limit and Time::HiRes::time() - $t0 > $limit;
        loop::http(%$common, url => "$base/v1/3d/generations/$id", method => 'delete', timeout => 30, keep_on_abort => 1,
            headers => ["Accept: application/json", "User-Agent: aicli"], on_done => sub {
            return $end->({error => "not done after $limit seconds (AI_3D_TIMEOUT): cancelled in the service"})
                if _cancelled_3d($_[0]);
            $end->({error => "not done after $limit seconds (AI_3D_TIMEOUT): the service did not cancel it ("
                .($_[0]{error} // "HTTP status ".($_[0]{code} // 0))."): the job may still run there"});
        });
        return 1;
    };
    $poll = sub {
        # a state answer may be slow while the service works: the poll waits up to 120 s (on the event loop, so nothing waits)
        loop::http(%$common, url => "$base/v1/3d/generations/$id", method => 'get', timeout => 120, max_size => 1_000_000, keep_on_abort => 1,
            headers => ["Accept: application/json", "User-Agent: aicli"], on_done => sub {
            return $end->({error => "cancelled"}) if $stop;
            # no answer (a timeout, or the web server in front gave up): the job goes on in the service, so the state is asked again
            my $code = $_[0]{code} // 0;
            if (!$_[0]{too_big} and ($code == 0 or $code == 502 or $code == 503 or $code == 504)) {
                $note->(progress => 'the service did not answer: asking again');
                return if $over->();
                return $wait->();
            }
            my ($state, $err) = _model3d_reply($_[0], 'the state of the 3D job');
            return $end->({error => $err}) if $err;
            my $status = $state->{status} // '';
            if ($status eq 'in_progress') {
                return if $over->();
                $note->(progress => _progress_3d($state->{progress}));
                return $wait->();
            }
            if ($status eq 'interrupted' and !$resumed++) {  # the server stopped while it ran: it goes on from its stage outputs
                $note->(progress => 'interrupted: resumed by the service');
                return loop::http(%$common, url => "$base/v1/3d/generations/$id/resume", method => 'post', timeout => 60,
                    max_size => 1_000_000, keep_on_abort => 1, headers => ["Accept: application/json", "User-Agent: aicli"], on_done => sub {
                    my (undef, $rerr) = _model3d_reply($_[0], 'the resume of the 3D job');
                    return $end->({error => $rerr}) if $rerr;
                    return $wait->();
                });
            }
            return $end->({error => "failed: ".($state->{error} // 'no reason given')}) unless $status eq 'completed';
            loop::http(%$common, url => "$base/v1/3d/generations/$id/content", method => 'get', timeout => 900,
                max_size => 1_000_000_000, keep_on_abort => 1,
                headers => ["Accept: ".($ext eq 'stl' ? 'model/stl' : 'model/gltf-binary'), "User-Agent: aicli"], on_done => sub {
                my ($r) = @_;
                $end->({%$r, job => $state});
            });
        });
    };
    $WATCH3D{$id} = 1;
    $wait->();
    return sub { $stop = 1 };
}

# the progress of a 3D job, as the job's line shows it: its stage and step ("sparse structure 4 of 12"), or starting
sub _progress_3d {
    my ($p) = @_;
    $p //= {};
    my $stage = length($p->{stage} // '') ? $p->{stage} : 'starting';
    return $stage.(($p->{steps} // 0) ? " $p->{step} of $p->{steps}" : '');
}

# the model of a finished 3D job, written to the workspace under its name (a file of that name already there stays): the text
# that says so. The bytes are checked: a glTF, or a binary STL of the faces it says. body: the options (size_mm, hollow_mm, ...)
sub _finish_3d {
    my ($r, $ext, $name, $body) = @_;
    die "$r->{error}\n" if defined $r->{error} and !$r->{job};
    _http_check($r);
    die "the model is bigger than the download limit\n" if $r->{too_big};
    my $model = $r->{body} // '';
    my $what;
    if ($ext eq 'stl') {
        # a binary STL: 80 bytes of header, the count of faces, 50 bytes a face
        my $n = length($model) >= 84 ? unpack('V', substr($model, 80, 4)) : -1;
        die "the 3D service sent no binary STL\n" unless $n > 0 and length($model) == 84 + 50 * $n;
        $what = sprintf("STL, %d faces, %s mm", $n, $body->{size_mm} // 100)
            .($body->{hollow_mm} ? sprintf(", hollow: %s mm walls, %s", $body->{hollow_mm},
                ($body->{drain_mm} // 3) > 0 ? ($body->{drain_mm} // 3)." mm drain holes" : "no drain holes") : "");
    } else {
        die "the 3D service sent no binary glTF\n" unless substr($model, 0, 4) eq 'glTF';
        $what = exists $body->{texture} && !$body->{texture} ? 'GLB, the mesh alone' : 'GLB';
    }
    my $to = free_name($name); # as for the picture and the sounds: a file of that name already there stays
    my $path = _path($to);
    die "can not write $to: it is a link or a directory\n" if -l $path or -d $path;
    _write_whole($path, $model, 'generate_3d', $to);
    my $job = $r->{job} // {};
    return ai::to_bytes(sprintf("wrote %s: %d bytes of %s (resolution %d, seed %d, %.0f seconds in the service)\n",
        $to, length($model), $what, $job->{options}{resolution} // $body->{resolution} // 1024, $body->{seed} // 0, $job->{seconds} // 0));
}

# job: the jobs of this chat: the list, one job's state and result, or its cancel. A 3D model's job is one of them: its progress is
# in its state, and its model is written to the workspace when it is done
sub job_6b1d {
    my ($t_args) = @_;
    my ($id, $action) = map {utils::trim($t_args->[$_] // '')} 0 .. 1;
    die "action: cancel, or empty\n" if length($action) and $action ne 'cancel';
    return jobs::listing() unless length $id;
    return jobs::cancel($id) if $action eq 'cancel';
    return jobs::status($id);
}

# the MIME type of a sound file by its name, for an upload
sub _sound_type {
    my ($name) = @_;
    return 'audio/wav'  if $name =~ m/\.wav\z/i;
    return 'audio/mpeg' if $name =~ m/\.mp3\z/i;
    return 'audio/ogg'  if $name =~ m/\.og[ag]\z/i;
    return 'audio/flac' if $name =~ m/\.flac\z/i;
    return 'application/octet-stream';
}

# transcribe: the text of a sound file in the workspace, from the speech recognizer that /voice uses (AI_ASR_URL, an
# OpenAI style /v1/audio/transcriptions), with the language and, for translate, the task (the rocm-inference server's field)
sub transcribe_6b2d {
    my ($t_args) = @_;
    my ($input, $lang, $task) = map {utils::trim($t_args->[$_] // '')} 0 .. 2;
    die "no input: name the sound file\n" unless length $input;
    my $url = ai::asr_file_url() // '';
    die "no speech recognizer is set up (AI_ASR_FILE_URL or AI_ASR_URL)\n" unless length $url;
    $lang = lc $lang;
    die "language: a code such as en, nl or de\n" if length $lang and $lang !~ m/\A[a-z]{2,3}\z/;
    $task = lc $task;
    die "task: transcribe or translate\n" if length $task and $task !~ m/\A(?:transcribe|translate)\z/;
    my $in = _path($input);
    die "no such file: $input\n" unless -f $in;
    my $max = $::ORIG_ENV{AI_ASR_MAX} // 100_000_000;
    die "$input is bigger than $max bytes (AI_ASR_MAX)\n" if $max and -s $in > $max;
    my $sound = _read_bytes($in);
    die "$input is empty\n" unless length $sound;
    (my $file = $input) =~ s{\A.*/}{};
    $file =~ s/["\r\n\\]/_/g;
    my $boundary = 'aicli'.int(rand(1e9)).'x'.int(rand(1e9));
    # the tool sends its own language (en by default), so the default language of asr_parts is left out here
    my $data = ai::multipart_body($boundary, ai::asr_parts(undef, 'auto'), ['response_format', 'json'],
        ['language', length $lang ? $lang : 'en'], (($task // '') eq 'translate' ? (['task', 'translate']) : ()),
        ['file', $sound, $file, _sound_type($file)]);
    return _http(sub {
        my ($r) = @_;
        _http_check($r);
        my $reply = eval {JSON::XS->new->utf8->decode($r->{body})};
        die "the speech recognizer sent no text\n" unless ref($reply) eq 'HASH' and defined $reply->{text} and !ref $reply->{text};
        my $text = $reply->{text} =~ s/\A\s+|\s+\z//gr;
        return length($text) ? ai::to_bytes("$text\n") : "no speech was heard in $input\n";
    }, url => $url, method => 'post', data => $data, proxy => utils::proxy_for('ai') // '',
       timeout => $::ORIG_ENV{AI_ASR_TIMEOUT} // 600, max_size => 10_000_000, follow => 0,
       headers => ["Content-Type: multipart/form-data; boundary=$boundary", "Accept: application/json", "User-Agent: aicli"]);
}

# the speech service's base address and proxy (AI_SPEECH_URL, AI_SPEECH_PROXY), for its voice requests
sub _speech_service {
    my $base = $::ORIG_ENV{AI_SPEECH_URL} // '';
    die "no speech service is set up (AI_SPEECH_URL)\n" unless length $base;
    $base =~ s{/+\z}{};
    my $proxy = $::ORIG_ENV{AI_SPEECH_PROXY} // '';
    $proxy = '' if $proxy =~ m/^(?:none|off|direct|no)$/i;
    return ($base, $proxy);
}

# voices: the voices of the speech service (GET /v1/audio/voices): a name and the words of its recording per line
sub voices_2f8e {
    my ($t_args) = @_;
    my $filter = utils::trim($t_args->[0] // '');
    my $rx = length $filter ? eval {qr/$filter/i} : undef;
    die "filter: not a regular expression: ".($@ =~ s/ at .* line \d+.*//sr)."\n" if length $filter and !$rx;
    my ($base, $proxy) = _speech_service();
    return _http(sub {
        my ($r) = @_;
        _http_check($r);
        my $reply = eval {JSON::XS->new->utf8->decode($r->{body})};
        die "the speech service did not answer with a list of voices\n" unless ref($reply) eq 'HASH' and ref($reply->{data}) eq 'ARRAY';
        my @v = grep {ref($_) eq 'HASH' and length($_->{name} // '') and (!$rx or $_->{name} =~ $rx)} @{$reply->{data}};
        return (length $filter ? "no voice matches $filter\n" : "the speech service has no voices: make one with create_voice\n")
            unless @v;
        return join('', map {
            my $words = ($_->{ref_text} // '') =~ s/\s+/ /gr;
            $words = substr($words, 0, 200)."..." if length($words) > 200;
            ai::to_bytes("$_->{name}".(length $words ? ": $words" : '')."\n");
        } @v);
    }, url => "$base/v1/audio/voices", method => 'get', proxy => $proxy, timeout => 30, max_size => 5_000_000, follow => 0,
       headers => ["Accept: application/json", "User-Agent: aicli"]);
}

# create_voice: a voice of the speech service from a recording of the workspace (POST /v1/audio/voices: the clip, its
# words and the name); the service checks the clip (0.5 to 60 seconds) and refuses a name it has (409)
sub create_voice_8a1c {
    my ($t_args) = @_;
    my ($input, $name, $text) = map {utils::trim($t_args->[$_] // '')} 0 .. 2;
    die "no input: name the recording\n" unless length $input;
    die "the voice name has letters, digits, '-', '_' and '.' only, and starts with a letter, a digit or '_'\n"
        unless $name =~ m/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}\z/ and $name !~ m/\.\./;
    die "no text: give the words said in the recording\n" unless length $text;
    die "the text is longer than 1000 characters\n" if length(ai::to_text($text)) > 1000;
    my ($base, $proxy) = _speech_service();
    my $in = _path($input);
    die "no such file: $input\n" unless -f $in;
    die "$input is bigger than 20000000 bytes\n" if -s $in > 20_000_000;
    my $clip = _read_bytes($in);
    die "$input is not a WAV file\n" unless substr($clip, 0, 4) eq 'RIFF' and substr($clip, 8, 4) eq 'WAVE';
    my $boundary = 'aicli'.int(rand(1e9)).'x'.int(rand(1e9));
    my $data = ai::multipart_body($boundary, ['name', $name], ['ref_text', $text], ['file', $clip, 'clip.wav', 'audio/wav']);
    return _http(sub {
        my ($r) = @_;
        die "there is a voice $name already: choose another name\n" if ($r->{code} // 0) == 409;
        if (defined $r->{error}) {
            my $reply = eval {JSON::XS->new->utf8->decode($r->{body} // '')};
            my $msg = ref($reply) eq 'HASH' && ref($reply->{error}) eq 'HASH' ? $reply->{error}{message} : undef;
            die "the speech service refused the voice: $msg\n" if length($msg // '');
            _http_check($r);
        }
        my $reply = eval {JSON::XS->new->utf8->decode($r->{body})};
        die "the speech service did not make the voice\n" unless ref($reply) eq 'HASH' and ($reply->{name} // '') eq $name;
        return ai::to_bytes(sprintf("made the voice %s from %.1f seconds of speech: the speech tool can use it now\n",
            $name, $reply->{seconds} // 0));
    }, url => "$base/v1/audio/voices", method => 'post', data => $data, proxy => $proxy,
       timeout => $::ORIG_ENV{AI_SPEECH_TIMEOUT} // 3600, max_size => 1_000_000, follow => 0,
       headers => ["Content-Type: multipart/form-data; boundary=$boundary", "Accept: application/json", "User-Agent: aicli"]);
}

# agent: a sub-agent works on the task, see package agent. (Several calls in
# one answer are started together by handle_llm_response, this is one alone.)
sub agent_f2a8 {
    my ($t_args) = @_;
    my $task = $t_args->[0] // '';
    die "no task\n" unless $task =~ m/\S/;
    my $a = agent::launch($task);
    agent::wait($a);
    my ($result, $err) = ai::agent_result($a);
    die(($err =~ s/^\[ERROR\] //r)."\n") if defined $err;
    return $result;
}

# bash: the script goes to a temp file, a forked child exec()s bash on it
sub bash_7c48 {
    my ($t_args) = @_;
    utils::load_cpan("File::Temp");
    my ($fh, $fn) = File::Temp::tempfile("aicli_bash_XXXXXXXX", DIR => ai::tmpdir());
    print {$fh} $t_args->[0] // '';
    if(!close($fh)){
        my $err = $!;
        unlink $fn;
        die "failed to write to temp file: $err\n";
    }
    return _run(sub {exec {'bash'} 'bash', $fn or die "cannot exec bash: $!\n"},
        cleanup => sub {unlink $fn});
}

# python: the script in a temp file, run by python3 -I (no PYTHON* settings, no user site, not the script's folder on the
# path) in a forked child in the workspace, like bash: the sandbox and AI_TOOL_TIMEOUT. matplotlib draws without a screen
# (MPLBACKEND=Agg) and keeps its cache in a temp folder of the call (the home may not be writable). The pictures it saves
# are offered on the page as a bash call's are (handle_llm_response)
sub python_6c3f {
    my ($t_args) = @_;
    my $code = $t_args->[0] // '';
    die "need a Python script, size=0\n" unless $code =~ m/\S/;
    my $python = _program('python3') or die "python3 is not installed\n";
    utils::load_cpan("File::Temp");
    my $dir = File::Temp::tempdir("aicli_python_XXXXXXXX", DIR => ai::tmpdir());
    my $fn = "$dir/script.py";
    my $fh;
    my $ok = open($fh, '>:raw', $fn) && print({$fh} $code) && close($fh);
    unless($ok){
        my $err = $!;
        utils::load_cpan("File::Path");
        File::Path::remove_tree($dir);
        die "failed to write to temp file: $err\n";
    }
    return _run(sub {
        $ENV{MPLBACKEND} = 'Agg';
        $ENV{MPLCONFIGDIR} = $dir;
        exec {$python} 'python3', '-I', $fn or die "cannot exec python3: $!\n";
    }, cleanup => sub {utils::load_cpan("File::Path"); File::Path::remove_tree($dir)});
}

# code of the LLM gets its own package, and none of our lexicals
sub _eval_perl {
    package aicli::tool;
    no strict;
    no warnings;
    eval $_[0];
    die $@ if $@;
    return;
}

# perl: eval in a forked child. Full "freedom" by default: it is a sub-process,
# and dockerized. With AI_PERL_SAFE the code runs in a Safe compartment: "1"
# for the default opcode set plus :base_io (print, but no open), or a list of
# extra opcodes/tags to permit.
sub perl_d8d2 {
    my ($t_args) = @_;
    my $code = $t_args->[0];
    die "need an actual perl program, size=0\n" unless length($code // "");
    my $safe = $::ORIG_ENV{AI_PERL_SAFE};
    utils::load_cpan("Safe") if $safe;
    return _run(sub {
        if($safe){
            my $cpt = Safe->new();
            # the default opcode set, and I/O on the handles that are open
            $cpt->permit(':base_io');
            $cpt->permit(grep {length} split m/[\s,]+/, $safe) if $safe ne '1';
            $cpt->share_from('main', ['*STDOUT', '*STDERR']);
            $cpt->reval($code);
            die $@ if $@;
            return;
        }
        # exit() must not run the END blocks of the chat: _exit instead
        no warnings 'once';
        *CORE::GLOBAL::exit = sub {
            STDOUT->flush();
            STDERR->flush();
            POSIX::_exit($_[0] // 0);
        };
        _eval_perl($code);
    });
}

sub read_c5a3 {
    my ($t_args) = @_;
    my $path = _path($t_args->[0]);
    # a document (Word, OpenDocument, PowerPoint, Excel, PDF): its text, as read_document gives it, not its bytes. A zip
    # that is no office document is read as it is
    if(-f $path and -s _){
        my $head = _read_bytes($path, 8);
        if($head eq "\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1" or substr($head, 0, 5) eq '%PDF-' or substr($head, 0, 5) eq '{\\rtf'
           or (substr($head, 0, 4) eq "PK\x03\x04" and $path =~ m/\.(?:docx|docm|dotx|odt|ods|odp|pptx|xlsx)\z/i)){
            return "[the text of the document, as read_document reads it]\n".read_document_7a3e([$t_args->[0]]);
        }
    }
    return _slurp($path);
}

# the program of a QR tool on the PATH of the chat (zbarimg reads, qrencode writes); undef when it is not there
sub _program {
    my ($name) = @_;
    my @dirs = grep {length} split m/:/, $::ORIG_ENV{PATH} // '';
    my ($found) = grep {-f $_ and -x _} map {"$_/$name"} @dirs;
    return $found;
}

# qr_decode: the text of the QR codes in a picture of the workspace (zbarimg). zbarimg exits 4 when it finds
# no code: that is the answer "no code", and the tool says so.
sub qr_decode_3b1e {
    my ($t_args) = @_;
    my $in = utils::trim($t_args->[0] // '');
    die "no picture to read is given\n" unless length $in;
    my $program = _program('zbarimg') or die "zbarimg is not installed (the zbar-tools package)\n";
    my $src = _path($in);
    die "not a file: $src\n" unless -f $src;
    my $max = 52428800; # 50 MB, as convert
    die sprintf("%s is %d bytes, more than 50 MB\n", $src, -s $src) if -s $src > $max;
    die "not a picture zbarimg reads here (PNG, JPEG, GIF, BMP or TIFF): $src\n"
        unless _picture_ok(_read_bytes($src, 16));
    my $read = sub {
        my ($out) = @_;
        $out //= '';
        $out =~ s/\n\z//;
        die "no QR code found in $in\n" unless length $out;
        return "QR code in $in:\n$out";
    };
    my $run = _run(sub {
        exec {$program} 'zbarimg', '--quiet', '--raw', $src
            or die "cannot exec zbarimg: $!\n";
    }, exit_ok => [0, 4]);
    return $read->($run) unless ref($run) eq 'tools::job';
    my $inner = $run->{finish};
    $run->{finish} = sub { return $read->($inner->(@_)) };
    return $run;
}

# qr_encode: a text as a QR code, a PNG in the workspace (qrencode). The picture is written to a temp file next
# to the output, which it replaces only when the whole thing worked. The text comes after "--", so a text that
# starts with '-' is still a text.
sub qr_encode_9d42 {
    my ($t_args) = @_;
    my $text = $t_args->[0] // '';
    my ($out, $size, $level) = map {utils::trim($t_args->[$_] // '')} 1 .. 3;
    die "no text to encode is given\n" unless length $text;
    die "the text can not hold a NUL byte\n" if index($text, "\0") >= 0;
    my $program = _program('qrencode') or die "qrencode is not installed (the qrencode package)\n";
    $out = 'qr.png' unless length $out;
    my $dest = _path($out);
    my ($ext) = $dest =~ m/\.([A-Za-z0-9]+)\z/;
    die "the output must end in .png: $dest\n" unless defined $ext and lc($ext) eq 'png';
    die "can not write $dest: it is a link or a directory\n" if -l $dest or -d $dest;
    $size = 8 unless length $size;
    die "size must be from 1 to 32 pixels a square: $size\n"
        unless $size =~ m/\A\d+\z/ and $size >= 1 and $size <= 32;
    $level = length $level ? uc $level : 'M';
    die "level must be L, M, Q or H: $level\n" unless $level =~ m/\A[LMQH]\z/;

    (my $tmp = $dest) =~ s{([^/]*)\z}{.aicli-qr-$$-$1};
    my $publish = sub {
        my ($to, $ok);
        $ok = eval {
            -f $tmp or die "qrencode wrote no picture\n";
            (_image_type(_read_bytes($tmp)) // '') eq 'image/png' or die "qrencode wrote no PNG\n";
            # a file of that name already there stays as it is: the code goes to the first free name
            $to = _path(free_name($out));
            die "can not write $to: it is a link or a directory\n" if -l $to or -d $to;
            _changing($to, 'qr_encode', undef, binary => 1);
            rename($tmp, $to) or die "cannot write $to: $!\n";
            1;
        };
        my $err = $@;
        unlink $tmp if -e $tmp;
        die $err unless $ok;
        return "wrote $to: a QR code of ".length($text)." bytes at level $level, $size pixels a square (".(-s $to)." bytes)";
    };
    my $run = eval {
        _run(sub {
            exec {$program} 'qrencode', '-o', $tmp, '-t', 'PNG', '-s', $size, '-l', $level, '--', $text
                or die "cannot exec qrencode: $!\n";
        });
    };
    if($@){
        my $err = $@;
        unlink $tmp;
        die $err;
    }
    return $publish->() unless ref($run) eq 'tools::job';
    my $inner = $run->{finish};
    $run->{finish} = sub {
        eval {$inner->(@_)};
        if($@){
            my $err = $@;
            unlink $tmp;
            die $err;
        }
        return $publish->();
    };
    return $run;
}

# ocr: the text of a picture of the workspace. The OCR model of the server (AI_OCR_URL, else AI_IMAGE_URL: a job of the service,
# see _image_job) reads scans, photos, handwriting and tables; tesseract (the tesseract-ocr package) reads plain printed text.
# The engine is model, tesseract, or empty: the model when the server has one, else tesseract. Tesseract's program writes its
# text to a file in the temp directory: that file is read and removed. What the program says on stderr is shown only when it fails.
sub ocr_b8e4 {
    my ($t_args) = @_;
    my ($in, $lang, $mode, $engine, $prompt, undef, $named) = map {utils::trim($t_args->[$_] // '')} 0 .. 6;
    ($engine, $named) = _ocr_named($engine, $named);
    die "no picture to read is given\n" unless length $in;
    die "the prompt is at most 1000 characters: what to extract from the picture\n"
        if length(ai::to_text($prompt)) > 1000;
    my ($use, $auto) = _ocr_engine($engine);
    my $src = _path($in);
    die "not a file: $src\n" unless -f $src;
    my $max = 52428800; # 50 MB, as convert
    die sprintf("%s is %d bytes, more than 50 MB\n", $src, -s $src) if -s $src > $max;
    if ($use eq 'tesseract') {
        return _ocr_tesseract($in, $src, $lang, $mode);
    }
    my $picture = eval {_ocr_picture($src)};
    unless ($picture) {
        my $err = $@;
        # an empty engine: Tesseract reads the picture when the model can not (a conversion failed, no ImageMagick)
        die $err unless $auto and _program('tesseract') and _tesseract_reads($src);
        return _ocr_tesseract($in, $src, $lang, $mode);
    }
    return _ocr_model($in, $picture, $prompt, $named);
}

# the engine and the model of an ocr call as they are meant: a model named as the engine, or tesseract named as the model; none, / ,
# default and auto are empty. A model that is named makes the engine model.
sub _ocr_named {
    my ($engine, $named) = map {my $v = utils::trim($_ // ''); $v =~ m/\A(?:none|\/|default|auto|null)\z/i ? '' : $v} @_[0, 1];
    ($engine, $named) = ('', $engine) if !length($named) and length($engine) and $engine !~ m/\A(?:model|tesseract)\z/i;
    return ('tesseract', '') if $named =~ m/\Atesseract\z/i;
    $named = '' if $named =~ m/\A(?:model|ocr)\z/i;
    return (length $named ? 'model' : $engine, $named);
}

# the OCR model of the server that a name means: its id, or a part of it that only one has (case and punctuation do not count)
sub _ocr_model_named {
    my ($name) = @_;
    ai::models_fresh();
    my @have = ai::ocr_models();
    my $plain = sub {lc($_[0]) =~ s/[^a-z0-9]+//gr};
    my $want = $plain->($name);
    my ($same) = grep {$plain->($_) eq $want} @have;
    return $same if defined $same;
    my @part = length $want ? grep {index($plain->($_), $want) >= 0} @have : ();
    return $part[0] if @part == 1;
    die "the OCR model '$name' is not ".(@part ? 'one model' : 'on the server').": ".(join(', ', @part ? @part : @have) || 'it lists none')."\n";
}


# the engine of an ocr call: 'model' or 'tesseract', and whether it was left to the tool (empty, or none, / , default, auto).
# The empty one is the model when the server has an OCR model, else tesseract. Asked for one that is not there, the error names the other.
sub _ocr_engine {
    my ($engine) = @_;
    $engine = lc($engine // '');
    $engine = '' if $engine =~ m/\A(?:none|\/|default|auto)\z/;
    die "engine: model, tesseract, or empty: $engine\n" unless $engine =~ m/\A(?:model|tesseract)?\z/;
    my $model = _ocr_model_ok();
    if ($engine eq 'model') {
        die "the OCR model is not available here (AI_OCR_URL, or AI_IMAGE_URL, and a server model with the ocr capability): use engine tesseract\n"
            unless $model;
        return ('model', 0);
    }
    if ($engine eq 'tesseract') {
        die "tesseract is not installed (the tesseract-ocr package): use engine model\n" unless _program('tesseract');
        return ('tesseract', 0);
    }
    return ('model', 1) if $model;
    die "no OCR is available: no OCR model here (AI_OCR_URL), and tesseract is not installed (the tesseract-ocr package)\n"
        unless _program('tesseract');
    return ('tesseract', 1);
}

# whether the OCR model is there for the chat: a base address, and the flag AI_OCR (1 always, 0 never; unset: when the server lists an OCR model)
sub _ocr_model_ok {
    return length(_ocr_base()) && ai::flag_allows('AI_OCR', 'ocr') ? 1 : 0;
}

# whether a turn with a picture has the ocr tool (provider::req) and the note that says when to use it (ai::picture_note_msgs)
sub picture_ocr {
    return (_ocr_model_ok() and available('ocr') and ai::native_calls() and !$ai::IN_AGENT) ? 1 : 0;
}

# the base address of the OCR service: AI_OCR_URL, or AI_IMAGE_URL when that is unset or empty
sub _ocr_base {
    my $base = length($::ORIG_ENV{AI_OCR_URL} // '') ? $::ORIG_ENV{AI_OCR_URL} : ($::ORIG_ENV{AI_IMAGE_URL} // '');
    $base =~ s{/+\z}{};
    return $base;
}

# the model the OCR service reads with: the one of the account's settings (else AI_OCR_MODEL) when the server lists it, else the
# first one the server lists with the capability ocr, else nanonets-ocr2-3b
sub _ocr_model_id {
    ai::models_fresh();
    my @have = ai::ocr_models();
    my $named = ai::model_setting('ocr_model', 'AI_OCR_MODEL');
    if (length $named) {
        return $named if grep {$_ eq $named} @have;
        log::info("ocr: the model $named of the settings is not on the server: ".($have[0] // 'the default')." reads");
    }
    return $have[0] // 'nanonets-ocr2-3b';
}

# whether an ocr call is a job: the model reads it (a job runs in the background, see execute_tool); tesseract runs as before
sub _ocr_is_job {
    my ($t_args) = @_;
    my ($use) = eval {_ocr_engine((_ocr_named($t_args->[3], $t_args->[6]))[0])};
    return ($use // '') eq 'model' ? 1 : 0;
}

# a picture for the OCR model: [mime, bytes]. PNG and JPEG as they are (shrunk when over AI_IMAGE_MAX, as for the vision model);
# GIF, BMP, TIFF and WebP are converted to PNG first (the first frame, in the temp directory). Dies when that is not possible.
sub _ocr_picture {
    my ($src) = @_;
    my $head = _read_bytes($src, 16);
    die "not a picture the OCR model reads here (PNG, JPEG, GIF, WebP, BMP or TIFF): $src\n" unless _picture_ok($head);
    my $type = _image_type($head) // '';
    if ($type eq 'image/png' or $type eq 'image/jpeg') {
        return _ocr_upright_picture($src);
    }
    die "ImageMagick is not installed (convert or magick): $src is read by the OCR model as PNG\n" unless _magick();
    my $tmp = ai::tmpdir()."/aicli-ocr-png-$$-".time.".png";
    my $made = eval {
        local $tools::ASYNC; # the conversion runs here, in the call, not as a job of its own
        _magick_run(in => _magick_name($src), out => _magick_name($tmp));
        -f $tmp or die "ImageMagick wrote no picture\n";
        _ocr_upright_picture($tmp);
    };
    my $err = $@;
    unlink $tmp;
    die "$src could not be converted to PNG for the OCR model: ".((split m/\n/, $err)[0] // 'unknown error')."\n" unless $made;
    return $made;
}

# the picture for the OCR model: [mime, bytes, degrees turned] (the degrees are 0 when it goes as it is). A turned copy (_ocr_turn) is
# what the model gets; the copy is removed here, and the workspace's file is never changed
sub _ocr_upright_picture {
    my ($file) = @_;
    my ($copy, $deg) = _ocr_turn($file);
    my $made = eval {
        my ($mime, $bytes) = picture_for_api($copy // $file);
        [$mime, $bytes, $deg // 0];
    };
    my $err = $@;
    unlink $copy if defined $copy;
    die $err unless $made;
    return $made;
}

# The OCR model reads a page turned by 90 degrees with many slips, and the same page upright almost without. Tesseract's orientation
# (--psm 0: its "Rotate" and "Orientation confidence" lines, on stdout or on stderr, both are read) says how far the page is turned;
# a copy of the picture is turned by ImageMagick, in the temp directory (a PNG stays PNG, a JPEG is made at quality 95). Returns
# (the copy, the degrees), or nothing: the picture goes as it is when a program is missing or fails, says too few characters, is
# unsure (a confidence below 2) or is upright. Such a failure is logged, not an error of the call.
sub _ocr_turn {
    my ($file) = @_;
    my $program = _program('tesseract');
    return unless $program and _magick();
    # tesseract does not look at a photo's own orientation (EXIF), ImageMagick and the OCR model do: it is asked about a copy that is
    # turned by that already, so that a phone's photo is not turned twice
    my $is_jpeg = (_image_type(_read_bytes($file, 16)) // '') eq 'image/jpeg';
    my $look = $is_jpeg ? ai::tmpdir()."/aicli-ocr-look-$$-".time.".jpg" : $file;
    my $out = eval {
        local $tools::ASYNC; # the check runs here, in the call (as the conversion does)
        _magick_run(in => _magick_name($file), out => _magick_name($look), quality => 95) if $is_jpeg;
        _run(sub {
            exec {$program} 'tesseract', $look, 'stdout', '--psm', '0'
                or die "cannot exec tesseract: $!\n";
        }, timeout => 15);
    };
    my $failed = $@;
    unlink $look if $is_jpeg;
    if (!defined $out) {
        my $why = ((split /\n/, $failed)[0] // 'unknown error');
        log::info("ocr: the orientation of $file is not read, it goes as it is: $why");
        return;
    }
    my ($deg) = $out =~ m/^Rotate: (\d+)/m;
    my ($conf) = $out =~ m/^Orientation confidence: ([\d.]+)/m;
    if (!defined $deg or !defined $conf) {
        my $why = ((split /\n/, $out)[0] // '');
        log::info("ocr: no orientation for $file, it goes as it is".(length $why ? ": $why" : ''));
        return;
    }
    return unless $deg =~ m/\A(?:90|180|270)\z/; # 0 is upright
    if ($conf < 2) {
        log::info("ocr: $file looks turned $deg degrees, but not surely (confidence $conf): it goes as it is");
        return;
    }
    my $ext = (_image_type(_read_bytes($file, 16)) // '') eq 'image/png' ? 'png' : 'jpg';
    my $copy = ai::tmpdir()."/aicli-ocr-upright-$$-".time.".$ext";
    my $made = eval {
        local $tools::ASYNC;
        _magick_run(in => _magick_name($file), out => _magick_name($copy), rotate => $deg, quality => 95);
        -f $copy or die "ImageMagick wrote no picture\n";
        1;
    };
    if (!$made) {
        my $why = ((split /\n/, ($@ // 'unknown error'))[0] // 'unknown error');
        unlink $copy;
        log::info("ocr: $file could not be turned $deg degrees, it goes as it is: $why");
        return;
    }
    log::info("ocr: $file is turned $deg degrees: the OCR model reads it turned upright");
    return ($copy, $deg);
}

# whether tesseract reads the picture: the formats it takes (PNG, JPEG, GIF, BMP, TIFF), not WebP
sub _tesseract_reads {
    my ($src) = @_;
    my $head = _read_bytes($src, 16);
    return _picture_ok($head) && (_image_type($head) // '') ne 'image/webp' ? 1 : 0;
}

# the OCR model's read of a picture: a job of the service (POST /v1/ocr/jobs), followed until its text is there (see _image_job).
# The text is the job's content; a failed job is its reason, and the hint to read with tesseract when it is installed.
sub _ocr_model {
    my ($in, $picture, $prompt, $named) = @_;
    my ($mime, $bytes, $deg) = @$picture;
    my $model = length($named // '') ? _ocr_model_named($named) : _ocr_model_id();
    my %body = (model => $model, image => MIME::Base64::encode_base64($bytes, ''));   # no max_tokens: the server takes the model's own limit
    $body{prompt} = ai::to_text($prompt) if length $prompt;   # what to extract (the model's own reading when it is empty)
    my $data = JSON::XS->new->utf8->canonical->encode(\%body);
    my $proxy = $::ORIG_ENV{AI_OCR_PROXY} // '';   # the service is near: no proxy, unless AI_OCR_PROXY says so
    $proxy = '' if $proxy =~ m/^(?:none|off|direct|no)$/i;
    return _image_job(base => _ocr_base(), data => $data, proxy => $proxy, jobs => '/v1/ocr/jobs', env => 'AI_OCR', what => 'ocr',
                      accept => 'application/json', refused => 'the OCR service refused the picture',
                      busy => 'the OCR service is busy with other pictures', reading => 'reading',
                      finish => sub { _finish_ocr($_[0], $in, $model, $deg) });
}

# The result of an OCR read: the text of the picture, its "[aicli file]" line when the text is saved beside the picture (NAME.txt),
# and the note for the model last. The page shows the text, not the note (ocr_split); the model gets all of it.
our $OCR_NOTE_START = "\n(The user sees this whole text in the chat already";
sub ocr_result {
    my ($in, $engine, $text, $saved, $why, $deg) = @_;
    $text = ai::to_text($text // '');
    $text =~ s/\s+\z//;
    my $tail = "Do not write it out again: say in a sentence that it is read, or answer what the user asked about it.)";
    my $reason = $why // 'unknown error';
    $reason .= '.' unless $reason =~ m/[.!?]\z/;
    my $turn = $deg ? "The picture was turned $deg degrees to read it upright. " : '';
    my $note = defined $saved
        ? "(The user sees this whole text in the chat already, and it is saved as $saved. $turn$tail"
        : "(The user sees this whole text in the chat already. It is not saved as a file: $reason $turn$tail";
    return ai::to_text("text of $in ($engine):\n").$text."\n".(defined $saved ? "[aicli file] $saved\n" : '').$note;
}

# the parts of an OCR result (ocr_result): the picture's name, the engine and the text, without the file line and the note. Empty
# when the text is not an OCR result.
sub ocr_split {
    my ($r) = @_;
    return unless ($r // '') =~ m/\Atext of ([^\n]+?) \(([^\n()]+)\):\n/;
    my ($in, $engine) = ($1, $2);
    my $body = substr($r, $+[0]);
    my $at = rindex($body, $OCR_NOTE_START);
    return if $at < 0;
    $body = substr($body, 0, $at);
    $body =~ s/\n\[aicli file\] [^\n]*//g;
    $body =~ s/\s+\z//;
    return ($in, $engine, $body);
}

# the block of an OCR text on the page (the live event and the job's record): {name, engine, text}, none for another tool
sub ocr_block {
    my ($k, $result) = @_;
    return unless ($k // '') eq 'ocr';
    my ($name, $engine, $text) = ocr_split($result) or return;
    return {name => ai::web_text($name), engine => ai::web_text($engine), text => ai::web_text($text)};
}

# The OCR text beside its picture, as NAME.txt (a taken name goes to the next free one, as a picture or a sound does), written as
# the audio is. Returns (the workspace name it is saved under, undef) or (undef, why it is not saved): the text is in the result either way.
sub _ocr_save {
    my ($in, $text) = @_;
    (my $name = $in) =~ s/\.[^.\/]*\z//;
    $name .= '.txt';
    my ($to, $ok);
    my $changes = scalar(@tools::CHANGES);
    $ok = eval {
        _path($name); # refused here when it is outside the workspace
        $to = free_name($name);
        my $path = _path($to);
        die "it is a link or a directory: $to\n" if -l $path or -d $path;
        _write_whole($path, ai::to_bytes($text)."\n", 'ocr', $to);
        1;
    };
    # the text is shown as the block, not as the diff of a file change (a change would take the call's result line, and a job's
    # change would go to the next call's diff); the undo journal keeps the change (_changing)
    splice(@tools::CHANGES, $changes);
    return ($to, undef) if $ok;
    my $why = ((split /\n/, ($@ // 'unknown error'))[0] // 'unknown error');
    $why =~ s/\s+\z//;
    return (undef, $why);
}

# the result of a read that has its text: the text is saved beside the picture, and the result says where (or why not)
sub _ocr_done {
    my ($in, $engine, $text, $deg) = @_;
    $text = ai::to_text($text // '');
    $text =~ s/\s+\z//;
    my ($saved, $why) = _ocr_save($in, $text);
    return ai::to_bytes(ocr_result($in, $engine, $text, $saved, $why, $deg));
}

# the text of an OCR job's content (JSON: text), as the tool's result; a failed job is an error with its reason
sub _finish_ocr {
    my ($r, $in, $model, $deg) = @_;
    if (defined $r->{error}) {
        my $hint = $r->{error} !~ m/\Acancelled/ && _program('tesseract')
            ? " (call ocr again with engine tesseract to read it with Tesseract)" : '';
        die "$r->{error}$hint\n";
    }
    my $reply = eval {JSON::XS->new->utf8->decode($r->{body} // '')};
    die "the OCR service sent no text: its answer is not JSON\n" unless ref($reply) eq 'HASH';
    my $text = ai::to_text($reply->{text} // '');
    $text =~ s/\s+\z//;
    die "no text found in $in\n" unless length $text;
    $text .= _ocr_cut($reply->{finish_reason});
    return _ocr_done($in, $model, $text, $deg);
}

# the last line of a text that is not whole (the service's finish_reason: length, repeat), "" for a whole one. It is part of the text:
# the user sees it in the block and in the saved file, and the model reads it
sub _ocr_cut {
    my ($finish) = @_;
    my $why = {length => "the model's limit for one picture is reached", repeat => 'the model began to repeat itself'}->{$finish // ''};
    return defined $why ? "\n\n[The text is cut off here: $why. The rest of the picture is not read; a part of it as its own picture may read whole.]" : '';
}

# the text of a picture by tesseract (the program, its language and page mode); see ocr_b8e4
sub _ocr_tesseract {
    my ($in, $src, $lang, $mode) = @_;
    my $program = _program('tesseract') or die "tesseract is not installed (the tesseract-ocr package)\n";
    $lang = 'eng' unless length $lang;
    die "the language is a name such as eng, or several joined with +, such as eng+nld: $lang\n"
        unless $lang =~ m/\A[a-z_]{2,20}(?:\+[a-z_]{2,20})*\z/;
    $mode = 3 unless length $mode;
    die "the page mode must be a number from 0 to 13: $mode\n"
        unless $mode =~ m/\A\d+\z/ and $mode <= 13;
    die "not a picture tesseract reads here (PNG, JPEG, GIF, BMP or TIFF): $src\n"
        unless _picture_ok(_read_bytes($src, 16));
    my $base = ai::tmpdir()."/aicli-ocr-$$-".time; # tesseract adds .txt to it
    my $read = sub {
        my $txt = "$base.txt";
        my $text = -f $txt ? _slurp($txt) : '';
        unlink $txt;
        $text =~ s/\s+\z//;
        die "no text found in $in\n" unless length $text;
        return _ocr_done($in, $lang, $text);
    };
    my $run = eval {
        _run(sub {
            exec {$program} 'tesseract', $src, $base, '-l', $lang, '--psm', $mode
                or die "cannot exec tesseract: $!\n";
        });
    };
    if($@){
        my $err = $@;
        unlink "$base.txt";
        die $err;
    }
    return $read->() unless ref($run) eq 'tools::job';
    my $inner = $run->{finish};
    $run->{finish} = sub {
        my $out = eval {$inner->(@_)};
        if($@){
            my $err = $@;
            unlink "$base.txt";
            die $err;
        }
        return $read->();
    };
    return $run;
}

# a picture for the model: read in the workspace, checked to be a format the
# APIs take, queued for the next message (see ai::handle_llm_response)
sub image_4e0b {
    my ($t_args) = @_;
    die "a sub-agent cannot look at pictures\n" if $tools::ASYNC;
    my $path = _path($t_args->[0]);
    die "not a file: $path\n" unless -f $path;
    my ($mime, $bytes, $note) = picture_for_api($path);
    push @tools::IMAGES, {path => ai::to_text($path), mime => $mime, data => MIME::Base64::encode_base64($bytes, '')};
    return "[OK] image attached: $path ($mime, ".length($bytes)." bytes$note), it comes with the next message";
}

# a picture file as the APIs take it: ($mime, $bytes, $note). Over AI_IMAGE_MAX (5 MB by default, the smallest limit of the
# APIs) a smaller JPEG copy goes instead, when ImageMagick can make one; $note says so.
sub picture_for_api {
    my ($path) = @_;
    my $size = -s $path;
    my $max  = $::ORIG_ENV{AI_IMAGE_MAX} // 5242880;
    my $mime = _image_type(_read_bytes($path, 16))
        or die "not a PNG, JPEG, GIF or WebP image: $path\n";
    if($max and $size > $max){
        my ($small) = eval {_shrink($path, $max)};
        die sprintf("%s is %d bytes, more than AI_IMAGE_MAX (%d), and could not be made smaller%s\n",
            $path, $size, $max, $@ ? ": ".((split m/\n/, $@)[0] // '') : '')
            unless defined $small;
        my ($bytes, $small_mime) = @$small;
        return ($small_mime, $bytes, ", made from $size bytes");
    }
    return ($mime, _read_bytes($path), '');
}

# look at a picture with a vision model: the picture and the question go to the model (the chat's own, or the one named), and
# its answer comes back as the tool's text. The default is the one the picture turns use (ai::vision_label), else ai::vision_default.
sub look_6d2e {
    my ($t_args) = @_;
    die "a sub-agent cannot ask a vision model\n" if $tools::ASYNC;
    my $in       = utils::trim($t_args->[0] // '');
    my $question = utils::trim($t_args->[1] // '');
    my $name     = utils::trim($t_args->[2] // '');
    die "no picture is given\n" unless length $in;
    my $path = _path($in);
    die "not a file: $path\n" unless -f $path;
    my $prefix = "$ai::AI_PROVIDER/";
    my $label;
    if(length $name){
        $label = ai::vision_pick($name)
            or die "$name is not a vision model the server lists for $ai::AI_PROVIDER (the vision models: "
                .join(', ', map {s/\A\Q$prefix\E//r} ai::vision_models()).")\n";
    } else {
        $label = ai::vision_label() // ai::vision_default()
            or die "no vision model is listed for $ai::AI_PROVIDER (the server's models list has none with the capability vision)\n";
    }
    my ($mime, $bytes) = picture_for_api($path);
    my $answer = ask_vision($label, $mime, $bytes, $question, $path);
    return "answer of $label about $in:\n$answer";
}

# ask a medical model: the question (and a picture, when one is given and the model sees pictures) goes to a model the server
# lists with the capability medical, as a request of its own (no history, no tools); its answer comes back as the tool's text
sub ask_medical_7c15 {
    my ($t_args) = @_;
    die "a sub-agent cannot ask a medical model\n" if $tools::ASYNC;
    my $question = utils::trim($t_args->[0] // '');
    my $in       = utils::trim($t_args->[1] // '');
    my $name     = utils::trim($t_args->[2] // '');
    $in   = '' if $in =~ m{\A(?:none|null|/)\z}i;
    $name = '' if $name =~ m{\A(?:none|null|/|default)\z}i;
    die "no question is given\n" unless length $question;
    my $prefix = "$ai::AI_PROVIDER/";
    my @medical = ai::medical_models();
    die "no medical model is listed for $ai::AI_PROVIDER (the server's models list has none with the capability medical)\n"
        unless @medical;
    my $label = $medical[0];
    if(length $name){
        my ($hit) = grep {$_ eq $name or $_ eq "$prefix$name"} @medical;
        ($hit) = grep {index(lc($_), lc($name)) >= 0} @medical unless $hit; # a loose name: medgemma
        die "$name is not a medical model the server lists for $ai::AI_PROVIDER (the medical models: "
            .join(', ', map {s/\A\Q$prefix\E//r} @medical).")\n" unless $hit;
        $label = $hit;
    }
    my @images;
    if(length $in){
        my $path = _path($in);
        die "not a file: $path\n" unless -f $path;
        die "the medical model $label does not see pictures: ask without the picture, or look at it with a vision model first\n"
            unless grep {$_ eq 'vision'} @{$ai::MODEL_CAPS{$label} // []};
        my ($mime, $bytes) = picture_for_api($path);
        @images = ({path => ai::to_text($path), mime => $mime, data => MIME::Base64::encode_base64($bytes, '')});
    }
    (my $id = $label) =~ s/\A\Q$prefix\E//;
    my @msgs = ({role => 'user', content => ai::to_text($question), (@images ? (images => \@images) : ())});
    my ($resp, $err, $info) = do {
        local $ai::SESSION_MODEL = $id;
        # its thinking: AI_MEDICAL_THINKING (off by default: a consultation of seconds, not of a minute), not the session's
        local $ai::THINKING_OVERRIDE = ai::thinking_norm($::ORIG_ENV{AI_MEDICAL_THINKING} // 'off') // 'off';
        local $ai::FORCE_PICTURES = @images ? 1 : $ai::FORCE_PICTURES;
        local $ai::PLAIN_ANSWER = 1;   # no tools in this request: a tool call would come back as no answer
        local $ai::TURN_PICTURES = 0;
        ai::request_completion(\@msgs, quiet => 1);
    };
    die "the medical model $label failed: $err\n" if defined $err and !length($resp // '');
    ai::record_usage(\@msgs, $resp, $info);
    my $answer = ai::strip_thinking($resp // '') =~ s/\A\s+//r =~ s/\s+\z//r;
    die "the medical model $label gave no answer\n" unless length $answer;
    return "answer of $label".(length $in ? " (with the picture $in)" : '').":\n$answer";
}

# TranslateGemma's languages (its chat template's codes and names): a language given by its English name is sent as its code
our %LANG_NAME = map {split / /, $_, 2} split /\|/, join '', map {s/\A\s+//r =~ s/\s+\z//r} split /\n/, <<'EOL';
    aa Afar|ab Abkhazian|af Afrikaans|ak Akan|am Amharic|an Aragonese|ar Arabic|as Assamese|az Azerbaijani|
    ba Bashkir|be Belarusian|bg Bulgarian|bm Bambara|bn Bengali|bo Tibetan|br Breton|bs Bosnian|ca Catalan|
    ce Chechen|co Corsican|cs Czech|cv Chuvash|cy Welsh|da Danish|de German|dv Divehi|dz Dzongkha|ee Ewe|el Greek|
    en English|eo Esperanto|es Spanish|et Estonian|eu Basque|fa Persian|ff Fulah|fi Finnish|fo Faroese|fr French|
    fy Western Frisian|ga Irish|gd Scottish Gaelic|gl Galician|gn Guarani|gu Gujarati|gv Manx|ha Hausa|he Hebrew|
    hi Hindi|hr Croatian|ht Haitian|hu Hungarian|hy Armenian|ia Interlingua|id Indonesian|ie Interlingue|ig Igbo|
    ii Sichuan Yi|ik Inupiaq|io Ido|is Icelandic|it Italian|iu Inuktitut|ja Japanese|jv Javanese|ka Georgian|
    ki Kikuyu|kk Kazakh|kl Kalaallisut|km Central Khmer|kn Kannada|ko Korean|ks Kashmiri|ku Kurdish|kw Cornish|
    ky Kyrgyz|la Latin|lb Luxembourgish|lg Ganda|ln Lingala|lo Lao|lt Lithuanian|lu Luba-Katanga|lv Latvian|
    mg Malagasy|mi Maori|mk Macedonian|ml Malayalam|mn Mongolian|mr Marathi|ms Malay|mt Maltese|my Burmese|
    nb Norwegian Bokmål|nd North Ndebele|ne Nepali|nl Dutch|nn Norwegian Nynorsk|no Norwegian|nr South Ndebele|
    nv Navajo|ny Chichewa|oc Occitan|om Oromo|or Oriya|os Ossetian|pa Punjabi|pl Polish|ps Pashto|pt Portuguese|
    qu Quechua|rm Romansh|rn Rundi|ro Romanian|ru Russian|rw Kinyarwanda|sa Sanskrit|sc Sardinian|sd Sindhi|
    se Northern Sami|sg Sango|si Sinhala|sk Slovak|sl Slovenian|sn Shona|so Somali|sq Albanian|sr Serbian|ss Swati|
    st Southern Sotho|su Sundanese|sv Swedish|sw Swahili|ta Tamil|te Telugu|tg Tajik|th Thai|ti Tigrinya|
    tk Turkmen|tl Tagalog|tn Tswana|to Tonga|tr Turkish|ts Tsonga|tt Tatar|ug Uyghur|uk Ukrainian|ur Urdu|uz Uzbek|
    ve Venda|vi Vietnamese|vo Volapük|wa Walloon|wo Wolof|xh Xhosa|yi Yiddish|yo Yoruba|za Zhuang|zh Chinese|
    zu Zulu
EOL
our %LANG_CODE = map {(lc($LANG_NAME{$_}) => $_)} keys %LANG_NAME;

# a language as TranslateGemma takes it: a code as it is (nl, de-DE, pt_BR as pt-BR), an English name as its code (Dutch: nl);
# dies when it is neither
sub lang_code {
    my ($l, $what) = @_;
    $l = utils::trim($l // '');
    return $l =~ s/_/-/gr if $l =~ m/\A[a-z]{2,3}(?:[-_][A-Za-z0-9]{2,8})*\z/;
    return $LANG_CODE{lc $l} if exists $LANG_CODE{lc $l};
    return $LANG_CODE{lc $1} if $l =~ m/\A(\S+)\s*\(/ and exists $LANG_CODE{lc $1}; # German (Germany)
    die "$what language '$l' is not known: give a code (nl, de, pt-BR) or an English name (Dutch, German)\n";
}

# translate a text: it goes to a model the server lists with the capability translation, as a request of its own (no history,
# no tools) in TranslateGemma's form (the text with its source and target codes); with no source, as the instruction its
# template writes, in a plain turn. The translation comes back as the tool's text
sub translate_4e2b {
    my ($t_args) = @_;
    die "a sub-agent cannot ask a translation model\n" if $tools::ASYNC;
    my $text   = $t_args->[0] // '';
    my ($target, $source, $name, $image, $file, $output) = map {utils::trim($t_args->[$_] // '')} 1 .. 6;
    $_ = '' for grep {m{\A(?:none|null|/|auto|unknown|default)\z}i} $source, $name, $image, $file, $output;
    my $given = grep {$_} length(utils::trim($text)) > 0, length($image) > 0, length($file) > 0;
    die "no text, image or file is given\n" unless $given;
    die "give one of text, image or file, not more\n" if $given > 1;
    die "no target language is given\n" unless length $target;
    my $tc = lang_code($target, 'the target');
    my $sc = length $source ? lang_code($source, 'the source') : undef;
    my $prefix = "$ai::AI_PROVIDER/";
    my @models = ai::translation_models();
    die "no translation model is listed for $ai::AI_PROVIDER (the server's models list has none with the capability translation)\n"
        unless @models;
    my $label = $models[0];
    if(length $name){
        my ($hit) = grep {$_ eq $name or $_ eq "$prefix$name"} @models;
        ($hit) = grep {index(lc($_), lc($name)) >= 0} @models unless $hit; # a loose name: translategemma
        die "$name is not a translation model the server lists for $ai::AI_PROVIDER (the translation models: "
            .join(', ', map {s/\A\Q$prefix\E//r} @models).")\n" unless $hit;
        $label = $hit;
    }
    (my $id = $label) =~ s/\A\Q$prefix\E//;
    my $tname = $LANG_NAME{$tc =~ s/-.*//r} // $tc;
    my $ask = sub {
        my ($msg, $pictures) = @_;
        my @msgs = ($msg);
        my ($resp, $err, $info) = do {
            local $ai::SESSION_MODEL = $id;
            local $ai::THINKING_OVERRIDE = 'off';
            local $ai::PLAIN_ANSWER = 1;   # no tools in this request
            local $ai::TURN_PICTURES = 0;
            local $ai::FORCE_PICTURES = $pictures ? 1 : undef;
            ai::request_completion(\@msgs, quiet => 1);
        };
        die "the translation model $label failed: $err\n" if defined $err and !length($resp // '');
        ai::record_usage(\@msgs, $resp, $info);
        my $answer = ai::strip_thinking($resp // '') =~ s/\A\s+//r =~ s/\s+\z//r;
        die "the translation model $label gave no answer\n" unless length $answer;
        return $answer;
    };
    my $plain = sub {"Produce only the $tname ($tc) translation, without any additional explanations or "
        ."commentary. Please translate the following text into $tname:\n\n\n".utils::trim($_[0])};
    my $one = sub {
        my ($t) = @_;
        return $ask->(defined $sc
            ? {role => 'user', content => ai::to_text($t), translate => {source => $sc, target => $tc}}
            : {role => 'user', content => ai::to_text($plain->($t))});
    };
    my ($answer, $what);
    if(length $image){
        die "$label does not see pictures (the server lists no vision for it)\n"
            unless grep {$_ eq 'vision'} @{$ai::MODEL_CAPS{$label} // []};
        my $src = _path($image);
        die "not a file: $src\n" unless -f $src;
        die sprintf("%s is %d bytes, more than 50 MB\n", $src, -s $src) if -s $src > 52428800;
        my $bytes = _read_bytes($src);
        my $mime = _image_type($bytes) // '';
        die "the translation model reads PNG and JPEG pictures: convert $image to .png first\n"
            unless $mime eq 'image/png' or $mime eq 'image/jpeg';
        my $pic = {path => ai::to_text($image), mime => $mime, data => MIME::Base64::encode_base64($bytes, '')};
        $answer = $ask->(defined $sc
            ? {role => 'user', content => '', translate => {source => $sc, target => $tc, image => $pic}}
            : {role => 'user', images => [$pic], content => ai::to_text("Translate the text in this picture into $tname ($tc). "
                ."Produce only the $tname translation, without any additional explanations, alternatives or commentary.")}, 1);
        $what = "the text of $image";
    } elsif(length $file){
        my $src = _path($file);
        my $doc = _document_text($src);
        die "$file has no text to translate (a scan needs ocr first)\n" unless $doc =~ m/\S/;
        my @parts = _translation_parts($doc, $::ORIG_ENV{AI_TRANSLATE_PART} // 3000);
        my @out;
        for my $i (0 .. $#parts) {
            log::info(sprintf("TRANSLATE: %s part %d of %d (%d characters)", $file, $i + 1, scalar @parts, length $parts[$i]));
            push @out, $one->($parts[$i]);
        }
        $answer = join "\n\n", @out;
        $what = sprintf("%s (%d part%s)", $file, scalar @parts, @parts == 1 ? '' : 's');
    } else {
        $answer = $one->($text);
    }
    my $head = "translation by $label (".($sc // '?')." to $tc)".(defined $what ? " of $what" : '');
    if(length $output){
        my $dest = _path($output);
        die "can not write $dest: it is a link or a directory\n" if -l $dest or -d $dest;
        my $bytes = ai::to_bytes($answer)."\n";
        _changing($dest, 'translate', $bytes);
        open(my $fh, '>:raw', $dest) or die "cannot write $dest: $!\n";
        print {$fh} $bytes or die "cannot write $dest: $!\n";
        close($fh) or die "cannot write $dest: $!\n";
        return sprintf("%s, written to %s (%d characters)\n[aicli file] %s", $head, $output, length($answer), $output);
    }
    return "$head:\n$answer";
}

# A document's text in parts of at most about $max characters for the translation model, cut between paragraphs (a longer
# paragraph between sentences, a longer sentence where it must): each part a request of its own
sub _translation_parts {
    my ($text, $max) = @_;
    $text = ai::to_text($text);
    $max = 3000 unless $max and $max >= 200;
    my (@parts, $cur);
    $cur = '';
    my $flush = sub { push @parts, $cur if $cur =~ m/\S/; $cur = '' };
    for my $para (split m/\n[ \t]*\n+/, $text) {
        next unless $para =~ m/\S/;
        my @pieces = length($para) <= $max ? ($para) : split m/(?<=[.!?])\s+/, $para;
        for my $p (@pieces) {
            while(length $p > $max){ # a sentence longer than a part: cut it
                $flush->();
                push @parts, substr($p, 0, $max, '');
            }
            $flush->() if length($cur) and length($cur) + length($p) + 2 > $max;
            $cur .= (length $cur ? ($p eq $pieces[0] ? "\n\n" : ' ') : '').$p;
        }
    }
    $flush->();
    return @parts;
}

# read_document: a document's text, as the answer or into output
sub read_document_7a3e {
    my ($t_args) = @_;
    my ($in, $output) = map {utils::trim($t_args->[$_] // '')} 0 .. 1;
    $output = '' if $output =~ m{\A(?:none|null|/)\z}i;
    die "no document is given\n" unless length $in;
    my $src = _path($in);
    my $text = _document_text($src);
    my $chars = length ai::to_text($text);
    if(length $output){
        my $dest = _path($output);
        die "can not write $dest: it is a link or a directory\n" if -l $dest or -d $dest;
        _changing($dest, 'read_document', $text);
        open(my $fh, '>:raw', $dest) or die "cannot write $dest: $!\n";
        print {$fh} $text or die "cannot write $dest: $!\n";
        close($fh) or die "cannot write $dest: $!\n";
        return "[OK] the text of $in ($chars characters) written to $output";
    }
    die "$in has no text (a scanned PDF or picture needs ocr)\n" unless $text =~ m/\S/;
    my $max = $::ORIG_ENV{AI_DOCUMENT_MAX} // 60000;
    if($max and $chars > $max){
        my $t = ai::to_text($text);
        return ai::to_bytes(substr($t, 0, $max))
            ."\n[cut: the document has $chars characters, the first $max are above; read_document with an output file gives all of it]";
    }
    return $text;
}

# The text of a document (UTF-8 bytes), by its first bytes, not its name: a zip (Word .docx, OpenDocument, PowerPoint .pptx,
# Excel .xlsx) is read here in Perl; an OLE file (.doc, .xls, .ppt) and RTF by catdoc's programs, a PDF by pdftotext (the
# programs of the chat's PATH, with a time limit); plain text as it is. Dies with what is wrong or missing.
sub _document_text {
    my ($src) = @_;
    die "not a file: $src\n" unless -f $src;
    my $max = $::ORIG_ENV{AI_DOCUMENT_FILE_MAX} // 52428800; # 50 MB
    die sprintf("%s is %d bytes, more than AI_DOCUMENT_FILE_MAX (%d)\n", $src, -s $src, $max) if $max and -s $src > $max;
    my $head = _read_bytes($src, 8);
    return _zip_document_text($src) if substr($head, 0, 4) eq "PK\x03\x04";
    my $prog = sub {
        my ($name, $package, @argv) = @_;
        my $p = _program($name) or die "$name is not installed (the $package package): it reads this kind of document\n";
        my ($out, $exit, $sig, $why) = utils::fork_run(sub {
            open(STDERR, '>', '/dev/null') or die "cannot send the errors of $name to /dev/null: $!\n";
            exec {$p} $name, @argv or die "cannot exec $name: $!\n";
        }, timeout => 120);
        die "$name: $why\n" if $why;
        die "$name stopped by signal $sig\n" if $sig;
        die "$name could not read $src (exit $exit)\n" if $exit;
        return $out // '';
    };
    if($head eq "\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1"){ # OLE: Word 97-2003, or Excel, PowerPoint by the name
        return $prog->('xls2csv', 'catdoc', '-d', 'utf-8', $src) if $src =~ m/\.xls\z/i;
        return $prog->('catppt', 'catdoc', '-d', 'utf-8', $src) if $src =~ m/\.pps?t?\z/i;
        return $prog->('catdoc', 'catdoc', '-d', 'utf-8', '-w', $src);
    }
    return $prog->('catdoc', 'catdoc', '-d', 'utf-8', '-w', $src) if substr($head, 0, 5) eq '{\\rtf';
    return $prog->('pdftotext', 'poppler-utils', '-enc', 'UTF-8', '-layout', $src, '-') if substr($head, 0, 5) eq '%PDF-';
    my $bytes = _slurp($src);
    my $copy = $bytes;
    die "$src is not a document read_document knows (Word, OpenDocument, PowerPoint, Excel, RTF, PDF or text)\n"
        if $bytes =~ m/\x00/ or ($bytes =~ m/[\x80-\xff]/ and !utf8::decode($copy));
    return $bytes;
}

# The text of a zipped office document: the members it keeps its text in, read with IO::Uncompress::Unzip (core Perl), the
# XML's paragraphs as lines, its tabs and breaks kept, the tags dropped and the entities decoded
sub _zip_document_text {
    my ($src) = @_;
    utils::load_cpan("IO::Uncompress::Unzip");
    my $u = IO::Uncompress::Unzip->new($src)
        or die "cannot read $src as a zip: $IO::Uncompress::Unzip::UnzipError\n";
    my (%m, $total);
    for(my $status = 1; $status > 0; $status = $u->nextStream){
        my $name = $u->getHeaderInfo->{Name} // '';
        my $want = $name =~ m{\A(?:word/document\.xml|content\.xml|ppt/slides/slide\d+\.xml|xl/sharedStrings\.xml|xl/worksheets/sheet\d+\.xml)\z};
        my $buf = '';
        while(1){
            my $n = $u->read(my $chunk, 1 << 20);
            die "cannot read $name in $src: $IO::Uncompress::Unzip::UnzipError\n" if $n < 0;
            last if $n == 0;
            $total += $n;
            die "$src unpacks to more than 200 MB\n" if $total > 209715200;
            $buf .= $chunk if $want;
        }
        $m{$name} = $buf if $want;
    }
    $u->close;
    my $ent = sub {
        my ($t) = @_;
        $t =~ s{&#x([0-9A-Fa-f]+);}{my $c = chr(hex $1); utf8::encode($c); $c}ge;
        $t =~ s{&#(\d+);}{my $c = chr($1); utf8::encode($c); $c}ge;
        my %e = (lt => '<', gt => '>', quot => '"', apos => "'", amp => '&');
        $t =~ s{&(lt|gt|quot|apos|amp);}{$e{$1}}g;
        return $t;
    };
    my $strip = sub {
        my ($x) = @_;
        $x =~ s{<[^>]*>}{}g;
        return $ent->($x);
    };
    if(defined $m{'word/document.xml'}){ # Word
        my $x = $m{'word/document.xml'};
        $x =~ s{<w:(?:instrText|delText)\b[^>]*>.*?</w:(?:instrText|delText)>}{}gs; # field codes, deleted text
        $x =~ s{<w:tab/>}{\t}g;
        $x =~ s{<w:(?:br|cr)\b[^>]*/>}{\n}g;
        $x =~ s{</w:tc>}{\t}g;
        $x =~ s{</w:p>}{\n}g;
        return $strip->($x) =~ s/\t\n/\n/gr;
    }
    my @slides = sort {($a =~ /(\d+)/)[0] <=> ($b =~ /(\d+)/)[0]} grep {m{\Appt/slides/}} keys %m;
    if(@slides){ # PowerPoint: the slides in order, each under its number
        my @out;
        for my $i (0 .. $#slides) {
            my $x = $m{$slides[$i]};
            $x =~ s{<a:br\b[^>]*/>}{\n}g;
            $x =~ s{</a:p>}{\n}g;
            push @out, "--- slide ".($i + 1)." ---\n".$strip->($x);
        }
        return join "\n", @out;
    }
    my @sheets = sort {($a =~ /(\d+)/)[0] <=> ($b =~ /(\d+)/)[0]} grep {m{\Axl/worksheets/}} keys %m;
    if(@sheets){ # Excel: each sheet's rows, the cells tab-separated (shared strings resolved)
        my @shared;
        while(($m{'xl/sharedStrings.xml'} // '') =~ m{<si>(.*?)</si>}gs){
            my $si = $1;
            push @shared, join '', map {$strip->($_)} $si =~ m{<t\b[^>]*>(.*?)</t>}gs;
        }
        my @out;
        for my $i (0 .. $#sheets) {
            my @rows;
            while($m{$sheets[$i]} =~ m{<row\b[^>]*>(.*?)</row>}gs){
                my $row = $1;
                my @cells;
                while($row =~ m{<c\b([^>]*?)(?:/>|>(.*?)</c>)}gs){
                    my ($attr, $body) = ($1, $2 // '');
                    my ($type) = $attr =~ m{\bt="([^"]*)"};
                    my ($v) = $body =~ m{<v>(.*?)</v>}s;
                    push @cells, ($type // '') eq 's' ? ($shared[$v // -1] // '')
                        : ($type // '') eq 'inlineStr' ? join('', map {$strip->($_)} $body =~ m{<t\b[^>]*>(.*?)</t>}gs)
                        : $ent->($v // '');
                }
                push @rows, join "\t", @cells;
            }
            push @out, "--- sheet ".($i + 1)." ---", @rows;
        }
        return join("\n", @out)."\n";
    }
    if(defined $m{'content.xml'}){ # OpenDocument: text, spreadsheet, presentation
        my $x = $m{'content.xml'};
        $x =~ s{<text:s\s+text:c="(\d+)"\s*/>}{' ' x $1}ge;
        $x =~ s{<text:s\s*/>}{ }g;
        $x =~ s{<text:tab\s*/>}{\t}g;
        $x =~ s{<text:line-break\s*/>}{\n}g;
        $x =~ s{</table:table-cell>}{\t}g;
        $x =~ s{</table:table-row>}{\n}g;
        $x =~ s{</text:(?:p|h)>}{\n}g;
        return $strip->($x) =~ s/\n\t/\t/gr =~ s/\t\n/\n/gr;
    }
    die "$src is a zip, but not a Word, OpenDocument, PowerPoint or Excel document\n";
}

# One question about one picture to a vision model, as a request of its own: no history, no tools. The answer's text (dies when the
# model fails or gives none). look asks this, and so does the picture check of a turn whose reader is another model (ai::picture_check).
sub ask_vision {
    my ($label, $mime, $bytes, $question, $path) = @_;
    my $prefix = "$ai::AI_PROVIDER/";
    (my $id = $label) =~ s/\A\Q$prefix\E//;
    my @msgs = ({
        role    => 'user',
        content => ai::to_text(length($question // '') ? $question : 'Describe this picture.'),
        images  => [{path => ai::to_text($path // ''), mime => $mime, data => MIME::Base64::encode_base64($bytes, '')}],
    });
    my ($resp, $err, $info) = do {
        local $ai::SESSION_MODEL = $id;
        local $ai::FORCE_PICTURES = 1; # this model is asked for the picture, whatever the chat's AI_VISION says
        local $ai::PLAIN_ANSWER = 1;   # no tools in this request: a tool call would come back as no answer
        local $ai::TURN_PICTURES = 0; # the picture note is for the chat's own turns
        ai::request_completion(\@msgs, quiet => 1);
    };
    die "the vision model $label failed: $err\n" if defined $err and !length($resp // '');
    ai::record_usage(\@msgs, $resp, $info);
    my $answer = ai::strip_thinking($resp // '') =~ s/\A\s+//r =~ s/\s+\z//r;
    die sprintf("the vision model %s gave no answer (the reply: %d characters%s)\n", $label, length($resp // ''),
        ($resp // '') =~ m/<think>/ ? ', thinking with no answer after it' : '')
        unless length $answer;
    return $answer;
}

# the format of a picture by its first bytes (undef: not one of the formats)
sub _image_type {
    my ($b) = @_;
    return 'image/png'  if substr($b, 0, 8) eq "\x89PNG\r\n\x1a\n";
    return 'image/jpeg' if substr($b, 0, 3) eq "\xFF\xD8\xFF";
    return 'image/gif'  if substr($b, 0, 6) =~ m/\AGIF8[79]a\z/;
    return 'image/webp' if substr($b, 0, 4) eq 'RIFF' and substr($b, 8, 4) eq 'WEBP';
    return;
}

# the first n bytes of a file, or all of it
sub _read_bytes {
    my ($file, $n) = @_;
    open(my $fh, '<:raw', $file)
        or die "cannot read $file: $!\n";
    local $/ = defined $n ? \$n : undef;
    my $bytes = <$fh>;
    close($fh);
    return $bytes // '';
}

# a picture ImageMagick may read here, by its first bytes: the formats of
# _image_type, and BMP and TIFF
sub _picture_ok {
    my ($b) = @_;
    return 1 if _image_type($b);
    return 1 if substr($b, 0, 2) eq 'BM';
    return 1 if substr($b, 0, 4) eq "II*\0" or substr($b, 0, 4) eq "MM\0*";
    return 0;
}

# ImageMagick: IM7 "magick" or IM6 "convert", whichever the PATH of the chat has
# first (looked up once). Undef when neither is there.
our ($MAGICK, $MAGICK_LOOKED);
sub _magick {
    return $MAGICK if $MAGICK_LOOKED;
    $MAGICK_LOOKED = 1;
    my @dirs = grep {length} split m/:/, $::ORIG_ENV{PATH} // '';
    foreach my $name (qw(magick convert)){
        foreach my $dir (@dirs){
            return $MAGICK = "$dir/$name" if -f "$dir/$name" and -x _;
        }
    }
    return $MAGICK = undef;
}

# a name as ImageMagick takes it: a relative one gets ./, so that a name like
# png:x or @x is not read as a format or a list of files. [ ] and % are refused:
# they select frames and mean escapes
sub _magick_name {
    my ($name) = @_;
    die "ImageMagick can not take the name $name: [ ] and % are not allowed in it\n"
        if $name =~ m/[\[\]%]/;
    return $name =~ m{\A/} ? $name : "./$name";
}

# the ImageMagick command for one picture, as a list (no shell): the first frame
# of the input, upright, a crop, a turn, a resize that only shrinks, the metadata
# removed (GPS, camera), the quality, and the output
sub _magick_args {
    my (%o) = @_;
    my @cmd = (_magick(), "$o{in}\[0]", '-auto-orient');
    push @cmd, '-crop', $o{crop}, '+repage' if length($o{crop} // '');
    push @cmd, '-rotate', $o{rotate} if length($o{rotate} // '');
    push @cmd, '-resize', ($o{width} // '').'x'.($o{height} // '').'>'
        if length($o{width} // '') or length($o{height} // '');
    push @cmd, '-colorspace', 'Gray' if ($o{colour} // '') eq 'gray';
    push @cmd, '-sepia-tone', '80%' if ($o{colour} // '') eq 'sepia';
    push @cmd, '-strip';
    push @cmd, '-quality', $o{quality} if length($o{quality} // '');
    push @cmd, $o{out};
    return @cmd;
}

# ImageMagick in a forked child, as the programs of the tools run (see _run).
# The child has the tool environment (utils::fork_child: a whitelist, no AI_*);
# here only what ImageMagick needs is added: its policy and its temp directory.
sub _magick_run {
    my (%o) = @_;
    my @cmd = _magick_args(%o);
    return _run(sub {
        $ENV{MAGICK_CONFIGURE_PATH} = "$FindBin::Bin/ai/imagemagick"; # policy.xml
        $ENV{MAGICK_TEMPORARY_PATH} = ai::tmpdir();
        exec {$cmd[0]} @cmd
            or die "cannot exec $cmd[0]: $!\n";
    });
}

# a JPEG copy of a picture of at most $max bytes: ImageMagick makes it in the
# temp directory, with the longest side at 2048, then 1024, then 512 pixels.
# Returns [bytes, mime], or undef when no copy is small enough.
sub _shrink {
    my ($path, $max) = @_;
    return unless _magick();
    my $tmp = ai::tmpdir()."/aicli-shrink-$$.jpg";
    my $made;
    eval {
        foreach my $edge (2048, 1024, 512){
            _magick_run(in => _magick_name($path), out => _magick_name($tmp),
                width => $edge, height => $edge, quality => 85);
            -f $tmp or die "ImageMagick wrote no picture\n";
            my $bytes = _read_bytes($tmp);
            unlink $tmp;
            (_image_type($bytes) // '') eq 'image/jpeg'
                or die "ImageMagick wrote no JPEG\n";
            if(length($bytes) <= $max){
                $made = [$bytes, 'image/jpeg'];
                last;
            }
        }
        1;
    } or do {
        my $err = $@;
        unlink $tmp;
        die $err;
    };
    return $made;
}

# the output names of convert, and the formats they stand for
our %CONVERT_OUT = map {($_ => 1)} qw(png jpg jpeg gif webp bmp tif tiff);

# convert: a picture written as another size, crop, turn or format (see the table)
sub convert_5d1a {
    my ($t_args) = @_;
    my ($in, $out, $w, $h, $crop, $rot, $q, $colour) = map {utils::trim($t_args->[$_] // '')} 0 .. 7;
    die "no picture to read is given\n" unless length $in;
    die "no file to write is given\n" unless length $out;
    die "ImageMagick is not installed (convert or magick)\n" unless _magick();
    my $src = _path($in);
    die "not a file: $src\n" unless -f $src;
    my $max  = $::ORIG_ENV{AI_CONVERT_MAX} // 52428800; # 50 MB
    my $size = -s $src;
    die sprintf("%s is %d bytes, more than AI_CONVERT_MAX (%d)\n", $src, $size, $max)
        if $max and $size > $max;
    die "not a picture ImageMagick reads here (PNG, JPEG, GIF, WebP, BMP or TIFF): $src\n"
        unless _picture_ok(_read_bytes($src, 16));
    my $dest = _path($out);
    my ($ext) = $dest =~ m/\.([A-Za-z0-9]+)\z/;
    die "the output must end in .png, .jpg, .gif, .webp, .bmp or .tif: $dest\n"
        unless defined $ext and $CONVERT_OUT{lc $ext};
    die "can not write $dest: it is a link or a directory\n" if -l $dest or -d $dest;
    my $number = sub {
        my ($v, $lo, $hi) = @_;
        return !length($v) || ($v =~ m/\A\d+\z/ and $v >= $lo and $v <= $hi);
    };
    die "width must be from 1 to 16000 pixels: $w\n" unless $number->($w, 1, 16000);
    die "height must be from 1 to 16000 pixels: $h\n" unless $number->($h, 1, 16000);
    die "quality must be from 1 to 100: $q\n" unless $number->($q, 1, 100);
    die "crop must be WIDTHxHEIGHT+X+Y, such as 800x600+0+0: $crop\n"
        if length $crop and $crop !~ m/\A\d{1,5}x\d{1,5}\+\d{1,5}\+\d{1,5}\z/;
    die "rotate must be 90, 180 or 270 degrees: $rot\n"
        if length $rot and $rot !~ m/\A(?:90|180|270)\z/;
    $colour = lc $colour;
    die "colour must be gray (black and white) or sepia: $colour\n"
        if length $colour and $colour !~ m/\A(?:gray|sepia)\z/;

    # ImageMagick writes a temp file next to the output; it replaces the output
    # only when the whole thing worked
    (my $tmp = $dest) =~ s{([^/]*)\z}{.aicli-convert-$$-$1};
    my $run = eval {
        _magick_run(in => _magick_name($src), out => _magick_name($tmp),
            width => $w, height => $h, crop => $crop, rotate => $rot, quality => $q, colour => $colour);
    };
    if($@){
        my $err = $@;
        unlink $tmp;
        die $err;
    }
    my $publish = sub {
        my ($to, $ok);
        $ok = eval {
            -f $tmp or die "ImageMagick wrote no picture\n";
            # a file of that name already there stays as it is: the picture goes to the first free name
            $to = _path(free_name($out));
            die "can not write $to: it is a link or a directory\n" if -l $to or -d $to;
            _changing($to, 'convert', undef, binary => 1);
            rename($tmp, $to) or die "cannot write $to: $!\n";
            1;
        };
        my $err = $@;
        unlink $tmp if -e $tmp;
        die $err unless $ok;
        return "wrote $to: converted $in to $to (".(-s $to)." bytes)";
    };
    return $publish->() unless ref($run) eq 'tools::job';
    # a sub-agent: the program runs in the loop, and the rest when it is over
    my $inner = $run->{finish};
    $run->{finish} = sub {
        eval {$inner->(@_)};
        if($@){
            my $err = $@;
            unlink $tmp;
            die $err;
        }
        return $publish->();
    };
    return $run;
}

# openscad: a .scad file of the workspace rendered to a binary STL, checked, with a picture of four views. One forked
# child does it all: OpenSCAD writes the STL and its summary, the child reads the mesh (volume, bodies, cavities), and
# OpenSCAD draws the finished STL (not the .scad again), once per view, put together by ImageMagick. Everything goes to
# a temp folder next to the output; the STL and the PNG replace the old ones only when the render worked. No picture
# (no OpenGL, no ImageMagick) is said in the result, the STL counts. The program is AI_OPENSCAD, else openscad on the PATH.
sub _openscad {
    my $p = $::ORIG_ENV{AI_OPENSCAD};
    return (-f $p and -x _) ? $p : undef if defined $p and length $p;
    return _program('openscad');
}

our $STL_CHECK_MAX = 500_000; # triangles: a bigger mesh is not read for its volume and bodies

# what a binary STL holds: {facets, volume, bodies, cavities}. Triangles that share a corner are one shell; a shell
# with a negative volume is the wall of a closed cavity. Only {facets} for a mesh over $STL_CHECK_MAX.
sub _stl_check {
    my ($file) = @_;
    open(my $fh, '<:raw', $file) or die "cannot read $file: $!\n";
    read($fh, my $head, 84) == 84 or die "not a binary STL: $file\n";
    my $n = unpack('V', substr($head, 80));
    die "not a binary STL: $file\n" unless -s $file == 84 + 50 * $n;
    return {facets => $n} if $n > $STL_CHECK_MAX;
    my (%id, @up, @tri);
    my $root = sub {
        my ($i) = @_;
        $i = $up[$i] = $up[$up[$i]] while $up[$i] != $i;
        return $i;
    };
    for (1 .. $n){
        read($fh, my $t, 50) == 50 or die "the STL ends early: $file\n";
        my @c = map {substr($t, 12 + 12 * $_, 12)} 0 .. 2;
        my @i = map {$id{$_} //= do {push @up, scalar @up; $#up}} @c;
        my $r = $root->($i[0]);
        $up[$root->($_)] = $r for @i[1, 2];
        my ($ax, $ay, $az, $bx, $by, $bz, $cx, $cy, $cz) = unpack('f<9', join '', @c);
        push @tri, [$i[0], ($ax * ($by * $cz - $bz * $cy) - $ay * ($bx * $cz - $bz * $cx) + $az * ($bx * $cy - $by * $cx)) / 6];
    }
    close($fh);
    my (%vol, $sum);
    $vol{$root->($_->[0])} += $_->[1] for @tri;
    $sum += $_ for values %vol;
    return {facets => $n, volume => $sum // 0, bodies => scalar(grep {$_ >= 0} values %vol), cavities => scalar(grep {$_ < 0} values %vol)};
}

# in the forked child: a program run to its end; its output goes to the file $log, or where the child's goes. The status
sub _child_run {
    my ($log, @cmd) = @_;
    defined(my $pid = fork()) or die "cannot fork: $!\n";
    if(!$pid){
        if(defined $log){
            open(STDOUT, '>', $log) && open(STDERR, '>&', \*STDOUT) or POSIX::_exit(127);
        }
        exec {$cmd[0]} @cmd or do {print STDERR "cannot exec $cmd[0]: $!\n"; POSIX::_exit(127)};
    }
    waitpid($pid, 0);
    return $?;
}

# the openscad tools' run: a temp folder in $dir, $worker->($tmp) in a forked child, then $publish->($tmp, its output) gives
# the result (or dies); the folder is removed after it. A tools::job in a sub-agent
sub _openscad_run {
    my ($dir, $worker, $publish) = @_;
    my $tmp;
    for my $n (1 .. 100){
        my $try = "$dir/.aicli-openscad-$$-$n";
        $tmp = $try, last if mkdir($try, 0700);
        die "cannot make a folder in $dir: $!\n" unless $!{EEXIST};
    }
    die "cannot make a temp folder in $dir\n" unless defined $tmp;
    my $cleanup = sub {
        opendir(my $dh, $tmp) or return;
        unlink map {"$tmp/$_"} grep {!m/\A\.\.?\z/} readdir $dh;
        closedir $dh;
        rmdir $tmp or log::info("openscad: cannot remove $tmp: $!");
    };
    my $done = sub {
        my ($text) = @_;
        my $r = eval {$publish->($tmp, $text)};
        my $err = $@;
        $cleanup->();
        die $err unless defined $r;
        return $r;
    };
    my $run = eval {_run(sub {$worker->($tmp)}, exit_ok => [1])};
    if($@){
        my $err = $@;
        $cleanup->();
        die $err;
    }
    return $done->($run) unless ref($run) eq 'tools::job';
    my $inner = $run->{finish};
    $run->{finish} = sub {
        my $text = eval {$inner->(@_)};
        if($@){
            my $err = $@;
            $cleanup->();
            die $err;
        }
        return $done->($text);
    };
    return $run;
}

sub openscad_3e7d {
    my ($t_args) = @_;
    my ($in, $out, $defines) = map {utils::trim($t_args->[$_] // '')} 0 .. 2;
    die "no .scad file is given\n" unless length $in;
    my $program = _openscad() or die "OpenSCAD is not installed (AI_OPENSCAD or openscad on the PATH)\n";
    my $src = _slice_path($in);
    die "not a file: $in (write the .scad first)\n" unless -f $src;
    die "the input must end in .scad: $in\n" unless $src =~ m/\.scad\z/i;
    ($out = $in) =~ s/\.scad\z/.stl/i unless length $out;
    die "the output must end in .stl: $out\n" unless $out =~ m/\.stl\z/i;
    (my $png = $out) =~ s/\.stl\z/.png/i;
    my ($dest, $dest_png) = map {_slice_path($_)} $out, $png;
    -l $_ || -d $_ and die "can not write $_: it is a link or a directory\n" for $dest, $dest_png;
    my @define;
    for my $d (grep {length} map {utils::trim($_)} split m/\n/, $defines){
        $d =~ s/\s*;\z//;
        die "a define is name=value, such as wall=2 or part=\"lid\": $d\n" unless $d =~ m/\A\$?[A-Za-z_]\w*\s*=\s*\S/;
        push @define, '-D', $d;
    }
    (my $dir = $dest) =~ s{/[^/]*\z}{};
    die "no such folder: $dir\n" unless -d $dir;
    my $magick = _magick();
    my $worker = sub {
        my ($tmp) = @_;
        my $rc = _child_run(undef, $program, '--export-format', 'binstl', '--summary', 'all', '--summary-file', "$tmp/summary.json",
            @define, '-o', "$tmp/part.stl", $src);
        POSIX::_exit(1) if $rc or !-s "$tmp/part.stl";
        my $mesh = eval {_stl_check("$tmp/part.stl")} // {error => $@};
        open(my $m, '>', "$tmp/mesh.json") or die "cannot write $tmp/mesh.json: $!\n";
        print {$m} $::JSON->encode($mesh);
        close($m) or die "cannot write $tmp/mesh.json: $!\n";
        open(my $v, '>', "$tmp/view.scad") or die "cannot write $tmp/view.scad: $!\n";
        print {$v} "import(\"part.stl\");\n";
        close($v) or die "cannot write $tmp/view.scad: $!\n";
        my $i = 0;
        for my $view (['55,0,25', 'p'], ['125,0,205', 'p'], ['90,0,0', 'o'], ['0,0,0', 'o']){
            $i++;
            _child_run("$tmp/view.log", $program, '--render', '--autocenter', '--viewall', "--camera=0,0,0,$view->[0],100",
                "--projection=$view->[1]", '--imgsize=640,480', '-o', "$tmp/v$i.png", "$tmp/view.scad");
            POSIX::_exit(0) unless -s "$tmp/v$i.png"; # no picture: the finish says so
        }
        POSIX::_exit(0) unless $magick;
        $ENV{MAGICK_CONFIGURE_PATH} = "$FindBin::Bin/ai/imagemagick";
        $ENV{MAGICK_TEMPORARY_PATH} = ai::tmpdir();
        _child_run("$tmp/magick.log", $magick, '(', "$tmp/v1.png", "$tmp/v2.png", '+append', ')',
            '(', "$tmp/v3.png", "$tmp/v4.png", '+append', ')', '-append', "$tmp/sheet.png");
        POSIX::_exit(0);
    };
    my $publish = sub {
        my ($tmp, $text) = @_;
        # what the author of the .scad needs: errors, warnings and echo, not the statistics
        my @say = grep {m/\A(?:ERROR|WARNING|DEPRECATED|ECHO|TRACE|cannot )/} split m/\n/, $text // '';
        s/\Q$dir\E\/// for @say;
        my $more = @say > 40 ? splice(@say, 40) : 0;
        push @say, "... $more more lines" if $more;
        my $say = join("\n", @say);
        die "OpenSCAD could not render $in:\n".(length $say ? $say : utils::trim($text // ''))."\n" unless -s "$tmp/part.stl" and -s "$tmp/mesh.json";
        my $sum  = (eval {$::JSON->decode(_read_bytes("$tmp/summary.json"))} // {})->{geometry} // {};
        my $mesh = eval {$::JSON->decode(_read_bytes("$tmp/mesh.json"))} // {};
        my $pic  = (-s "$tmp/sheet.png" and (_image_type(_read_bytes("$tmp/sheet.png")) // '') eq 'image/png');
        for my $w (["$tmp/part.stl", $dest], $pic ? ["$tmp/sheet.png", $dest_png] : ()){
            _changing($w->[1], 'openscad', undef, binary => 1);
            rename($w->[0], $w->[1]) or die "cannot write $w->[1]: $!\n";
        }
        my $xyz = sub {join(' x ', map {sprintf('%.2f', $_) =~ s/\.?0+\z//r} @{$_[0] // []})};
        my $box = $sum->{bounding_box} // {};
        my @r = ("wrote $out: ".$xyz->($box->{size})." mm (x from ".join(', y from ', map {
                sprintf('%.2f to %.2f', $box->{min}[$_] // 0, $box->{max}[$_] // 0)} 0, 1)
            .sprintf(', z from %.2f to %.2f)', $box->{min}[2] // 0, $box->{max}[2] // 0).", $mesh->{facets} triangles");
        push @r, exists $sum->{simple} ? ($sum->{simple} ? "a closed solid" : "NOT a closed solid (edges shared by more than two faces, or open): correct it before printing") : ();
        push @r, sprintf('volume %.2f cm3, separate bodies: %d, closed cavities: %d', $mesh->{volume} / 1000, $mesh->{bodies}, $mesh->{cavities}) if defined $mesh->{volume};
        push @r, "the mesh was not checked: ".utils::trim($mesh->{error}) if $mesh->{error};
        push @r, "the volume and the bodies are not counted: more than $STL_CHECK_MAX triangles" if !$mesh->{error} and !defined $mesh->{volume};
        push @r, $pic ? "$png: four views (from above; from behind and below; front; top)" : "no picture could be made (OpenSCAD without OpenGL, or no ImageMagick)";
        push @r, $say if length $say;
        return join("\n", @r, "[aicli file] $out", $pic ? "[aicli file] $png" : ());
    };
    return _openscad_run($dir, $worker, $publish);
}

# openscad_fit: do two parts (binary STLs) fit where they go together? OpenSCAD cuts part 1 with part 2 at its place, and again
# with part 2 moved a little each way: what they share is their overlap, and the first move that overlaps is the play on that
# side. All the cuts of a pass are made in one run, each in a slot of its own next to the others, read back by its place.
# A part 2 that overlaps is tried turned about its own z axis too (a thread is right at one turn only), when its file has it
# centred on that axis: the turn would swing another one away from part 1, which is no fit.
our $FIT_MAX  = 200_000; # triangles of the two parts together
our $FIT_NONE = 0.1;     # mm3: an overlap below it is two faces that touch
our @FIT_STEPS = (0.05, 0.1, 0.2, 0.3, 0.5, 1, 2);

# a binary STL's triangles and corners: {facets, min, max}
sub _stl_box {
    my ($file) = @_;
    open(my $fh, '<:raw', $file) or die "cannot read $file: $!\n";
    (read($fh, my $head, 84) // 0) == 84 or die "not a binary STL: $file\n";
    my $n = unpack('V', substr($head, 80));
    die "not a binary STL: $file (render it with the openscad tool)\n" unless $n and -s $file == 84 + 50 * $n;
    die "more than $FIT_MAX triangles: $file\n" if $n > $FIT_MAX;
    my (@min, @max);
    for (1 .. $n){
        (read($fh, my $t, 50) // 0) == 50 or die "the STL ends early: $file\n";
        my @v = unpack('x12f<9', $t);
        for my $i (0 .. 8){
            my $k = $i % 3;
            $min[$k] = $v[$i] if !defined $min[$k] or $v[$i] < $min[$k];
            $max[$k] = $v[$i] if !defined $max[$k] or $v[$i] > $max[$k];
        }
    }
    close($fh);
    return {facets => $n, min => \@min, max => \@max};
}

# in the child: the overlap of part 1 with part 2 for each of @$at ([dx, dy, dz, turn]): [{volume, min, max}, ...]
sub _fit_pass {
    my ($program, $tmp, $box, $place, $at) = @_;
    my @slot = map {$box->{max}[$_] - $box->{min}[$_] + 5} 0, 1;
    my $cols = int(sqrt(@$at)) + 1;
    open(my $o, '>', "$tmp/fit.scad") or die "cannot write $tmp/fit.scad: $!\n";
    # (the small cube: a result with no overlap at all would be an error)
    print {$o} "at = [".join(',', map {'['.join(',', @$_).']'} @$at)."];\n",
        "translate([-10, -10, 0]) cube(1);\n",
        "for(k = [0 : len(at) - 1]) translate([(k % $cols) * $slot[0], floor(k / $cols) * $slot[1], 0] - [".join(',', @{$box->{min}})."])\n",
        "    intersection(){ import(\"a.stl\"); translate([at[k][0], at[k][1], at[k][2]]) $place rotate([0, 0, at[k][3]]) import(\"b.stl\"); }\n";
    close($o) or die "cannot write $tmp/fit.scad: $!\n";
    unlink "$tmp/fit.stl";
    my $rc = _child_run(undef, $program, '--export-format', 'binstl', '-o', "$tmp/fit.stl", "$tmp/fit.scad");
    POSIX::_exit(1) if $rc or !-s "$tmp/fit.stl";
    open(my $fh, '<:raw', "$tmp/fit.stl") or die "cannot read $tmp/fit.stl: $!\n";
    (read($fh, my $head, 84) // 0) == 84 or die "OpenSCAD wrote no binary STL\n";
    my @r = map {{volume => 0}} @$at;
    for (1 .. unpack('V', substr($head, 80))){
        (read($fh, my $t, 50) // 0) == 50 or die "the STL of the overlaps ends early\n";
        my @v = unpack('x12f<9', $t);
        next if $v[0] < -5; # the small cube
        my ($c, $l) = map {POSIX::floor((($v[$_] + $v[$_ + 3] + $v[$_ + 6]) / 3 + 1) / $slot[$_])} 0, 1;
        my $r = $r[$l * $cols + $c] or die "an overlap out of its place\n";
        for my $i (0 .. 2){
            $v[3 * $i] -= $c * $slot[0];
            $v[3 * $i + 1] -= $l * $slot[1];
            for my $k (0 .. 2){
                my $x = $v[3 * $i + $k] + $box->{min}[$k];
                $r->{min}[$k] = $x if !defined $r->{min}[$k] or $x < $r->{min}[$k];
                $r->{max}[$k] = $x if !defined $r->{max}[$k] or $x > $r->{max}[$k];
            }
        }
        my ($ax, $ay, $az, $bx, $by, $bz, $cx, $cy, $cz) = @v;
        $r->{volume} += ($ax * ($by * $cz - $bz * $cy) - $ay * ($bx * $cz - $bz * $cx) + $az * ($bx * $cy - $by * $cx)) / 6;
    }
    close($fh);
    return \@r;
}

sub openscad_fit_5c1e {
    my ($t_args) = @_;
    my ($part1, $part2, $place) = map {utils::trim($t_args->[$_] // '')} 0 .. 2;
    my $program = _openscad() or die "OpenSCAD is not installed (AI_OPENSCAD or openscad on the PATH)\n";
    my @src;
    for my $p ($part1, $part2){
        die "two .stl files are needed: part1 and part2\n" unless length $p;
        die "not an .stl file: $p (render it with the openscad tool first)\n" unless $p =~ m/\.stl\z/i;
        push @src, _slice_path($p);
        die "not a file: $p (render it with the openscad tool first)\n" unless -f $src[-1];
    }
    $place =~ s/\s*;\z//;
    my $num = qr/[-+*\/.\d\s]+/;
    die "place is where part 2 goes, as OpenSCAD moves with numbers, such as translate([0, 0, 30]) rotate([180, 0, 0]): $place\n"
        unless $place =~ m/\A(?:(?:translate|rotate|mirror)\s*\(\s*\[$num,$num,$num\]\s*\)\s*)*\z/;
    my @box = map {_stl_box($_)} @src;
    die "the two parts have more than $FIT_MAX triangles together: render them with a smaller \$fn for this check\n"
        if $box[0]{facets} + $box[1]{facets} > $FIT_MAX;
    my $centred = !grep {abs($box[1]{min}[$_] + $box[1]{max}[$_]) > 0.02 * ($box[1]{max}[$_] - $box[1]{min}[$_])} 0, 1;
    (my $dir = $src[0]) =~ s{/[^/]*\z}{};
    my @side = (['+x', 1, 0, 0], ['-x', -1, 0, 0], ['+y', 0, 1, 0], ['-y', 0, -1, 0], ['+z', 0, 0, 1], ['-z', 0, 0, -1]);
    my $worker = sub {
        my ($tmp) = @_;
        for my $w ([$src[0], "$tmp/a.stl"], [$src[1], "$tmp/b.stl"]){
            symlink($w->[0], $w->[1]) or die "cannot link $w->[1]: $!\n";
        }
        my $pass = sub {return _fit_pass($program, $tmp, $box[0], $place, [@_])};
        my %r = (turn => 0, rest => $pass->([0, 0, 0, 0])->[0]);
        # where part 2 is, as placed: a wrong place is the first thing to look for
        open(my $o, '>', "$tmp/place.scad") or die "cannot write $tmp/place.scad: $!\n";
        print {$o} "$place import(\"b.stl\");\n";
        close($o) or die "cannot write $tmp/place.scad: $!\n";
        _child_run("$tmp/place.log", $program, '--export-format', 'binstl', '-o', "$tmp/place.stl", "$tmp/place.scad");
        $r{at} = eval {_stl_box("$tmp/place.stl")};
        if($r{rest}{volume} > $FIT_NONE){
            my @z = map {($_ / 2, -$_ / 2)} 1 .. 30;
            my $v = $pass->(map {[0, 0, $_, 0]} @z);
            ($r{shift}) = map {$z[$_]} grep {$v->[$_]{volume} <= $FIT_NONE} 0 .. $#z;
        }
        if($centred and $r{rest}{volume} > $FIT_NONE){
            my @turn = map {5 * $_} 1 .. 71;
            my $t = $pass->(map {[0, 0, 0, $_]} @turn);
            my ($best) = sort {$t->[$a]{volume} <=> $t->[$b]{volume} || $a <=> $b} 0 .. $#turn;
            # the middle of the turns that fit, from the first one on: not the turn where they just touch
            if($t->[$best]{volume} <= $FIT_NONE){
                my $end = $best;
                $end++ while $end < $#turn and $t->[$end + 1]{volume} <= $FIT_NONE;
                $best = int(($best + $end) / 2);
            }
            @r{qw(best least)} = ($turn[$best], $t->[$best]{volume});
            $r{turn} = $r{best} if $r{least} <= $FIT_NONE;
        }
        if($r{rest}{volume} <= $FIT_NONE or $r{turn}){
            my @at = map {my $d = $_; map {my $s = $_; [(map {$s * $_} @$d[1 .. 3]), $r{turn}]} @FIT_STEPS} @side;
            my $v = $pass->(@at);
            for my $i (0 .. $#side){
                my ($free, $stop) = (0, undef);
                for my $k (0 .. $#FIT_STEPS){
                    $stop = $FIT_STEPS[$k], last if $v->[$i * @FIT_STEPS + $k]{volume} > $FIT_NONE;
                    $free = $FIT_STEPS[$k];
                }
                push @{$r{play}}, [$side[$i][0], $free, $stop];
            }
            # how far it turns each way: every 5 degrees all round, so that a nub in a groove is not stepped over
            if($centred){
                my @deg = (1, 2, map {5 * $_} 1 .. 71);
                my $t = $pass->(map {my $s = $_; map {[0, 0, 0, $r{turn} + $s * $_]} @deg} 1, -1);
                for my $i (0, 1){
                    my ($hit) = grep {$t->[$i * @deg + $_]{volume} > $FIT_NONE} 0 .. $#deg;
                    push @{$r{turns}}, defined $hit ? [$hit ? $deg[$hit - 1] : 0, $deg[$hit]] : [360, undef];
                }
            }
        }
        open(my $m, '>', "$tmp/fit.json") or die "cannot write $tmp/fit.json: $!\n";
        print {$m} $::JSON->encode(\%r);
        close($m) or die "cannot write $tmp/fit.json: $!\n";
        POSIX::_exit(0);
    };
    my $publish = sub {
        my ($tmp, $text) = @_;
        my $r = -s "$tmp/fit.json" ? eval {$::JSON->decode(_read_bytes("$tmp/fit.json"))} : undef;
        die "OpenSCAD could not compare the parts:\n".utils::trim($text // '')."\n" unless $r;
        my $n = sub {sprintf('%.2f', $_[0]) =~ s/\.?0+\z//r};
        my $span = sub {my ($min, $max) = @_; join(', ', map {(qw(x y z))[$_].' '.$n->($min->[$_]).' to '.$n->($max->[$_])} 0 .. 2)};
        my @r;
        if($r->{play}){
            push @r, "no overlap: $part2 fits $part1 at its place".($r->{turn} ? ", turned $r->{turn} degrees about its own z axis (place ends in rotate([0, 0, $r->{turn}])); not turned, they overlap by ".$n->($r->{rest}{volume})." mm3" : '');
            push @r, "how far $part2 can move before they touch, in mm: ".join(', ', map {
                my ($side, $free, $stop) = @$_;
                "$side ".(!defined $stop ? "$free or more" : $free ? "$free to $stop" : "0 (touches at once)")} @{$r->{play}});
            if(my $t = $r->{turns}){
                push @r, !defined $t->[0][1] ? "$part2 turns freely all round about its own z axis: no nub, key or thread of it is in a groove here (if it should have one, it is missing or not at this place)"
                    : "$part2 can turn about its own z axis by ".join(' and ', map {$t->[$_][0].' to '.$t->[$_][1].(' degrees counterclockwise', ' degrees clockwise')[$_]} 0, 1).' before they touch';
            }
            my %stop = map {$_->[0] => defined $_->[2]} @{$r->{play}};
            push @r, !(grep {$_} values %stop) ? "they are nowhere near each other: is the place right?"
                : "along z part 2 is ".($stop{'+z'} && $stop{'-z'} ? "held both ways (a thread or a catch holds)" : $stop{'+z'} ? "free to come off downwards" : $stop{'-z'} ? "free to come off upwards" : "free both ways");
        } else {
            my $o = $r->{rest};
            push @r, "THEY OVERLAP by ".$n->($o->{volume})." mm3: $part2 does not fit $part1 at this place. The overlap lies within "
                .join(', ', map {(qw(x y z))[$_].' '.$n->($o->{min}[$_]).' and '.$n->($o->{max}[$_])} 0 .. 2)." (as part 1 lies)";
            push @r, !defined $r->{least} ? "other turns were not tried: $part2 is not centred on its z axis (a round or threaded part must be)"
                : $r->{least} >= 0.9 * $o->{volume} ? "turned about its own z axis it is no better"
                : "turned $r->{best} degrees about its own z axis they still overlap by ".$n->($r->{least})." mm3";
            push @r, defined $r->{shift} ? sprintf("moved %s mm in z they do not overlap (translate([0, 0, %s]) before the place): if the place was wrong by that, check again with it", map {$n->($_)} ($r->{shift}) x 2)
                : "no move of up to 15 mm in z ends the overlap";
            push @r, "correct the place, or the parts, and check again";
        }
        push @r, "$part1 takes up ".$span->(@{$box[0]}{qw(min max)});
        push @r, "$part2 as placed takes up ".$span->(@{$r->{at}}{qw(min max)}) if $r->{at};
        return join("\n", @r);
    };
    return _openscad_run($dir, $worker, $publish);
}

# The slice tools: stl2goo (github.com/aardbeiplantje/stl-slicer) makes a resin print from .stl files in three steps,
# each a job: slice_inspect (a job folder slices/NAME with the orientations, scored, and their pictures), slice_plan
# (the model's choices, checked: a report and a plan_hash) and slice_export (the .goo, only for a clean plan's hash).
# The program is AI_STL2GOO, else stl2goo on the PATH; it prints one JSON object, exits 2 for a refusal (a reason and
# the valid options, for the model to choose again). The engine never calls a model. AI_STL2GOO_PROFILES is its
# profile folder (STL2GOO_PROFILES in the child only).
sub _stl2goo {
    my $p = $::ORIG_ENV{AI_STL2GOO};
    return (-f $p and -x _) ? $p : undef if defined $p and length $p;
    return _program('stl2goo');
}

# a path of the workspace, checked by _path, made absolute for stl2goo (which runs in the workspace too)
sub _slice_path {
    my ($p) = @_;
    utils::load_cpan("File::Spec");
    return File::Spec->rel2abs(_path($p), $ai::WORKSPACE);
}

# the job folder of slice_plan and slice_export: a name in slices/, or a folder of the workspace
sub _slice_job {
    my ($job) = @_;
    die "no job is given: the name slice_inspect gave\n" unless length $job;
    my $dir = _slice_path($job =~ m{/} ? $job : "slices/$job");
    die "no job folder $dir (no job.json): make it with slice_inspect\n" unless -f "$dir/job.json";
    return $dir;
}

# run stl2goo with its arguments in the workspace; the result is its JSON (compact, without the files list) and an
# "[aicli file]" line for each file it names, so the page offers them. A refusal is the error, with its options.
sub _stl2goo_run {
    my (@args) = @_;
    my $program = _stl2goo() or die "stl2goo is not installed (AI_STL2GOO or the PATH)\n";
    # --progress: a "progress: ..." line on stderr per stage, the job's progress while it runs (stdout is the JSON all the same)
    my $staged = $args[0] =~ m/\A(?:inspect|plan|export)\z/;
    return _slice_run($program, $staged, @args);
}

# the slice programs' runner (stl2goo, stl-strength): the program in the workspace with its arguments, the child's
# profiles set, --progress when $progress, the lines left out of the result; its JSON as the tool's result and the
# "[aicli file]" lines of its files
sub _slice_run {
    my ($program, $progress, @args) = @_;
    my $ws = $ai::WORKSPACE;
    # the profiles: AI_STL2GOO_PROFILES, else slices/profiles of the workspace (new resins go there), then stl2goo's own
    my $profiles = $::ORIG_ENV{AI_STL2GOO_PROFILES};
    $profiles = _slice_path("slices/profiles") unless length($profiles // '');
    # the lines are left out of the result, the program's other lines (its warnings) stay
    push @args, '--progress' if $progress;
    my $run = _run(sub {
        chdir($ws) if length($ws // '');
        $ENV{STL2GOO_PROFILES} = $profiles;
        exec {$program} $program, @args
            or die "cannot exec $program: $!\n";
    }, exit_ok => [2], filter => \&_stl2goo_filter);
    my ($what) = $program =~ m{([^/]+)\z};
    my $read = sub {
        my ($out) = @_;
        my ($json) = $out =~ m/(\{.*\})/s;
        my $r = defined $json ? eval {$::JSON->decode($json)} : undef;
        die "stl2goo gave no JSON: $out\n" unless ref $r eq 'HASH';
        if(my $e = $r->{error}){
            my $opts = $e->{options};
            $opts = join(', ', map {ref $_ ? $::JSON->encode($_) : $_} @$opts) if ref $opts eq 'ARRAY';
            die "$what refused: $e->{reason}".(defined $opts ? "; options: ".(ref $opts ? $::JSON->encode($opts) : $opts) : '')."\n";
        }
        my @files = @{delete $r->{files} // []};
        my $text = $::JSON->encode($r);
        $text .= "\n[aicli file] $_" for @files;
        return $text;
    };
    return $read->($run) unless ref($run) eq 'tools::job';
    my $inner = $run->{finish};
    $run->{finish} = sub { return $read->($inner->(@_)) };
    $run->{progress} = \&_progress_line if $progress;
    return $run;
}

# stl2goo's output without its progress lines (its warnings and its JSON stay)
sub _stl2goo_filter { return $_[0] =~ s/^progress: [^\n]*(?:\n|\z)//mgr }

# the last whole "progress: " line of a child's output so far, without its prefix (undef: none yet)
sub _progress_line {
    my ($buf) = @_;
    my ($line) = $buf =~ m/.*^progress: ([^\n]*)\n/ms;
    return $line;
}

# slice_inspect: the job folder with the orientations of each part
sub slice_inspect_7a3e {
    my ($t_args) = @_;
    my ($stl, $scene, $name, $printer, $resin, $layer, $scale) = map {utils::trim($t_args->[$_] // '')} 0 .. 6;
    die "the scale is a number from 0.001 to 1000: $scale\n"
        if length $scale and ($scale !~ m/\A(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\z/ or $scale < 0.001 or $scale > 1000);
    die "scale goes with stl; in a scene give each part its own \"scale\"\n" if length $scale and length $scene;
    my @args = ('inspect');
    if(length $scene){
        die "give stl or scene, not both\n" if length $stl;
        my $f = _slice_path($scene);
        die "not a file: $f\n" unless -f $f;
        push @args, '--scene', $f;
    } else {
        my @stl = grep {length} map {utils::trim($_)} split m/\n/, $stl;
        die "no .stl file is given\n" unless @stl;
        die "at most 20 files on one plate\n" if @stl > 20;
        for my $s (@stl){
            my $f = _slice_path($s);
            die "not a file: $f\n" unless -f $f;
            push @args, '--stl', $f;
        }
    }
    die "the name must be 1-64 letters, digits, '.', '_' or '-': $name\n"
        if length $name and $name !~ m/\A[A-Za-z0-9._-]{1,64}\z/ || $name =~ m/\A\./;
    die "the printer must be a profile id such as elegoo-saturn-4: $printer\n" if length $printer and $printer !~ m/\A[a-z0-9._-]{1,64}\z/;
    die "the resin must be a profile id such as default: $resin\n" if length $resin and $resin !~ m/\A[a-z0-9._-]{1,64}\z/;
    die "the layer must be from 0.01 to 0.2 mm: $layer\n" if length $layer and ($layer !~ m/\A\d*\.?\d+\z/ or $layer < 0.01 or $layer > 0.2);
    my $slices = _slice_path("slices");
    die "slices is not a folder: $slices\n" if -e $slices and !-d $slices;
    mkdir($slices) or die "cannot make $slices: $!\n" unless -d $slices;
    push @args, '--dir', $slices;
    push @args, '--name', $name if length $name;
    push @args, '--printer', $printer if length $printer;
    push @args, '--resin', $resin if length $resin;
    push @args, '--layer', $layer if length $layer;
    push @args, '--scale', $scale if length $scale;
    return _stl2goo_run(@args);
}

# slice_plan: the choices, checked by stl2goo; a clean plan has a plan_hash
sub slice_plan_2c8f {
    my ($t_args) = @_;
    my ($job, $orient, $cosmetic, $supports, $hollow, $notes, $choices) = map {utils::trim($t_args->[$_] // '')} 0 .. 6;
    my $dir = _slice_job($job);
    my $ch = {};
    if(length $choices){
        $ch = eval {$::JSON->decode($choices)};
        die "choices is not a JSON object: $choices\n" unless ref $ch eq 'HASH';
    }
    my @cos = grep {length} map {utils::trim($_)} split m/,/, $cosmetic;
    for (@cos){ die "a cosmetic side is +x, -x, +y, -y, +z or -z: $_\n" unless m/\A[+-][xyz]\z/ }
    my @orient = grep {length} map {utils::trim($_)} split m/,/, $orient;
    for (@orient){ die "an orientation is auto or an id of slice_inspect (c0, c3, ...): $_\n" unless m/\A(?:auto|c\d{1,3})\z/ }
    if(@orient or @cos){
        my $n = scalar @{(eval {$::JSON->decode(_read_bytes("$dir/job.json"))} // {})->{parts} // []} || 1;
        die "orient names ".scalar(@orient)." parts, the job has $n: one id per part, or one for all\n" if @orient > 1 and @orient != $n;
        $ch->{parts} //= [];
        for my $i (0 .. $n - 1){
            $ch->{parts}[$i]{orient} //= $orient[@orient > 1 ? $i : 0] if @orient;
            $ch->{parts}[$i]{cosmetic} //= [@cos] if @cos;
        }
    }
    for ([supports => $supports, qr/\A(?:auto|none|presupported)\z/], [hollow => $hollow, qr/\A(?:auto|yes|no)\z/]){
        my ($k, $v, $rx) = @$_;
        next unless length $v;
        die "$k is ".($k eq 'supports' ? 'auto, none or presupported' : 'auto, yes or no').": $v\n" unless $v =~ $rx;
        $ch->{$k} = $v;
    }
    $ch->{notes} = $notes if length $notes;
    return _stl2goo_run('plan', '--job', $dir, '--choices', $::JSON->encode($ch));
}

# slice_profile: list, show, or a new resin from a datasheet (checked by stl2goo)
sub slice_profile_4d9a {
    my ($t_args) = @_;
    my ($action, $id, $from, $data, $replace, $path, $url) = map {utils::trim($t_args->[$_] // '')} 0 .. 6;
    $action = lc($action || 'list');
    die "action is list, printer, resin, datasheet or new: $action\n" unless $action =~ m/\A(?:list|printer|resin|datasheet|new)\z/;
    die "path and url go with datasheet\n" if $action ne 'datasheet' and (length $path or length $url);
    if($action eq 'datasheet'){
        die "give path: the data sheet in the workspace (a .pdf or a text)\n" unless length $path;
        my $f = _slice_path($path);
        die "not a file: $f\n" unless -f $f;
        die "url is an http or https URL: $url\n" if length $url and $url !~ m{\Ahttps?://[^\s/]+\S*\z}i;
        return _stl2goo_run('datasheet', ($f =~ m/\.pdf\z/i ? '--pdf' : '--text'), $f, (length $url ? ('--url', $url) : ()));
    }
    die "the id is a profile id (a-z 0-9 . _ -): $id\n" if length $id and $id !~ m/\A[a-z0-9][a-z0-9._-]{0,63}\z/;
    die "the base is a resin profile id (a-z 0-9 . _ -): $from\n" if length $from and $from !~ m/\A[a-z0-9][a-z0-9._-]{0,63}\z/;
    return _stl2goo_run('profiles') if $action eq 'list';
    die "give the id of the $action profile (slice_profile list names them)\n" unless length $id;
    return _stl2goo_run('profiles', "--$action", $id) unless $action eq 'new';
    die "give data: the resin's fields from its datasheet, as a JSON object\n" unless length $data;
    my $d = eval {$::JSON->decode($data)};
    die "data is not a JSON object: $data\n" unless ref $d eq 'HASH';
    die "replace is yes or empty: $replace\n" if length $replace and $replace !~ m/\A(?:yes|no)\z/i;
    return _stl2goo_run('profiles', '--new', $id, (length $from ? ('--from', $from) : ()), '--data', $::JSON->encode($d),
                        (lc($replace) eq 'yes' ? '--replace' : ()));
}

# slice_calibrate: make the plate, or (with job) give what survived on the photo
sub slice_calibrate_6b2e {
    my ($t_args) = @_;
    my ($printer, $resin, $layer, $job, $cant, $pin, $hole, $slope, $island, $wall, $plate, $notes, $matrix, $tile, $hm_d, $hm) =
        map {utils::trim($t_args->[$_] // '')} 0 .. 15;
    die "hole_measured_d_mm and hole_measured_mm go together\n" if !length($hm_d) != !length($hm);
    die "matrix is yes or empty: $matrix\n" if length $matrix and $matrix !~ m/\A(?:yes|no)\z/i;
    die "tile is T1 to T8: $tile\n" if length $tile and $tile !~ m/\AT[1-8]\z/;
    if(length $job){
        die "give printer, resin and layer to make a plate, or job with what survived, not both\n" if length $printer or length $resin or length $layer;
        my $dir = _slice_path($job =~ m{/} ? $job : "slices/$job");
        die "no calibration plate $dir (no calib.json): make it with slice_calibrate first\n" unless -f "$dir/calib.json";
        die "matrix goes with making (no job); a matrix's job takes tile and plate\n" if lc($matrix) eq 'yes';
        die "plate is ok, under, over or adhesion (a matrix: also all_same): $plate\n" unless $plate =~ m/\A(?:ok|all_same|under|over|adhesion)\z/;
        die "tile goes with plate ok\n" if length $tile and $plate ne 'ok';
        my %s = (plate => $plate);
        $s{tile} = $tile if length $tile;
        for ([cantilever_mm => $cant], [pin_d_mm => $pin], [hole_d_mm => $hole], [slope_deg => $slope], [island_mm2 => $island], [wall_mm => $wall]){
            my ($k, $v) = @$_;
            next unless length $v;
            die "$k is a size from the report (a number) or none: $v\n" unless $v =~ m/\A(?:none|\d+(?:\.\d+)?)\z/;
            $s{$k} = $v eq 'none' ? 'none' : 0 + $v;
        }
        if(length $hm_d){
            # a hole the user measured: its size on the plate (row C) and the measure; stl2goo sets the hole compensation from them
            die "a measured hole goes with plate ok\n" unless $plate eq 'ok';
            die "hole_measured_d_mm is a hole of row C: 0.5, 0.6, 0.8, 1.0, 1.2, 1.5, 2.0 or 2.5: $hm_d\n"
                unless $hm_d =~ m/\A\d+(?:\.\d+)?\z/ and grep {$hm_d == $_} 0.5, 0.6, 0.8, 1.0, 1.2, 1.5, 2.0, 2.5;
            die "hole_measured_mm is the measured diameter in mm, above 0 and below twice the hole's size: $hm\n"
                unless $hm =~ m/\A\d*\.?\d+\z/ and $hm > 0 and $hm < 2 * $hm_d;
            $s{hole_measured} = {d_mm => 0 + $hm_d, measured_mm => 0 + $hm};
        }
        $s{notes} = $notes if length $notes;
        return _stl2goo_run('calibrate', '--job', $dir, '--survived', $::JSON->encode(\%s));
    }
    die "cantilever_mm, pin_d_mm, hole_d_mm, slope_deg, island_mm2, wall_mm, tile, plate and the measured hole go with job (after the photo)\n"
        if grep {length} $cant, $pin, $hole, $slope, $island, $wall, $tile, $plate, $hm_d;
    die "the printer must be a profile id such as elegoo-saturn-4: $printer\n" if length $printer and $printer !~ m/\A[a-z0-9._-]{1,64}\z/;
    die "the resin must be a profile id such as default: $resin\n" if length $resin and $resin !~ m/\A[a-z0-9._-]{1,64}\z/;
    die "the layer must be from 0.01 to 0.2 mm: $layer\n" if length $layer and ($layer !~ m/\A\d*\.?\d+\z/ or $layer < 0.01 or $layer > 0.2);
    my $slices = _slice_path("slices");
    die "slices is not a folder: $slices\n" if -e $slices and !-d $slices;
    mkdir($slices) or die "cannot make $slices: $!\n" unless -d $slices;
    return _stl2goo_run('calibrate', (lc($matrix) eq 'yes' ? '--matrix' : ()), '--dir', $slices, (length $printer ? ('--printer', $printer) : ()),
                        (length $resin ? ('--resin', $resin) : ()), (length $layer ? ('--layer', $layer) : ()));
}

# slice_export: the .goo of a clean plan
sub slice_export_e5b1 {
    my ($t_args) = @_;
    my ($job, $hash) = map {utils::trim($t_args->[$_] // '')} 0 .. 1;
    my $dir = _slice_job($job);
    die "the plan_hash is the 16 hex digits slice_plan gave: $hash\n" unless $hash =~ m/\A[0-9a-f]{16}\z/;
    return _stl2goo_run('export', '--job', $dir, '--plan-hash', $hash);
}

# strength_check: stl-strength (the same stl-slicer repository) for a part in use: its gate is its own, AI_STL_STRENGTH
# or stl-strength on the PATH, not AI_STL2GOO
sub _strength {
    my $p = $::ORIG_ENV{AI_STL_STRENGTH};
    return (-f $p and -x _) ? $p : undef if defined $p and length $p;
    return _program('stl-strength');
}

# a where of a fix or load: a side, or a box of the model's mm
my $STRENGTH_NUM = qr/[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?/;
sub _strength_where_ok {
    my ($w) = @_;
    return 1 if $w =~ m/\A[-+][xyz]\z/;
    return 1 if $w =~ m/\Abox:$STRENGTH_NUM(?:,$STRENGTH_NUM){5}\z/;
    return 0;
}

# a non-negative number (empty: not given)
sub _strength_num {
    my ($v, $what, $lo, $hi) = @_;
    return undef unless length $v;
    die "$what must be a number".(defined $lo ? " from $lo to $hi" : '').": $v\n"
        unless $v =~ m/\A(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\z/
            and (!defined $lo or ($v >= $lo and $v <= $hi));
    return $v;
}

# stl-strength: linear static stress of a part in use, as a job; the report and the pictures are offered
sub strength_check_af7e {
    my ($t_args) = @_;
    my ($stl, $fix, $load, $name, $notes, $resin, $strength, $elong, $modulus, $nu, $safety, $layer_dir, $interlayer, $cell, $scale)
        = map {utils::trim($t_args->[$_] // '')} 0 .. 14;
    my @stl = grep {length} map {utils::trim($_)} split m/\n/, $stl;
    die "give one .stl file\n" unless @stl == 1;
    my $f = _slice_path($stl[0]);
    die "not a file: $f\n" unless -f $f;
    my @fix = grep {length} map {utils::trim($_)} split m/\n/, $fix;
    die "give where the part is held (fix): a side (-x +x -y +y -z +z) or box:x0,y0,z0,x1,y1,z1\n" unless @fix;
    for my $w (@fix){
        die "fix is a side (-x +x -y +y -z +z) or box:x0,y0,z0,x1,y1,z1 in mm: $w\n" unless _strength_where_ok($w);
    }
    my @load = grep {length} map {utils::trim($_)} split m/\n/, $load;
    die "give at least one load: WHERE=FX,FY,FZ in newtons\n" unless @load;
    for my $l (@load){
        my ($w, $v) = split m/=/, $l, 2;
        die "a load is WHERE=FX,FY,FZ in newtons, WHERE as for fix: $l\n"
            unless defined $v and _strength_where_ok($w) and $v =~ m/\A$STRENGTH_NUM,$STRENGTH_NUM,$STRENGTH_NUM\z/;
    }
    if(length $name){
        die "the name must be 1-64 letters, digits, '.', '_' or '-': $name\n"
            unless $name =~ m/\A[A-Za-z0-9._-]{1,64}\z/ and $name !~ m/\A\./;
    } else {
        # the file's name, cleaned: two parts never share a folder by default
        ($name) = $stl[0] =~ m{([^/\\]+?)(?:\.stl)?\z}i;
        $name = '' unless defined $name;
        $name =~ s/[^A-Za-z0-9._-]+/_/g;
        $name =~ s/\A[._-]+//;
        $name = substr($name, 0, 64);
        $name = 'part' unless length $name;
    }
    $notes = ai::to_text($notes);
    die "the notes are at most 2000 characters\n" if length($notes) > 2000;
    die "the resin must be a profile id such as default: $resin\n" if length $resin and $resin !~ m/\A[a-z0-9._-]{1,64}\z/;
    _strength_num($strength, 'strength_mpa');
    _strength_num($elong, 'elongation_pct');
    _strength_num($modulus, 'modulus_mpa');
    _strength_num($nu, 'nu', 0.001, 0.499);
    _strength_num($safety, 'safety');
    if(length $layer_dir){
        my @d = split m/,/, $layer_dir, -1;
        die "layer_dir is X,Y,Z: $layer_dir\n" unless @d == 3 and !grep {!m/\A$STRENGTH_NUM\z/} @d;
    }
    _strength_num($interlayer, 'interlayer', 0.001, 1);
    _strength_num($cell, 'cell (mm)', 0.05, 5);
    _strength_num($scale, 'scale', 0.001, 1000);
    my $dir = _slice_path("strength");
    die "strength is not a folder: $dir\n" if -e $dir and !-d $dir;
    mkdir($dir) or die "cannot make $dir: $!\n" unless -d $dir;
    my @args = ('--stl', $f);
    push @args, '--fix', $_ for @fix;
    push @args, '--load', $_ for @load;
    push @args, '--dir', $dir, '--name', $name;
    push @args, '--notes', $notes if length $notes;
    for my $o (['--resin', $resin], ['--strength-mpa', $strength], ['--elongation-pct', $elong], ['--modulus-mpa', $modulus],
               ['--nu', $nu], ['--safety', $safety], ['--layer-dir', $layer_dir], ['--interlayer', $interlayer],
               ['--cell', $cell], ['--scale', $scale]) {
        push @args, @$o if length $o->[1];
    }
    my $program = _strength() or die "stl-strength is not installed (AI_STL_STRENGTH or the PATH)\n";
    return _slice_run($program, 1, @args);
}

# devel: what a development language has installed, with versions, for the model
# to look at instead of guessing. A probe runs in a forked child (through _run),
# and the list it gives is kept for the rest of the process.
our %DEVEL_CACHE;
# header: the first line of the list is the interpreter's version, not an entry (not counted);
# unit: what the entries are, singular and plural; absent: the lines that say a program is missing
# (shown, not counted)
our %DEVEL_PROFILE = (
    perl   => {code => \&_devel_perl, header => 1, unit => ['module', 'modules']},
    python => {exec => ['python3', '-c', join("\n",
        'import sys, importlib.metadata as m',
        'print("python", sys.version.split()[0])',
        'for d in sorted(m.distributions(), key=lambda d: (d.metadata["Name"] or "").lower()):',
        '    print(d.metadata["Name"] or "?", d.version)')],
        header => 1, unit => ['package', 'packages']},
    lua    => {exec => ['luarocks', 'list', '--porcelain'], unit => ['rock', 'rocks']},
    c      => {code => \&_devel_c, unit => ['compiler or library', 'compilers and libraries']},
    'c++'  => {code => \&_devel_c, unit => ['compiler or library', 'compilers and libraries']},
    bash   => {code => \&_devel_bash, live => 1, unit => ['program', 'programs'], absent => qr/: not on the PATH\z/},
);

# the version a module file declares, read from its first lines: nothing is loaded
sub _devel_version {
    my ($file) = @_;
    open(my $fh, '<', $file) or return;
    my $n = 0;
    while(my $line = <$fh>){
        last if ++$n > 400;
        return $1 if $line =~ m/\$(?:[\w:]*::)?VERSION\s*=\s*['"]?v?(\d[\d._]*)/;
    }
    return;
}

# perl: the version, and every module under @INC with its version
sub _devel_perl {
    my %mods;
    my $walk; $walk = sub {
        my ($dir, $prefix, $depth) = @_;
        return if $depth > 8;
        opendir(my $dh, $dir) or return;
        my @entries = sort grep {!m/\A\.\.?\z/} readdir($dh);
        closedir($dh);
        foreach my $e (@entries){
            my $path = "$dir/$e";
            if(-d $path and $e =~ m/\A[A-Za-z]\w*\z/){
                $walk->($path, "${prefix}${e}::", $depth + 1);
            } elsif($e =~ m/\A([A-Za-z]\w*)\.pm\z/ and -f $path){
                my $name = "$prefix$1";
                next if exists $mods{$name};
                $mods{$name} = _devel_version($path) // '?';
            }
        }
    };
    # not "/" nor "." (an @INC of "-I/" would walk the whole filesystem): the
    # module trees are the directories with a name of their own
    $walk->($_, '', 0) for grep {!ref($_) and -d $_ and m{\A/.} } @INC;
    print "perl $^V\n";
    print map {"$_ $mods{$_}\n"} sort keys %mods;
}

# c and c++: the compilers on the PATH (name and path), and the libraries of the
# pkg-config files (name and version), read from the files: no program runs
sub _devel_c {
    my @dirs = grep {length} split m/:/, $ENV{PATH} // '';
    foreach my $name (qw(cc gcc clang c++ g++ clang++ cpp)){
        my ($found) = grep {-f "$_/$name" and -x _} @dirs;
        print "$name $found/$name\n" if $found;
    }
    my @pc = grep {length} split m/:/, $ENV{PKG_CONFIG_PATH} // '';
    push @pc, qw(/usr/lib/x86_64-linux-gnu/pkgconfig /usr/lib/pkgconfig /usr/share/pkgconfig /usr/local/lib/pkgconfig);
    my %seen;
    foreach my $dir (grep {-d $_} @pc){
        opendir(my $dh, $dir) or next;
        foreach my $f (sort grep {m/\.pc\z/} readdir($dh)){
            (my $name = $f) =~ s/\.pc\z//;
            next if $seen{$name}++;
            my $version = '?';
            if(open(my $fh, '<', "$dir/$f")){
                while(my $line = <$fh>){
                    if($line =~ m/^Version:\s*(\S+)/){ $version = $1; last }
                }
                close($fh);
            }
            print "$name $version\n";
        }
        closedir($dh);
    }
}

# bash: the common tools, and where each one is on the PATH
sub _devel_bash {
    my @dirs = grep {length} split m/:/, $ENV{PATH} // '';
    foreach my $name (qw(bash git rg grep find sed awk python3 perl lua luarocks cc gcc clang make pkg-config convert magick lame)){
        my ($found) = grep {-f "$_/$name" and -x _} @dirs;
        print $found ? "$name $found/$name\n" : "$name: not on the PATH\n";
    }
}

# the list of a profile, run in a forked child (text, or a job for a sub-agent)
sub _devel_run {
    my ($profile) = @_;
    return _run($profile->{code}) if $profile->{code};
    my @argv = @{$profile->{exec}};
    return _run(sub {exec {$argv[0]} @argv or die "cannot run $argv[0]: $!\n"}, exit_ok => []);
}

# the list the image has, made at build time (see devel_build), or undef. The
# directory is AI_DEVEL_CACHE (default /usr/share/aicli/devel); a profile marked
# live (bash: the PATH of the machine) is never read from it.
sub _devel_built {
    my ($lang, $profile) = @_;
    return if $profile->{live};
    my $dir = $::ORIG_ENV{AI_DEVEL_CACHE} // '/usr/share/aicli/devel';
    return unless length $dir and -f "$dir/$lang";
    return ai::slurp("$dir/$lang");
}

# at build time: the list of every profile that is not live, written to $dir
sub devel_build {
    my ($dir) = @_;
    if(!-d $dir){
        require File::Path;
        File::Path::make_path($dir);
        die "cannot make $dir\n" unless -d $dir;
    }
    foreach my $lang (sort keys %DEVEL_PROFILE){
        next if $DEVEL_PROFILE{$lang}{live};
        my $raw = eval {_devel_run($DEVEL_PROFILE{$lang})};
        if($@){
            warn "devel $lang: no list at build time ($@)";
            next;
        }
        ai::spew("$dir/$lang", $raw // '');
        my @lines = split m/\n/, $raw // '';
        print "devel $lang: ".scalar(@lines)." lines\n";
    }
    return;
}


# theme: a name of the list, sent to the page as an event: no code, only a name
sub theme_5c2e {
    my ($t_args) = @_;
    my $name = lc(utils::trim($t_args->[0] // ''));
    die "no theme '$name': the themes are ".join(', ', @ai::THEMES)."\n"
        unless grep {$_ eq $name} @ai::THEMES;
    ai::emit(theme => {text => $name});
    return "the web interface is now $name\n";
}

# thinking: the model sets the session's thinking (ai::set_thinking), from its next request on
sub thinking_4b1e {
    my ($t_args) = @_;
    my $level = lc(utils::trim($t_args->[0] // ''));
    die "the level is one of: off, low, medium, high, default\n" unless $level =~ m/^(?:off|low|medium|high|default)$/;
    ai::set_thinking($level);
    return "thinking is now ".($level eq 'default' ? "the default (".(ai::thinking_setting() // 'the server\'s own').")" : $level)
        .", from your next request on\n";
}

# rename_session: the page renames this session when its answer is over (the master does it:
# the session's worker must have ended its turn first). Checked here for the name and for a
# session of that name, so the model hears of a refusal at once.
sub rename_session_8f2c {
    my ($t_args) = @_;
    my $to = utils::trim($t_args->[0] // '');
    die "a session name is wanted\n" unless length $to;
    die "the name '$to': letters, digits, '.', '_' or '-', starting with a letter, a digit or '_'\n"
        unless ai::valid_session_name($to);
    die "this session is '$ai::AI_SESSION' already\n" if defined $ai::AI_SESSION and $to eq $ai::AI_SESSION;
    die "there is a session '$to' already\n" if -e "$ai::SESSIONS_DIR/$to";
    ai::emit(rename => {to => $to});
    return "this session will be renamed to $to when this answer is over\n";
}

# list_sessions: the sessions of this session's project, as the page's list would show them (an
# empty one is left out, except this one), the newest first
sub list_sessions_3b7d {
    my ($t_args) = @_;
    my $filter = utils::trim($t_args->[0] // '');
    my $rx = length($filter) ? (eval {qr/$filter/} // die "the filter is not a regular expression: $filter\n") : undef;
    my $rel = defined $ai::AI_SESSION ? ai::session_project($ai::AI_SESSION) : '';
    my @shown = grep {
        ($_->{project} // '') eq ($rel // '')
        and (!$rx or $_->{name} =~ $rx)
    } @{ai::session_choices()};
    return "no session of this project matches '$filter'\n" unless @shown;
    my @lines = map {
        my $first = length($_->{first}) ? "  ".$_->{first} : '';
        $_->{name}.($_->{name} eq $ai::AI_SESSION ? "  (this one)" : "").
            "  ".ai::format_age($_->{age}).$first
    } @shown;
    splice(@lines, 100) if @lines > 100;
    return join("\n", @lines)."\n";
}

# create_session: the name is made here (the master checks it and makes the session); a session
# made in this answer is known here, so switch_session can name it at once
our %CREATED; # name => project, of the sessions this worker asked the master to make
sub create_session_9d4e {
    my ($t_args) = @_;
    my $name = utils::trim($t_args->[0] // '');
    if (length $name) {
        die "the name '$name': letters, digits, '.', '_' or '-', starting with a letter, a digit or '_'\n"
            unless ai::valid_session_name($name);
        die "there is a session '$name' already\n" if -e "$ai::SESSIONS_DIR/$name" or exists $CREATED{$name};
    } else {
        $name = "session-".ai::new_session_id();
    }
    $CREATED{$name} = ai::session_project($ai::AI_SESSION) // '';
    ai::emit(create => {name => $name});
    return "session $name is made in this project (switch_session goes to it, rename_session names it)\n";
}

# switch_session: the page switches to another session of this project when this answer is over
# (the master does it; a switch of the page away from this session in the meantime is not undone)
sub switch_session_5a1f {
    my ($t_args) = @_;
    my $to = utils::trim($t_args->[0] // '');
    die "a session name is wanted\n" unless length $to;
    die "there is no session '$to'\n"
        unless ai::valid_session_name($to) and (-d "$ai::SESSIONS_DIR/$to" or exists $CREATED{$to});
    die "this session is '$to' already\n" if $to eq ($ai::AI_SESSION // '');
    my $rel = defined $ai::AI_SESSION ? ai::session_project($ai::AI_SESSION) : '';
    my $theirs = exists $CREATED{$to} ? $CREATED{$to} : (ai::session_project($to) // '');
    die "'$to' is in another project: the page switches within this one\n"
        unless $theirs eq ($rel // '');
    ai::emit(switch => {to => $to});
    return "the page will switch to $to when this answer is over\n";
}

# models: the models of every provider of the chat, as provider/id
# the current time, for the datetime tool: the clock in the user's time zone (this machine's when none is set), the
# clock in a zone the tool is given, and a clock time converted from one zone to another; always UTC too. The date
# is not in the system prompt (it would change the start of every request), the model asks for it here.

# the result of $code run with TZ set to a zone of the database (the zone's rules), then TZ put back; '' is this
# machine's zone, as the process has it
sub datetime_zoned {
    my ($zone, $code) = @_;
    return $code->() unless length $zone;
    my $had = exists $ENV{TZ};
    my $was = $ENV{TZ};
    $ENV{TZ} = $zone;
    POSIX::tzset();
    my $r   = eval {$code->()};
    my $err = $@;
    if ($had) { $ENV{TZ} = $was } else { delete $ENV{TZ} }
    POSIX::tzset();
    die $err if $err;
    return $r;
}

# the clock of an instant in a zone, as the tool says it: the weekday, the date, the clock and the zone's name
sub datetime_clock {
    my ($epoch, $zone) = @_;
    return datetime_zoned($zone, sub {POSIX::strftime("%A %Y-%m-%d %H:%M:%S %Z (UTC%z)", localtime($epoch))});
}

sub datetime_utc {
    my ($epoch) = @_;
    return POSIX::strftime("%Y-%m-%d %H:%M:%S", gmtime($epoch));
}

# the instant of a clock time (YYYY-MM-DD HH:MM, seconds optional) read in a zone; undef when it is not one
sub datetime_instant {
    my ($text, $zone) = @_;
    my ($Y, $M, $D, $h, $m, $s) = $text =~ m/\A(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d)(?::(\d\d))?\z/ or return undef;
    $s //= 0;
    return undef unless $M >= 1 and $M <= 12 and $D >= 1 and $D <= 31 and $h <= 23 and $m <= 59 and $s <= 59;
    return eval {datetime_zoned($zone, sub {Time::Local::timelocal($s, $m, $h, $D, $M - 1, $Y)})};
}

sub datetime_label {
    my ($zone) = @_;
    return length($zone) ? $zone : "this machine's zone";
}

# calc: a scientific calculator, in this process: a tokenizer and a recursive descent parser that works the value out as
# it reads (no eval of the model's text). Statements are separated by ; or new lines, name = expr keeps a value.
# Precedence, low to high: + -, * / %, unary + -, ^ (right to left), n!, a number, a name, a call or brackets.
our %CALC_CONST = (pi => 4 * atan2(1, 1), e => exp(1), tau => 8 * atan2(1, 1), phi => (1 + sqrt(5)) / 2);
our $CALC_MAX = 4000;   # characters of an expression
sub _calc_num {
    my ($v, $what) = @_;
    die "$what is out of range or not defined\n" if $v != $v or $v == 9**9**9 or $v == -9**9**9;
    return $v;
}
sub _calc_whole {
    my ($v, $f) = @_;
    die "$f takes whole numbers: $v\n" unless $v == int($v);
    die "$f takes numbers from 0: $v\n" if $v < 0;
    return $v;
}
sub _calc_fact {
    my ($n) = @_;
    _calc_whole($n, 'factorial');
    die "factorial is too large above 170: $n\n" if $n > 170;
    my $r = 1;
    $r *= $_ for 2 .. $n;
    return $r;
}
sub _calc_gcd { my ($a, $b) = map {abs} @_; ($a, $b) = ($b, $a % $b) while $b; return $a }
sub _calc_funcs {
    my ($deg) = @_;
    my $in  = $deg ? sub { $_[0] * $CALC_CONST{pi} / 180 } : sub { $_[0] };
    my $out = $deg ? sub { $_[0] * 180 / $CALC_CONST{pi} } : sub { $_[0] };
    my $dom = sub { my ($ok, $f, $x) = @_; die "$f is not defined for $x\n" unless $ok; };
    # in degrees, a whole multiple of 90 has its exact sine and cosine (sin(180) is 0, not 1.2e-16)
    my $exact = sub {
        my ($x, $cos) = @_;
        return undef unless $deg and $x == int($x) and $x % 90 == 0;
        return (0, 1, 0, -1)[(($x / 90) + $cos) % 4];
    };
    my $stats = sub {
        my ($f, $min, @x) = @_;
        die "$f needs at least $min number".($min > 1 ? 's' : '')."\n" if @x < $min;
        return @x;
    };
    my $mean = sub { my $s = 0; $s += $_ for @_; return $s / @_ };
    my $var = sub {
        my @x = $stats->('var', 2, @_);
        my $m = $mean->(@x);
        my $s = 0; $s += ($_ - $m) ** 2 for @x;
        return $s / (@x - 1);
    };
    return {
        sqrt  => [1, 1, sub { $dom->($_[0] >= 0, 'sqrt', $_[0]); sqrt($_[0]) }],
        cbrt  => [1, 1, sub { my $x = shift; $x < 0 ? -((-$x) ** (1/3)) : $x ** (1/3) }],
        exp   => [1, 1, sub { exp($_[0]) }],
        ln    => [1, 1, sub { $dom->($_[0] > 0, 'ln', $_[0]); log($_[0]) }],
        log   => [1, 2, sub {
            my ($x, $b) = (@_, 10);
            $dom->($x > 0, 'log', $x);
            die "the base of log must be above 0 and not 1: $b\n" if $b <= 0 or $b == 1;
            return log($x) / log($b);
        }],
        log2  => [1, 1, sub { $dom->($_[0] > 0, 'log2', $_[0]); log($_[0]) / log(2) }],
        log10 => [1, 1, sub { $dom->($_[0] > 0, 'log10', $_[0]); log($_[0]) / log(10) }],
        sin   => [1, 1, sub { $exact->($_[0], 0) // sin($in->($_[0])) }],
        cos   => [1, 1, sub { $exact->($_[0], 1) // cos($in->($_[0])) }],
        tan   => [1, 1, sub {
            my $c = $exact->($_[0], 1) // cos($in->($_[0]));
            $dom->(abs($c) > 1e-15, 'tan', $_[0]);
            return ($exact->($_[0], 0) // sin($in->($_[0]))) / $c;
        }],
        asin  => [1, 1, sub { $dom->(abs($_[0]) <= 1, 'asin', $_[0]); $out->(atan2($_[0], sqrt(1 - $_[0] ** 2))) }],
        acos  => [1, 1, sub { $dom->(abs($_[0]) <= 1, 'acos', $_[0]); $out->(atan2(sqrt(1 - $_[0] ** 2), $_[0])) }],
        atan  => [1, 1, sub { $out->(atan2($_[0], 1)) }],
        atan2 => [2, 2, sub { $out->(atan2($_[0], $_[1])) }],
        sinh  => [1, 1, sub { (exp($_[0]) - exp(-$_[0])) / 2 }],
        cosh  => [1, 1, sub { (exp($_[0]) + exp(-$_[0])) / 2 }],
        tanh  => [1, 1, sub { my $x = shift; abs($x) > 20 ? ($x <=> 0) : (exp(2 * $x) - 1) / (exp(2 * $x) + 1) }],
        asinh => [1, 1, sub { my $x = shift; ($x <=> 0) * log(abs($x) + sqrt($x ** 2 + 1)) }],
        acosh => [1, 1, sub { $dom->($_[0] >= 1, 'acosh', $_[0]); log($_[0] + sqrt($_[0] ** 2 - 1)) }],
        atanh => [1, 1, sub { $dom->(abs($_[0]) < 1, 'atanh', $_[0]); log((1 + $_[0]) / (1 - $_[0])) / 2 }],
        abs   => [1, 1, sub { abs($_[0]) }],
        floor => [1, 1, sub { my $x = shift; my $i = int($x); $i > $x ? $i - 1 : $i }],
        ceil  => [1, 1, sub { my $x = shift; my $i = int($x); $i < $x ? $i + 1 : $i }],
        round => [1, 2, sub {
            my ($x, $d) = (@_, 0);
            die "round's digits are a whole number from -15 to 15: $d\n" unless $d == int($d) and abs($d) <= 15;
            my $m = 10 ** $d;
            # half away from zero, from the decimal text (so 2.675 is 2.68 as written, not as stored)
            my $r = sprintf("%.${\(15 - 1)}e", $x * $m);
            my $n = int(abs($r) + 0.5) * ($r < 0 ? -1 : 1);
            return $n / $m;
        }],
        trunc => [1, 1, sub { int($_[0]) }],
        sign  => [1, 1, sub { $_[0] <=> 0 }],
        min   => [1, -1, sub { my $m = shift; $_ < $m and $m = $_ for @_; $m }],
        max   => [1, -1, sub { my $m = shift; $_ > $m and $m = $_ for @_; $m }],
        sum   => [1, -1, sub { my $s = 0; $s += $_ for @_; $s }],
        mean  => [1, -1, sub { $mean->(@_) }],
        median => [1, -1, sub {
            my @x = sort {$a <=> $b} @_;
            return @x % 2 ? $x[$#x / 2] : ($x[@x / 2 - 1] + $x[@x / 2]) / 2;
        }],
        var   => [2, -1, sub { $var->(@_) }],
        stdev => [2, -1, sub { sqrt($var->(@_)) }],
        hypot => [2, -1, sub { my $s = 0; $s += $_ ** 2 for @_; sqrt($s) }],
        pow   => [2, 2, sub { _calc_pow(@_) }],
        fact  => [1, 1, sub { _calc_fact($_[0]) }],
        ncr   => [2, 2, sub {
            my ($n, $k) = map {_calc_whole($_, 'ncr')} @_;
            return 0 if $k > $n;
            $k = $n - $k if $k > $n - $k;
            my $r = 1;
            $r = $r * ($n - $k + $_) / $_ for 1 .. $k;
            return sprintf("%.0f", $r) + 0;
        }],
        npr   => [2, 2, sub {
            my ($n, $k) = map {_calc_whole($_, 'npr')} @_;
            return 0 if $k > $n;
            my $r = 1;
            $r *= $n - $_ for 0 .. $k - 1;
            return $r;
        }],
        gcd   => [2, -1, sub { my $g = _calc_whole(abs(shift), 'gcd'); $g = _calc_gcd($g, _calc_whole(abs($_), 'gcd')) for @_; $g }],
        lcm   => [2, -1, sub {
            my $l = _calc_whole(abs(shift), 'lcm');
            for my $x (map {_calc_whole(abs($_), 'lcm')} @_) {
                return 0 unless $l and $x;
                $l = $l / _calc_gcd($l, $x) * $x;
            }
            return $l;
        }],
    };
}
sub _calc_pow {
    my ($x, $y) = @_;
    die "0 to a negative power is not defined\n" if $x == 0 and $y < 0;
    die "a negative number to a power that is not whole is not a real number: $x ^ $y\n" if $x < 0 and $y != int($y);
    return $x ** $y;
}
# the tokens of one statement: [type, text]; types num, name, op
sub _calc_tokens {
    my ($s) = @_;
    my @t;
    pos($s) = 0;
    while (pos($s) < length $s) {
        if ($s =~ m/\G\s+/gc) { next }
        elsif ($s =~ m/\G((?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?)/gc) { push @t, ['num', $1] }
        elsif ($s =~ m/\G([A-Za-z_][A-Za-z0-9_]*)/gc) { push @t, ['name', $1] }
        elsif ($s =~ m/\G(\*\*|[-+*\/%^(),=!])/gc) { push @t, ['op', $1 eq '**' ? '^' : $1] }
        else {
            my ($c) = $s =~ m/\G(.)/gcs;
            die "the calculator does not know '$c' (at ".(pos($s)).")\n";
        }
    }
    return \@t;
}
sub _calc_eval {
    my ($t, $vars, $f) = @_;
    my $i = 0;
    my $peek = sub { $i < @$t ? $t->[$i] : ['end', ''] };
    my $is = sub { my $x = $peek->(); $x->[0] eq 'op' and $x->[1] eq $_[0] };
    my $want = sub { die "expected '$_[0]', found ".(($peek->()->[1] // '') eq '' ? 'the end' : "'".$peek->()->[1]."'")."\n" unless $is->($_[0]); $i++ };
    my ($expr, $term, $unary, $power, $postfix, $atom);
    $expr = sub {
        my $v = $term->();
        while ($is->('+') or $is->('-')) {
            my $op = $t->[$i++][1];
            my $r = $term->();
            $v = $op eq '+' ? $v + $r : $v - $r;
        }
        return $v;
    };
    $term = sub {
        my $v = $unary->();
        while ($is->('*') or $is->('/') or $is->('%')) {
            my $op = $t->[$i++][1];
            my $r = $unary->();
            if ($op eq '*') { $v *= $r; next }
            die "division by zero\n" if $r == 0;
            if ($op eq '/') { $v /= $r; next }
            $v = $v - $r * POSIX::floor($v / $r);   # the remainder has the divisor's sign, for numbers that are not whole too
        }
        return $v;
    };
    $unary = sub {
        return -$unary->() if $is->('-') and ++$i;
        return $unary->() if $is->('+') and ++$i;
        return $power->();
    };
    $power = sub {
        my $v = $postfix->();
        return $v unless $is->('^');
        $i++;
        return _calc_pow($v, $unary->());   # right to left, and 2^-1 works
    };
    $postfix = sub {
        my $v = $atom->();
        while ($is->('!')) { $i++; $v = _calc_fact($v) }
        return $v;
    };
    $atom = sub {
        my $x = $peek->();
        if ($x->[0] eq 'num') { $i++; return 0 + $x->[1] }
        if ($is->('(')) { $i++; my $v = $expr->(); $want->(')'); return $v }
        if ($x->[0] eq 'name') {
            $i++;
            my $n = lc $x->[1];
            if ($is->('(')) {
                my $fn = $f->{$n} or die "no function $x->[1]\n";
                $i++;
                my @a;
                unless ($is->(')')) {
                    push @a, $expr->();
                    push @a, $expr->() while $is->(',') and ++$i;
                }
                $want->(')');
                my ($min, $max, $code) = @$fn;
                die "$n takes ".($max < 0 ? "at least $min" : $min == $max ? $min : "$min or $max")." argument".(($max < 0 ? $min : $max) == 1 ? '' : 's').", not ".scalar(@a)."\n"
                    if @a < $min or ($max >= 0 and @a > $max);
                return _calc_num($code->(@a), "$n(".join(', ', @a).")");
            }
            return $vars->{$x->[1]} if exists $vars->{$x->[1]};
            return $CALC_CONST{$n} if exists $CALC_CONST{$n};
            die $f->{$n} ? "$x->[1] is a function: give its arguments in brackets\n" : "no value named $x->[1] (give it one with $x->[1] = ...)\n";
        }
        die "expected a number, a name or '(', found ".($x->[1] eq '' ? 'the end' : "'$x->[1]'")."\n";
    };
    my $v = $expr->();
    die "unexpected '".$peek->()->[1]."'\n" if $i < @$t;
    return _calc_num($v, 'the result');
}
# a result as text: 15 significant digits, no exponent for ordinary sizes, no trailing zeros
sub calc_format {
    my ($v) = @_;
    return '0' if $v == 0;
    my $s = sprintf("%.15g", $v);
    $s = '0' if $s eq '-0';
    return $s;
}
sub calc_3e9a {
    my ($t_args) = @_;
    my $text = $t_args->[0] // '';
    my $angles = lc utils::trim($t_args->[1] // '');
    die "angles is deg or rad (empty for radians): $angles\n" unless $angles =~ m/\A(?:|deg|degrees|rad|radians)\z/;
    die "nothing to work out\n" unless $text =~ m/\S/;
    die "the expression is longer than $CALC_MAX characters\n" if length($text) > $CALC_MAX;
    utils::load_cpan("POSIX");
    my $f = _calc_funcs($angles =~ m/\Adeg/);
    my (%vars, @out, $failed);
    my @stmts = grep {m/\S/} split m/[;\n]/, $text;
    die "at most 100 statements\n" if @stmts > 100;
    for my $st (@stmts) {
        my $show = utils::trim($st) =~ s/\s+/ /gr;
        my $r = eval {
            my $t = _calc_tokens($st);
            my $name;
            if (@$t >= 2 and $t->[0][0] eq 'name' and $t->[1][0] eq 'op' and $t->[1][1] eq '=') {
                $name = $t->[0][1];
                die "$name is a constant\n" if exists $CALC_CONST{lc $name};
                die "$name is a function\n" if $f->{lc $name};
                splice(@$t, 0, 2);
            }
            die "an = can only follow a name at the start\n" if grep {$_->[0] eq 'op' and $_->[1] eq '='} @$t;
            die "nothing after =\n" unless @$t;
            my $v = _calc_eval($t, \%vars, $f);
            $vars{$name} = $v if defined $name;
            return [$name, calc_format($v)];
        };
        if (defined $r) { push @out, defined $r->[0] ? "$r->[0] = $r->[1]" : "$show = $r->[1]"; next }
        (my $e = $@) =~ s/\n\z//;
        push @out, "$show: error: $e";
        $failed = 1;
    }
    # a failed statement makes the call an error, with the results of the others in it
    die join("\n", @out)."\n" if $failed;
    return join("\n", @out)."\n";
}

sub datetime_4b8e {
    my ($t_args) = @_;
    my ($zone, $time, $from) = map {utils::trim($t_args->[$_] // '')} 0 .. 2;
    my $home = ai::account_settings()->{timezone} // '';
    my ($to, $zerr) = ai::zone_clean($zone);
    die "$zerr\n" if defined $zerr;
    my ($read, $ferr) = ai::zone_clean($from);
    die "$ferr\n" if defined $ferr;
    my $now   = time();
    my @lines = ("now in ".datetime_label($home).": ".datetime_clock($now, $home)."; in UTC ".datetime_utc($now));
    push @lines, "in ".datetime_label($to).": ".datetime_clock($now, $to) if length $to;
    if (length $time) {
        my $in    = length($read) ? $read : $home;
        my $epoch = datetime_instant($time, $in)
            // die "the time is a date and a clock, YYYY-MM-DD HH:MM (or with :SS), read in ".datetime_label($in)."\n";
        my $out = length($to) ? $to : $home;
        push @lines, "$time in ".datetime_label($in)." is ".datetime_clock($epoch, $out)."; in UTC ".datetime_utc($epoch);
    }
    return join("\n", @lines);
}

# the location the user set in the page's settings, for the account of the project: the place, the time zone and
# the units, as they are now. The tool reads them on each call, so a session made before a change has them too
# (its prompt keeps what it was made with). Nothing is looked up here: it tells what the user set.
# --- remote agents' typed tools (remote_tools.pm, remote_hub.pm, through the broker) ---
# They are offered in the web interface only, for a project of an account, with a broker to ask.
# The broker's answer comes through ui::_broker_ask (its socket, or the tests' stand-in).

our $REMOTE_OUT = 64 * 1024; # the output of a remote call the chat takes

sub _remote_available {
    return 0 unless $::UI and defined _workspace_project();
    return ui::broker_configured() ? 1 : 0;
}

# account/project of the workspace, undef when it is not in an account's directory
sub _workspace_project {
    return undef unless defined $ai::ROOT and defined $ai::WORKSPACE
        and $ai::WORKSPACE =~ m{\A\Q$ai::ROOT\E/([^/]+/[^/]+)(?:/|\z)};
    return $1;
}

# a request to the broker as a tool's request: waited for in the loop (the main agent), or a job of
# the event loop for a sub-agent (like _http); $finish gets the broker's answer
sub _remote_tool {
    my ($req, $finish, %o) = @_;
    my $start = sub {
        my ($done) = @_;
        ui::_broker_ask($req, sub {$done->($_[0])}, wait => $o{wait});
    };
    return bless({start => $start, finish => $finish}, 'tools::job') if $ASYNC;
    my ($over, $r);
    $start->(sub {($r, $over) = ($_[0], 1)});
    loop::run(sub {$over});
    return &{$finish}($r);
}

# --- helpers (helpers.pm is the master's side; PLAN.md, "Plan: helpers") ---
# The worker asks the master over its socket: the event "helper" carries the request (ui::publish). The master's answers come
# back as the messages helper_result (tools::helper_answer) and helper_progress (tools::helper_progress). The helper tool is a
# job, so the chat goes on while the helper works; its report is the job's result. The worker never talks to the broker.
# where this chat runs and what this server can do for it (the master says it, helpers::hello): the helper tool's text names
# the services a chat on an agent does not have itself, so that a picture is asked from this server and not drawn by a script
our %HELPER_LAST;  # the place and services of the last helpers message: the machines message (helper_machines) keeps them
sub helper_place {
    my ($place, $services, $machines) = @_;
    %HELPER_LAST = (place => $place, services => $services);
    my @s = grep {defined and !ref and m/\A[a-z0-9 ]{1,40}\z/i} @{ref $services eq 'ARRAY' ? $services : []};
    my $text = $HELPER_TEXT;
    $text .= ". IMPORTANT: this chat runs on the agent, and only the machine \"this server\" has the services for: ".join(', ', @s)
        .". When the user asks for one of these, call helper at once with machine \"this server\" (name it studio, for example) and pass"
        ." the wish on; do not make a substitute with a script" if length($place // '') and @s;
    $text .= _machines_text($machines);
    $TOOLS->{helper}{description} = $text;
    return;
}

# the machines message (helpers.pm machine_lines), once at a worker's start: the names of the connected machines and what
# they have, in the helper tool's text. Five machines and 720 characters at most; a line with other characters is left out.
sub _machines_text {
    my ($machines) = @_;
    return '' unless ref $machines eq 'ARRAY';
    my @keep;
    for my $l (@$machines) {
        next unless defined $l and !ref $l and length $l <= 200 and $l =~ m{\A[A-Za-z0-9 ._+()/@,:;-]+\z};
        last if @keep == 5;
        my $line = join('; ', @keep, $l);
        last if length(". The user's machines connected now: $line. When the user says \"the agent\" they mean such a machine, not you: call helper at once. What they name (a repository, a module, a test) is there: do not look for it in this directory first") > 720;
        push @keep, $l;
    }
    return '' unless @keep;
    return ". The user's machines connected now: ".join('; ', @keep)
        .". When the user says \"the agent\" they mean such a machine, not you: call helper at once. What they name (a repository, a module, a test) is there: do not look for it in this directory first";
}

# the machines message: the helper tool's text with the machines (the place and the services are those of the last message)
sub helper_machines {
    my ($machines) = @_;
    helper_place($HELPER_LAST{place}, $HELPER_LAST{services}, $machines);
    return;
}

our %HELPER_WAIT; # id => {done => sub, note => sub}: the calls that wait for the master's answer

sub _helper_id { return join '', map {sprintf '%x', int rand 16} 1 .. 16 }

# a helper's name as the model gave it (spaces to dashes; the master checks it again)
sub _helper_name {
    my ($raw) = @_;
    my $n = lc utils::trim($raw // '');
    $n =~ s/\s+/-/g;
    die "a helper name is needed: 1 to 32 letters, digits, - or _ (for example builds)\n"
        unless $n =~ m/\A[a-z0-9][a-z0-9_-]{0,31}\z/;
    return $n;
}

# helper {name, task, machine}: a task of a helper, a job: the call answers at once and the report comes as its result
sub helper_3e8a {
    my ($t_args) = @_;
    my $name = _helper_name(ai::to_text($t_args->[0]));
    my $task = ai::to_text($t_args->[1]);   # the arguments are bytes (parse_tool_calls)
    die "the task is empty: say what the helper does\n" unless $task =~ m/\S/;
    die "the task is longer than 64 KB: put the detail in a file of the project\n" if length($task) > 64 * 1024;
    my $machine = utils::trim(ai::to_text($t_args->[2]));
    my $files = ai::to_text($t_args->[3]);   # the files of this project the helper needs, comma separated (helper_files.pm)
    my $id = _helper_id();
    my $req = {op => 'task', id => $id, name => $name, task => $task, (length $machine ? (machine => $machine) : ()),
        (length $files ? (files => $files) : ())};
    return bless({
        start => sub {
            my ($done, $note) = @_;
            $HELPER_WAIT{$id} = {done => $done, note => $note};
            ui::publish(helper => $req);
        },
        # the report (or the error) is the job's result; an error ends the job as a failure
        finish => sub {
            my ($r) = @_;
            die "$r->{error}\n" if ref $r eq 'HASH' and defined $r->{error};
            return ref $r eq 'HASH' ? $r->{text} : $r;
        },
        cancel => sub {
            delete $HELPER_WAIT{$id};
            ui::publish(helper => {op => 'cancel', id => $id});
        },
    }, 'tools::job');
}

# restart_agent {machine, force, update}: restarts an agent of the user (update: fetches and builds the newest version first);
# the master answers when the agent is back, as the helper tool's job does
sub restart_agent_6d2a {
    my ($t_args) = @_;
    my $machine = utils::trim(ai::to_text($t_args->[0]));
    my $force = utils::trim(ai::to_text($t_args->[1]));
    my $update = utils::trim(ai::to_text($t_args->[2]));
    my $id = _helper_id();
    my $req = {op => 'restart', id => $id, (length $machine ? (machine => $machine) : ()),
        force => ($force =~ m/\A(?:yes|y|true|1)\z/i ? 1 : 0), update => ($update =~ m/\A(?:yes|y|true|1)\z/i ? 1 : 0)};
    return bless({
        start => sub {
            my ($done, $note) = @_;
            $HELPER_WAIT{$id} = {done => $done, note => $note};
            ui::publish(helper => $req);
        },
        finish => sub {
            my ($r) = @_;
            die "$r->{error}\n" if ref $r eq 'HASH' and defined $r->{error};
            return ref $r eq 'HASH' ? $r->{text} : $r;
        },
        cancel => sub {
            delete $HELPER_WAIT{$id};
            ui::publish(helper => {op => 'cancel', id => $id});
        },
    }, 'tools::job');
}

# helpers {name, search}: the machines and the project's helpers; with a name its last tasks, with a search the lines of its
# history that contain it. The master answers; this waits for the answer in the loop, 30 seconds at most.
sub helpers_c41d {
    my ($t_args) = @_;
    my $raw = utils::trim(ai::to_text($t_args->[0]));
    my $name = length $raw ? _helper_name($raw) : '';
    my $search = utils::trim(ai::to_text($t_args->[1]));
    my $id = _helper_id();
    my ($over, $r, $late);
    $HELPER_WAIT{$id} = {done => sub { ($r) = @_; $over = 1 }};
    ui::publish(helper => {op => 'list', id => $id, name => $name, (length $search ? (search => $search) : ())});
    loop::timer(30, sub { $late = 1 });
    loop::run(sub { $over or $late });
    if (!$over) {
        delete $HELPER_WAIT{$id};
        die "the master did not answer in 30 seconds\n";
    }
    die "$r->{error}\n" if defined $r->{error};
    return $r->{text} // '';
}

# the master's answer to a request: the task's report or its error, or the list's text
sub helper_answer {
    my ($r) = @_;
    return unless ref $r eq 'HASH' and defined $r->{id} and !ref $r->{id};
    my $w = delete $HELPER_WAIT{$r->{id}} or return; # cancelled, or not asked here
    if (defined $r->{error}) {
        $w->{done}->({error => "".$r->{error}});
    } else {
        $w->{done}->({text => "".($r->{text} // '')});
    }
    return;
}

# the helper's progress: a line of what it does now, shown as the job's progress
sub helper_progress {
    my ($p) = @_;
    return unless ref $p eq 'HASH' and defined $p->{id} and !ref $p->{id};
    my $w = $HELPER_WAIT{$p->{id}} or return;
    $w->{note}->(progress => substr("".($p->{text} // ''), 0, 120)) if $w->{note};
    return;
}

# the agents of an account and their tools, as remote_list says them
sub _remote_list_text {
    my ($agents) = @_;
    return "no agent of this account is enrolled (an agent is started on a machine with ai.pl --agent --tools FILE)\n"
        unless @$agents;
    my @lines;
    for my $a (@$agents) {
        push @lines, "agent $a->{name}: ".($a->{online} ? 'connected' : 'not connected');
        push @lines, "  no tools" unless @{$a->{tools}};
        for my $t (@{$a->{tools}}) {
            my @p = map {$_->{name}.' ('.$_->{type}.($_->{required} ? '' : ', optional').')'} @{$t->{params}};
            push @lines, "  $t->{name}: $t->{description}".(@p ? ' [arguments: '.join(', ', @p).']' : ' [no arguments]');
        }
    }
    return join("\n", @lines)."\n";
}

# remote_list: the agents of the project's account, connected or not, with their tools
sub remote_list_9c41 {
    my $project = _workspace_project() // die "this project is not in an account's directory\n";
    my ($account) = split m{/}, $project;
    return _remote_tool({op => 'remote_tools', user => $account}, sub {
        my ($r) = @_;
        die "the broker: ".($r->{error} // 'no answer')."\n" unless $r->{ok};
        return _remote_list_text($r->{agents});
    });
}

# remote_call: a tool of one agent, run on its machine; the broker checks the arguments against the
# agent's tools, and the agent checks them again before it builds the argv
sub remote_call_b72e {
    my ($t_args) = @_;
    my $agent = utils::trim($t_args->[0] // '');
    my $tool  = utils::trim($t_args->[1] // '');
    my $text  = utils::trim($t_args->[2] // '');
    my $project = _workspace_project() // die "this project is not in an account's directory\n";
    die "an agent is named (remote_list shows them)\n" unless length $agent;
    die "a tool is named (remote_list shows them)\n" unless length $tool;
    my $args = {};
    if (length $text) {
        $args = eval {$::JSON->decode($text)};
        die "the arguments are a JSON object, for example {\"name\": \"x\"}\n" unless ref($args) eq 'HASH';
    }
    return _remote_tool({op => 'call', project => $project, agent => $agent, tool => $tool, arguments => $args,
        session => $ai::AI_SESSION, timeout => 60}, sub {
        my ($r) = @_;
        die "the broker: ".($r->{error} // 'no answer')."\n" unless $r->{ok};
        my $out = ai::to_text(MIME::Base64::decode_base64($r->{output} // ''));
        die "exit code: $r->{exit}, output: $out" if $r->{exit};
        $out = substr($out, 0, $REMOTE_OUT)."\n[... cut here, there is more than $REMOTE_OUT bytes ...]\n"
            if length($out) > $REMOTE_OUT;
        return $out;
    }, wait => 300);
}

sub location_c7e1 {
    my $s = ai::account_settings();
    my $city  = $s->{city} // '';
    my $place = join(', ', grep {length} ($city, length($s->{lat} // '') ? "lat $s->{lat}, lon $s->{lon}" : ''));
    my $zone  = $s->{timezone} // '';
    # the device's position, while it is fresh (the page's "use my position"): it comes first, the settings after it
    my $fix = ai::account_position();
    my @lines;
    if ($fix) {
        my $mins = int((time() - $fix->{time}) / 60);
        my $ago  = $mins < 1 ? 'under a minute ago' : "$mins min ago";
        my $acc  = defined $fix->{accuracy} ? "accuracy $fix->{accuracy} m" : 'accuracy unknown';
        push @lines, "place: lat $fix->{lat}, lon $fix->{lon}, from the user's device ($ago, $acc)";
        push @lines, "place in the settings: ".(length($place) ? $place : 'none set');
    } else {
        push @lines, "place: ".(length($place) ? $place : 'none set');
    }
    push @lines,
        "time zone: ".(length($zone) ? $zone : "none set (this machine's)"),
        "temperatures: ".($s->{temperature} eq 'fahrenheit' ? 'Fahrenheit' : 'Celsius')
            ."; measures: ".($s->{measures} eq 'imperial' ? 'imperial' : 'metric');
    push @lines, "the user sets a city, a position and a time zone in the page's settings (the menu)"
        unless ($fix or length($place)) and length($zone);
    return join("\n", @lines);
}

sub models_3c9a {
    my ($t_args) = @_;
    my $filter = utils::trim($t_args->[0] // '');
    my $rx = length($filter) ? (eval {qr/$filter/i} // die "the filter is not a regular expression: $filter\n") : undef;
    my ($pairs, $errors) = ai::all_models();
    die "no provider gave a model list: ".join('; ', @$errors)."\n" if !@$pairs and @$errors;
    my $current = ai::current_label();
    # the filter is for the model ids and the kinds (image, chat, ...); the labels show the provider in front
    my @shown = $rx ? grep {$_->[1] =~ $rx || (ai::model_kind(ai::model_label($_)) // '') =~ $rx} @$pairs : @$pairs;
    my @labels = map {ai::model_label($_)} @shown;
    my $total = @labels;
    my $head = "models: $total".($rx ? " matching '$filter'" : "")
        .(@$errors ? " (no list from: ".join('; ', @$errors).")" : "");
    return "$head\n" unless $total;
    my @lines = map {
        my $ctx = $ai::MODEL_CONTEXT{$_};
        my @about = grep {length} ai::model_about($_), (defined $ctx ? "context $ctx" : '');
        $_.(@about ? "  (".join('; ', @about).")" : "").($_ eq $current ? "  current" : "");
    } @labels;
    splice(@lines, 200) if $total > 200;
    return join("\n", $head, @lines, ($total > 200 ? ("... ".($total - 200)." more, give a filter") : ()))."\n";
}

# model: switch to one of them, as provider/id (or a bare id, when it is in one list only)
sub model_7e21 {
    my ($t_args) = @_;
    my $choice = utils::trim($t_args->[0] // '');
    die "no model given: an id from models, as provider/id\n" unless length $choice;
    my ($pairs) = ai::all_models();
    my $pair = ai::resolve_model($choice, $pairs)
        or die "no model '$choice' at any provider: look for it with models\n";
    if(defined(my $why = ai::chat_model_error(ai::model_label($pair)))){
        die $why;
    }
    # the switch is for the next message: this answer finishes with the current model
    $ai::PENDING_MODEL = [@$pair];
    return "the model changes to ".ai::model_label($pair)." when the next message comes; "
        ."this answer finishes with the current model\n";
}

sub devel_9c3e {
    my ($t_args) = @_;
    my $lang   = lc(utils::trim($t_args->[0] // ''));
    my $filter = utils::trim($t_args->[1] // '');
    my $profile = $DEVEL_PROFILE{$lang}
        or die "no profile for '$lang': the profiles are ".join(', ', sort keys %DEVEL_PROFILE)."\n";
    # the whole list of the perl modules is not for the chat: a name is asked for
    if($lang eq 'perl' and !length $filter){
        return "devel perl: give a filter, a regular expression for the module names, such as ^JSON or ^PDL::. "
            ."For one module, perl -MName -e 'print \$Name::VERSION' says whether it is there and which version\n";
    }
    my $rx = length($filter) ? (eval {qr/$filter/i} // die "the filter is not a regular expression: $filter\n") : undef;
    my $format = sub {
        my ($raw, $note) = @_;
        my @lines = grep {length} split m/\n/, $raw // '';
        my $head = $profile->{header} && @lines ? shift @lines : undef; # the interpreter's version: not an entry
        @lines = grep {my ($name) = split ' ', $_; $name =~ $rx} @lines if $rx; # the filter is for the names
        my $absent = $profile->{absent};
        my $total = grep {!($absent and $_ =~ $absent)} @lines; # the entries (a missing program is shown, not counted)
        my ($one, $many) = @{$profile->{unit} // ['line', 'lines']};
        my $count = "$total ".($total == 1 ? $one : $many).($total ? '' : ' (none found)');
        my $shown = @lines;
        splice(@lines, 40) if $shown > 40;
        return join("\n", "devel $lang".($rx ? " matching '$filter'" : "").($note // '').": $count".($head ? " ($head)" : ""),
            @lines, ($shown > 40 ? ("... ".($shown - 40)." more, give a narrower filter") : ()))."\n";
    };
    return $format->($DEVEL_CACHE{$lang}) if defined $DEVEL_CACHE{$lang};
    if(defined(my $built = _devel_built($lang, $profile))){
        # made when the image was built: the same image, the same list
        $DEVEL_CACHE{$lang} = $built;
        return $format->($built, ' (built with the image)');
    }
    my $failed = sub {
        my ($err) = @_;
        my ($first) = split m/\n/, $err // '';
        return "devel $lang: not installed here, or it gave no list ($first)\n";
    };
    my $known = sub {
        my ($raw) = @_;
        $DEVEL_CACHE{$lang} = $raw;
        return $format->($raw);
    };
    my $run = eval {_devel_run($profile)};
    return $failed->($@) if $@;
    return $known->($run) unless ref($run) eq 'tools::job';
    # a sub-agent: the probe is a job of the loop, the answer when it is over
    my $inner = $run->{finish};
    $run->{finish} = sub {
        my $out = eval {$inner->(@_)};
        return $failed->($@) if $@;
        return $known->($out);
    };
    return $run;
}

sub write_edf5 {
    my ($t_args) = @_;
    my $path = _path($t_args->[0]);
    log::info("WRITE: $path");
    die "is a directory: $path\n" if -d $path;
    _changing($path, 'write', $t_args->[1] // '');
    open(my $fh, '>', $path)
        or die "Cannot write to $path: $!\n";
    print {$fh} $t_args->[1] // '';
    close($fh)
        or die "problem running tool 'write' for $path: $!\n";
    return "[OK] written to $path";
}

# The file tools below are plain perl, in the chat process: no fork, no shell.

sub _slurp {
    my ($file) = @_;
    die "is a directory: $file\n" if -d $file;
    open(my $fh, '<', $file)
        or die "cannot read $file: $!\n";
    local $/;
    my $content = <$fh>;
    close($fh);
    return $content // "";
}

# Where a path really leads, as an absolute path without links, "." and "..".
# Done here, name by name: a symbolic link (readlink) is replaced by what it
# points to, ".." drops the name before it. That is text work on names that
# were each looked at, never a pattern over the whole path: a pattern cannot
# see links. What does not exist is taken as the name it is, so this also
# says where a new file would be, or where a link to nowhere points.
# With $nofollow the last name stays itself, link or not.
sub _resolve {
    my ($path, $nofollow) = @_;
    utils::load_cpan("File::Spec");
    my @todo = grep {length and $_ ne '.'} split m{/+}, File::Spec->rel2abs($path);
    my (@done, $links);
    while(@todo){
        my $name = shift @todo;
        if($name eq '..'){
            pop @done; # @done has no links: the name before is the parent
            next;
        }
        my $here = '/'.join('/', @done, $name);
        if(-l $here and !($nofollow and !@todo)){
            die "too many symbolic links: $path\n" if ++$links > 40;
            my $target = readlink($here) // die "cannot read the link $here: $!\n";
            @done = () if $target =~ m{\A/};
            unshift @todo, grep {length and $_ ne '.'} split m{/+}, $target;
            next;
        }
        push @done, $name;
    }
    return '/'.join('/', @done);
}

# The workspace: the file tools only touch what is inside $ai::WORKSPACE (and
# the directories of AI_WORKSPACE_ALLOW). Returns the path as given (trimmed)
# when it is inside, dies otherwise. What counts is where the path really
# leads (_resolve): a link in the workspace that points out of it is outside.
# With nofollow the last part is taken as the entry itself, not what it links
# to (delete, move).
# This holds the file tools back, not bash or perl: for those the container
# is the fence.
sub _path {
    my ($path, %o) = @_;
    $path = utils::trim($path // '');
    $path = $o{default} if !length($path) and defined $o{default};
    my $root = $ai::WORKSPACE;
    return $path unless defined $root and length($path);
    my $outside = "outside of the workspace ($root): $path\n";
    die $outside if $o{nofollow} and $path =~ m{(?:\A|/)\.\.?/*\z};
    my $real = eval {_resolve($path, $o{nofollow})} // die $outside;
    foreach my $ok ($root, @ai::WORKSPACE_ALLOW){
        return $path if $ok eq '/' or $real eq $ok or index($real, "$ok/") == 0;
    }
    die $outside;
}

our @CHANGES; # file contents changed by the last tools: {tool, path, old, new}
our @IMAGES;  # pictures the image tool read, for the next message: {path, mime, data}
our $UNDO_SEQ = 0;

# Remember how to take a file change back: a line in the undo journal of the
# session, with a copy of what is about to be lost. See ai::undo_last.
sub _journal {
    my (%e) = @_;
    my $dir = $ai::AI_SESSION_DIR;
    return unless defined $dir and -d $dir;
    eval {
        $dir .= "/undo";
        -d $dir or mkdir $dir or die "$dir: $!\n";
        utils::load_cpan("File::Spec");
        $e{$_} = File::Spec->rel2abs($e{$_}) for grep {defined $e{$_}} qw(path to);
        if(defined(my $old = delete $e{old})){
            if(length($old) <= ($::ORIG_ENV{AI_UNDO_MAX_SIZE} // 8_000_000)){
                $e{backup} = sprintf("%d-%d-%04d", time(), $$, ++$UNDO_SEQ);
                ai::spew("$dir/$e{backup}", $old);
            }
            $e{mode} = (stat($e{path}))[2];
            $e{existed} = 1;
        }
        open(my $fh, '>>', "$dir/journal") or die "$dir/journal: $!\n";
        print {$fh} JSON::XS->new->utf8->canonical->encode(\%e)."\n";
        close($fh);
        1;
    } or log::info("undo journal: $@");
    return;
}

# a file is about to get new content
sub _changing {
    my ($file, $tool, $new, %o) = @_;
    my $old = (-f $file) ? _slurp($file) : undef;
    _journal(op => 'write', tool => $tool, path => $file, old => $old);
    # a change to a binary file (old or new) has no diff of its bytes: "a binary file" is shown instead
    push @CHANGES, {tool => $tool, path => $file, old => $old, new => $new,
        binary => ($o{binary} or ai::is_binary($old) or ai::is_binary($new)) ? 1 : 0};
    return;
}

# write through a temp file and rename: all of it or nothing, mode kept
sub _spew {
    my ($file, $content, $tool) = @_;
    _changing($file, $tool // 'write', $content);
    my $tmp  = "$file.aicli.$$";
    my $mode = (stat($file))[2];
    open(my $fh, '>', $tmp)
        or die "cannot write $tmp: $!\n";
    print {$fh} $content;
    if(!close($fh)){
        my $err = $!;
        unlink $tmp;
        die "cannot write $tmp: $err\n";
    }
    chmod($mode & 07777, $tmp) if defined $mode;
    if(!rename($tmp, $file)){
        my $err = $!;
        unlink $tmp;
        die "cannot replace $file: $err\n";
    }
    return;
}

sub lines_7b06 {
    my ($t_args) = @_;
    my $file  = _path($t_args->[0]);
    my $range = utils::trim($t_args->[1] // '');
    my @lines = split m/\n/, _slurp($file), -1;
    pop @lines if @lines and $lines[-1] eq '';
    my ($from, $to) = (1, scalar(@lines));
    if($range =~ m/^(\d+)\s*(?:[-,]\s*(\d+|\$)?)?$/){
        $from = $1;
        $to   = (defined $2 and $2 ne '$') ? $2 : ($range =~ m/[-,]/ ? scalar(@lines) : $1);
    } elsif(length($range)){
        die "bad range '$range', use first-last\n";
    }
    $from = 1 if $from < 1;
    $to = @lines if $to > @lines;
    die "no such lines, $file has ".scalar(@lines)." lines\n" if $from > $to and @lines;
    return join('', map {"$_\t$lines[$_ - 1]\n"} $from .. $to);
}

sub replace_91c4 {
    my ($t_args) = @_;
    my $file = _path($t_args->[0]);
    my ($old, $new) = ($t_args->[1] // '', $t_args->[2] // '');
    die "the old text is empty\n" unless length($old);
    my $content = _slurp($file);
    my $count = () = $content =~ m/\Q$old\E/g;
    die "the old text is not in $file, mind the exact whitespace\n" unless $count;
    die "the old text is $count times in $file, add lines around it to make it unique\n" if $count > 1;
    my $at = index($content, $old);
    substr($content, $at, length($old)) = $new;
    _spew($file, $content, 'replace');
    return "[OK] replaced in $file at line ".(1 + (substr($content, 0, $at) =~ tr/\n//));
}

# address of an ed command -> line number
sub _ed_addr {
    my ($addr, $lines, $after) = @_;
    return scalar(@$lines) if $addr eq '$';
    return $addr + 0 if $addr =~ m/^\d+$/;
    my ($re) = $addr =~ m{^/(.*)/$}s;
    my $rx = eval {qr/$re/}
        or die "bad regex in address $addr\n";
    foreach my $i (($after // 0) .. $#$lines){
        return $i + 1 if $lines->[$i] =~ $rx;
    }
    die "no line matches $addr\n";
}

# apply an ed script (a, i, c, d, s) to a text, returns the new text
sub ed_apply {
    my ($text, $script) = @_;
    my @lines = split m/\n/, $text, -1;
    my $eol = (@lines and $lines[-1] eq '') ? 1 : 0;
    pop @lines if $eol;
    $eol = 1 unless length($text);
    my @cmds = split m/\n/, $script // '', -1;
    my $n = 0;
    my $addr_rx = qr{\d+|\$|/(?:[^/\\]|\\.)*/};
    while(@cmds){
        my $c = shift @cmds;
        next if $c =~ m/^\s*$/ or $c =~ m/^\s*[wq]\s*$/;
        $n++;
        my ($a1, $a2, $op, $rest) = $c =~ m{^\s*(?:($addr_rx)(?:,($addr_rx))?)?\s*([acdis])(.*)$}s
            or die "command $n: cannot parse '$c'\n";
        eval {
            die "needs a line address\n" unless defined $a1;
            my $from = _ed_addr($a1, \@lines);
            my $to   = defined $a2 ? _ed_addr($a2, \@lines, $from) : $from;
            die "line $from is after line $to\n" if $from > $to;
            die "no line $to, the file has ".scalar(@lines)." lines\n" if $to > @lines;
            die "no line 0\n" if $from < 1 and $op ne 'a';
            if($op =~ m/[aic]/){
                die "text follows on the next lines, not after the command\n" if $rest =~ m/\S/;
                my @t;
                my $closed = 0;
                while(@cmds){
                    my $l = shift @cmds;
                    $closed = 1, last if $l eq '.';
                    push @t, $l;
                }
                die "the text is not closed by a line with only a dot\n" unless $closed;
                splice(@lines, $from, 0, @t)                    if $op eq 'a';
                splice(@lines, $from - 1, 0, @t)                if $op eq 'i';
                splice(@lines, $from - 1, $to - $from + 1, @t)  if $op eq 'c';
            } elsif($op eq 'd'){
                die "nothing may follow d\n" if $rest =~ m/\S/;
                splice(@lines, $from - 1, $to - $from + 1);
            } else {
                my $d = quotemeta(substr($rest, 0, 1));
                my ($re, $repl, $flags) = $rest =~ m/^$d((?:[^\\]|\\.)*?)$d((?:[^\\]|\\.)*?)(?:$d([gi]*))?\s*$/s
                    or die "use s/regex/replacement/\n";
                my $rx = eval {($flags // '') =~ m/i/ ? qr/$re/i : qr/$re/}
                    or die "bad regex /$re/\n";
                $repl =~ s/\\($d)/$1/g;
                my $sub = sub {
                    my @g = map {substr($_[0], $-[$_], $+[$_] - $-[$_])} grep {defined $-[$_]} 0 .. $#-;
                    # \1 or $1: group, &: the match, \& and \\: literal
                    return $repl =~ s{\\([\\&])|\\(\d)|\$(\d)|(&)}{
                        defined $1 ? $1 : defined $4 ? $g[0] : ($g[$2 // $3] // '')
                    }ger;
                };
                my $hits = 0;
                foreach my $l (@lines[$from - 1 .. $to - 1]){
                    $hits += ($flags // '') =~ m/g/
                        ? ($l =~ s/$rx/$sub->($l)/ge)
                        : ($l =~ s/$rx/$sub->($l)/e);
                }
                die "no match for /$re/ in line".($from == $to ? " $from" : "s $from-$to")."\n" unless $hits;
            }
            1;
        } or die "command $n ($c): $@";
    }
    die "no commands\n" unless $n;
    return join("\n", @lines).(($eol and @lines) ? "\n" : "");
}

sub edit_b3e1 {
    my ($t_args) = @_;
    my $file = _path($t_args->[0]);
    my $old  = _slurp($file);
    my $new  = ed_apply($old, $t_args->[1]);
    return "[OK] no change in $file" if $new eq $old;
    _spew($file, $new, 'edit');
    return "[OK] edited $file: ".($old =~ tr/\n//)." -> ".($new =~ tr/\n//)." lines";
}

# the workspace's own directory (the project, or a bound agent's checkout): a tool never removes or moves it
sub _is_workspace_root {
    my ($path) = @_;
    my $root = $ai::WORKSPACE;
    return 0 unless defined $root and length $root;
    my ($p, $r) = (Cwd::abs_path($path), Cwd::abs_path($root));
    return defined $p && defined $r && $p eq $r ? 1 : 0;
}

sub delete_5d2a {
    my ($t_args) = @_;
    my $path = _path($t_args->[0], nofollow => 1);
    die "no path\n" unless length($path);
    die "the workspace's own directory is not deleted: $path\n" if _is_workspace_root($path);
    if(-d $path and !-l $path){
        rmdir($path)
            or die "cannot remove directory $path: $!\n";
        _journal(op => 'rmdir', tool => 'delete', path => $path);
        return "[OK] removed directory $path";
    }
    die "no such file: $path\n" unless -e $path or -l $path;
    _journal(op => 'delete', tool => 'delete', path => $path, old => ((-f $path and !-l $path) ? _slurp($path) : undef));
    unlink($path)
        or die "cannot delete $path: $!\n";
    return "[OK] deleted $path";
}

sub move_c7f0 {
    my ($t_args) = @_;
    my $from = _path($t_args->[0], nofollow => 1);
    my $to   = _path($t_args->[1]);
    die "need two paths\n" unless length($from) and length($to);
    die "the workspace's own directory is not moved: $from\n" if _is_workspace_root($from);
    die "no such file: $from\n" unless -e $from or -l $from;
    $to = _path("$to/".($from =~ s{.*/}{}r), nofollow => 1) if -d $to;
    die "$to exists already\n" if -e $to or -l $to;
    if(!rename($from, $to)){
        # another filesystem
        utils::load_cpan("File::Copy");
        File::Copy::move($from, $to)
            or die "cannot move $from to $to: $!\n";
    }
    _journal(op => 'move', tool => 'move', path => $from, to => $to);
    return "[OK] moved $from to $to";
}

sub mkdir_2e9b {
    my ($t_args) = @_;
    my $path = _path($t_args->[0]);
    die "no path\n" unless length($path);
    return "[OK] $path exists already" if -d $path;
    utils::load_cpan("File::Path");
    my @created = File::Path::make_path($path, {error => \my $err});
    utils::load_cpan("File::Spec");
    _journal(op => 'mkdir', tool => 'mkdir', path => $path, created => [map {File::Spec->rel2abs($_)} @created]) if @created;
    die "cannot create $path: ".join(", ", map {values %$_} @$err)."\n" if @$err;
    return "[OK] created $path";
}

sub list_a41d {
    my ($t_args) = @_;
    my $path = _path($t_args->[0], default => '.');
    $path = '.' unless length($path);
    opendir(my $dh, $path)
        or die "cannot list $path: $!\n";
    my @names = sort grep {$_ ne '.' and $_ ne '..'} readdir($dh);
    closedir($dh);
    return join('', map {
        my $f = "$path/$_";
        my $type = -l $f ? 'l' : -d _ ? 'd' : 'f';
        sprintf("%s %10s %s%s\n", $type, $type eq 'd' ? '-' : (lstat($f))[7] // '?', $_, $type eq 'd' ? '/' : '');
    } @names);
}

# walk_tree: a directory tree with opendir/readdir (no File::Find, no glob).
# $filter->($shown, $name, $is_dir, $is_link) decides which entries are
# results; $shown is the path as joined from $label, the start as it was given.
# $prune->($shown, $name) true means: do not go into that directory. Symbolic
# links are listed but never followed, so the walk stays where the start is.
# Entries are sorted within each directory. Options: depth (levels below the
# start, default unlimited), max (results, default 1000). Returns the results,
# whether more matched than max, and the number of directories not readable.
sub walk_tree {
    my ($start, $label, %o) = @_;
    my $filter = $o{filter} // sub {1};
    my $prune  = $o{prune}  // sub {0};
    my $max    = $o{max}    // 1000;
    my ($found, $more, $unreadable) = ([], 0, 0);
    my $visit;
    $visit = sub {
        my ($dir, $shown_dir, $level) = @_;
        opendir(my $dh, $dir) or do {$unreadable++; return};
        my @names = sort grep {$_ ne '.' and $_ ne '..'} readdir($dh);
        closedir($dh);
        foreach my $name (@names){
            my $path   = "$dir/$name";
            my $shown  = "$shown_dir/$name";
            my $link   = -l $path ? 1 : 0;
            my $is_dir = (!$link and -d $path) ? 1 : 0;
            if($filter->($shown, $name, $is_dir, $link)){
                if(@$found >= $max){
                    $more = 1;
                    return;
                }
                push @$found, $shown;
            }
            next unless $is_dir;
            next if defined $o{depth} and $level >= $o{depth};
            next if $prune->($shown, $name);
            $visit->($path, $shown, $level + 1);
            return if $more;
        }
    };
    $visit->($start, $label, 1);
    undef $visit; # the closure refers to itself
    return ($found, $more, $unreadable);
}

# find: the entries under a directory whose name matches a regex
sub find_f1e0 {
    my ($t_args) = @_;
    my $path = _path($t_args->[0], default => '.');
    $path = '.' unless length($path);
    die "not a directory: $path\n" unless -d $path;
    my $name = utils::trim($t_args->[1] // '');
    my $re;
    if(length $name){
        $re = eval {qr/$name/};
        die "bad name pattern '$name'\n" unless $re;
    }
    my ($found, $more, $unreadable) = walk_tree($path, $path,
        filter => sub {!$re or $_[1] =~ $re});
    my $out = join('', map {"$_\n"} @$found);
    $out .= "more matches than 1000: use a narrower name or a deeper path\n" if $more;
    $out .= "$unreadable director".($unreadable == 1 ? 'y' : 'ies')." could not be read\n" if $unreadable;
    return length($out) ? $out : "no matches\n";
}

# grep: a forked child exec()s grep, no shell involved
sub grep_6629 {
    my ($t_args) = @_;
    my $pattern = $t_args->[1];
    die "not enough properties\n" unless length($t_args->[0] // '') and length($pattern // "");
    my $path = _path($t_args->[0]);
    return _run(sub {
        exec {'grep'} 'grep', '-rn', '-e', $pattern, '--', $path
            or die "cannot exec grep: $!\n";
    }, exit_ok => [1]); # 1: no match
}


BEGIN {
package colors;

our $red_color     = "\033[0;31m";
our $green_color   = "\033[0;32m";
our $yellow_color1 = "\033[0;33m";
our $think_color  = "\033[38;5;136m"; # thinking: a darker gold than the yellow of the tool lines
our $blue_color1   = "\033[0;34m";
our $blue_color2   = "\033[38;5;25;1m";
our $blue_color3   = "\033[38;5;13;1m";
our $magenta_color = "\033[0;35m";
our $cyan_color    = "\033[0;36m";
our $white_color   = "\033[0;37m";
our $reset_color   = "\033[0m";
}

1;
