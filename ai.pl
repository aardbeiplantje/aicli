#!/usr/bin/perl
#
#  ↓ root user (possibly)

use strict; use warnings;

use FindBin;
use lib $FindBin::Bin;

# clear $0 asap: clears envp
my $orig_dollar0;
BEGIN {
    $orig_dollar0 = $0;
    my $bd = $ENV{BDIR}    // "session";
    $bd =~ s/^.*\///g;
    $bd =~ s/[^a-zA-Z0-9_-]/_/g;
    my $ln = $ENV{LOGNAME} // "nobody";
    $ln =~ s/[^a-zA-Z0-9_-]/_/g;
    $0 = "aicli:$ln:$bd";
}

# don't leak ENV to other forks, clear $0 asap: clears envp
%::ORIG_ENV = %ENV;
%ENV = ();

# Command-line options
$::DEBUG = $::ORIG_ENV{DEBUG} || 0;
{
    no warnings 'once';
    require Getopt::Long;
    my ($help, $man, $continue, $new, $ui, $ui_bind, $tls_cert, $tls_key, $agent, $broker, $agent_name, $work, $token, $pin, $enroll, $tags, $tools_file, $tunnel_host, $chat, $no_chat, $machine_file, $machine, $project);
    my $ok = Getopt::Long::GetOptions(
        'help|h|?'    => \$help,
        'man'         => \$man,
        'debug'      => \$::DEBUG,
        'continue|c' => \$continue,
        'new'        => \$new,
        'prompt|p=s' => \$::PROMPT,
        'ui:s'       => \$ui,
        'ui-bind=s'  => \$ui_bind,
        'tls-cert=s' => \$tls_cert,
        'tls-key=s'  => \$tls_key,
        'agent'      => \$agent,
        'tunnel-host' => \$tunnel_host,
        'chat'       => \$chat,      # accepted: the chats of an agent are on by default (see --no-chat)
        'no-chat'    => \$no_chat,
        'broker=s'   => \$broker,
        'name=s'     => \$agent_name,
        'work=s'     => \$work,
        'token=s'    => \$token,
        'pin=s'      => \$pin,
        'tools=s'    => \$tools_file,
        'enroll=s'   => \$enroll,
        'tags=s'     => \$tags,
        'machine-file=s' => \$machine_file,   # the machine's credentials (one enrollment per machine, see remote_agent.pm)
        'machine=s'  => \$machine,
        'project=s'  => \$project,           # the agent's bound project (its checkout), for --agent
    );
    if(defined $ui){
        $::UI = length($ui) ? $ui : 8080;
        $::UI_BIND = $ui_bind // '127.0.0.1';
        $::UI_TLS = [$tls_cert, $tls_key] if defined $tls_cert;
    } elsif(defined $tls_cert or defined $tls_key){
        die "--tls-cert and --tls-key are for the web interface: they need --ui\n";
    }
    if(!$ok or $help or $man){
        # usage (-h, -help) or the whole manual (-man) from the POD of this file;
        # a wrong option gets the usage on stderr and exit 2
        local $0 = $orig_dollar0;
        require Pod::Usage;
        my $input = "$FindBin::Bin/ai.pl";
        if($man){
            # the manual through the pager, when there is a terminal
            my $pager;
            if(-t STDOUT and length(my $p = $::ORIG_ENV{PAGER} // 'less')){
                open($pager, '|-', $p) or undef $pager;
            }
            Pod::Usage::pod2usage(-input => $input, -verbose => 2, -noperldoc => 1, -exitval => 'NOEXIT',
                -output => ($pager // \*STDOUT));
            close($pager) if $pager;
            exit 0;
        }
        Pod::Usage::pod2usage(-input => $input, -verbose => 1, -exitval => 'NOEXIT',
            -output => ($ok ? \*STDOUT : \*STDERR));
        exit($ok ? 0 : 2);
    }
    if (defined $machine_file) {
        # the machine's file: an enrollment of the machine (once) and of this directory's agent (the machine
        # token makes it); the second half is in machine_setup below, after the privileges are dropped
        die "--machine-file is a mode of its own: not with --ui, -p, -c or --new\n"
            if defined $ui or defined $::PROMPT or $continue or $new;
        $::MACHINE_FILE = {file => $machine_file, enroll => $enroll, broker => $broker, name => $agent_name,
            tags => $tags, machine => $machine, pin => $pin};
        die "--machine-file: a file name is needed\n" unless length($machine_file);
    } elsif (defined $machine) {
        die "--machine is for --machine-file\n";
    }
    if($enroll and !defined $machine_file){
        # enroll this machine as an agent: the broker gives the agent its token, kept in agent.json.
        # With --agent too the agent then runs at once (one command, enrollment and run); without
        # it the run ends after the enrollment. Later starts need only --agent (the token is read).
        die "--enroll is a mode of its own: not with --ui, -p, -c or --new\n"
            if defined $ui or defined $::PROMPT or $continue or $new;
        # the name defaults to a UUID; the tags are what the agent is for (a job's tags match them)
        die "--enroll needs --broker URL (the enrollment token is its value)\n"
            unless length($broker // '');
        die "--enroll needs --tags LIST (what the agent is for: a job's tags must all be among them)\n"
            unless length($tags // '');
        $::ENROLL = {url => $broker, name => (length($agent_name // '') ? $agent_name : undef),
            tags => [split /,/, $tags], token => $enroll, pin => $pin};
    } elsif(defined $tags and !defined $machine_file) {
        die "--tags is for --enroll\n";
    }
    if($agent){
        # a remote agent: the jobs of a broker, no chat (see remote_agent.pm). The broker, the name
        # and the token come from the options or from the file of the enrollment (agent.json)
        die "--agent is a mode of its own: not with --ui, -p, -c or --new\n"
            if defined $ui or defined $::PROMPT or $continue or $new;
        # the typed tools (remote_tools.pm): a JSON list in a file, read here
        my $tools = [];
        if (defined $tools_file) {
            open(my $tfh, '<', $tools_file) or die "--tools: cannot read $tools_file: $!\n";
            my $text = do { local $/; <$tfh> };
            close($tfh);
            require JSON::XS;
            $tools = eval { JSON::XS->new->utf8->decode($text) };
            die "--tools: $tools_file is a JSON list of tools ($@)\n" unless ref($tools) eq 'ARRAY';
        }
        die "--chat needs --agent (the chat of a device is an agent's)\n" if $chat and !$agent;
        die "--no-chat is for --agent (the chats of a device are an agent's)\n" if $no_chat and !$agent;
        # the chats of the agent's account run here unless --no-chat (--chat is what it was before: the same)
        $::AGENT = {url => $broker, name => $agent_name, work => $work,
            token => $token // $::ORIG_ENV{AI_AGENT_TOKEN}, pin => $pin, tools => $tools, chat => ($no_chat ? 0 : 1),
            project => (length($project // '') ? $project : length($::ORIG_ENV{AI_AGENT_PROJECT} // '') ? $::ORIG_ENV{AI_AGENT_PROJECT} : undef)};
    } elsif(defined $project) {
        die "--project is for --agent (the agent's bound project)\n";
    } elsif(defined $broker or defined $agent_name or defined $work or defined $token or defined $pin
            or defined $tools_file) {
        die "--broker, --name, --work, --token, --pin and --tools are for --agent, --tunnel-host or --enroll\n"
            unless $enroll or $tunnel_host or defined $machine_file;
    }
    if($tunnel_host){
        # a tunnel host: the provider of the chat (its endpoint and key) for the model requests of the
        # agents of its account; the same broker, name and token as an agent (remote_tunnel.pm)
        die "--tunnel-host is a mode of its own: not with --ui, -p, -c, --new, --agent or --enroll\n"
            if defined $ui or defined $::PROMPT or $continue or $new or $agent or $enroll;
        $::TUNNEL_HOST = {url => $broker, name => $agent_name, token => $token // $::ORIG_ENV{AI_AGENT_TOKEN}, pin => $pin};
    }
    die "--new and -c do not go together\n" if $new and $continue;
    die "--new is for the web interface: it needs --ui\n" if $new and !defined $ui;
    # the web interface goes on where the directory left off, unless --new
    $::ORIG_ENV{AI_CONTINUE} = 1 if $continue or (defined $ui and !$new);
}

# init/setup
my $BASE_DIR = $::ORIG_ENV{AI_DIR} // (glob('~/.aicli'))[0];
if ($::AGENT) {
    # the agent's work directory: --work, else AI_AGENT_WORK (the container's /work), else AI_DIR/work
    $::AGENT->{work_given} = (length($::AGENT->{work} // '') or length($::ORIG_ENV{AI_AGENT_WORK} // '')) ? 1 : 0;
    $::AGENT->{work} = length($::AGENT->{work} // '') ? $::AGENT->{work}
        : length($::ORIG_ENV{AI_AGENT_WORK} // '') ? $::ORIG_ENV{AI_AGENT_WORK}
        : "$BASE_DIR/work";
    die "--project needs its directory: --work, or AI_AGENT_WORK (the bound project's checkout)\n"
        if defined $::AGENT->{project} and !$::AGENT->{work_given};
}
# several levels deep are made too (checked: remote_agent::make_dir dies with the reason)
if (!-d "$BASE_DIR") {
    require remote_agent;
    remote_agent::make_dir($BASE_DIR);
}
if($< == 0){
    # we are root (docker): become the user the environment names, see
    # utils::privilege_plan: AI_UID/UID, AI_GID/GID, AI_GROUPS
    require utils;
    my $plan = utils::privilege_plan(\%::ORIG_ENV, [split m/ /, $)]);
    my ($UID, $GID) = @{$plan}{qw(uid gid)};

    # chown the dirs properly. The base dir is ours, all of it changes hands
    # when it belonged to someone else (a volume from an earlier run as
    # another user); of the home directory only the directory itself.
    my @owner = (stat($BASE_DIR))[4, 5];
    chown($UID, $GID, $BASE_DIR)
        or die "Error chown to $UID:$GID for $BASE_DIR: $!\n";
    utils::chown_tree($BASE_DIR, $UID, $GID)
        if $owner[0] != $UID or $owner[1] != $GID;
    if(length($::ORIG_ENV{HOME} // '') and -d $::ORIG_ENV{HOME}){
        chown($UID, $GID, $::ORIG_ENV{HOME})
            or die "Error chown to $UID:$GID for $::ORIG_ENV{HOME}: $!\n";
    }

    # now drop privileges
    local $! = 0;
    # drop to GID, and to the supplementary groups: always a list, or root's
    # own groups would stay
    $) = join(' ', $GID, (@{$plan->{groups}} ? @{$plan->{groups}} : $GID));
    die "[ERROR] setting EGID to $GID: $!\n"
        if $!;
    $( = $GID;
    die "[ERROR] setting RGID to $GID: $!\n"
        if $!;
    # drop to UID
    $> = $UID;
    die "[ERROR] setting EUID to $UID: $!\n"
        if $!;
    $< = $UID;
    die "[ERROR] setting RUID to $UID: $!\n"
        if $!;
    die "[ERROR] still not $UID:$GID after dropping privileges\n"
        unless $< == $UID and $> == $UID and $( + 0 == $GID and $) + 0 == $GID;
}

# Final safety check: ensure we're not running as root
die "[ERROR] running as root EUID/RUID is not allowed\n"
    if $< == 0 or $> == 0;
die "[ERROR] running as root EGID/RGID is not allowed\n"
    if $( == 0 or $) == 0;

#  ↑ root user (possibly)
#--------------------------------------------------------
#  ↓ user 1000 (node)

# Main execution
require ai;

# the key is not readable through /proc by the tools' processes (see sandbox::not_dumpable)
sandbox::not_dumpable();
if (defined $::MACHINE_FILE) {
    # the machine's enrollment: its file (made once, before the token is used), then the agent of this
    # directory with the machine's token (the enrollment below, or the agent.json of an earlier start)
    require remote_agent;
    my $r = eval { machine_setup(); 1 };
    unless ($r) {
        print STDERR $@;
        exit 1;
    }
}
if($::AGENT){
    # the work directory is made and checked before anything else (an enrollment consumes its token)
    require remote_agent;
    my $ok = eval { remote_agent::check_work_dir($::AGENT->{work}); 1 };
    unless ($ok) {
        print STDERR $@;
        exit 1;
    }
}
# The machine's half of an enrollment (--machine-file, see remote_agent.pm): the machine's file is kept (once,
# its directory checked before the enrollment token is used), then this directory's agent is enrolled with
# the machine's token, unless agent.json of an earlier start has one. Sets $::ENROLL for the agent step below.
sub machine_setup {
    my $mf = $::MACHINE_FILE;
    my $file = $mf->{file};
    my $saved = remote_agent::load_machine_file($file);
    my $url = $mf->{broker};
    my $pin = $mf->{pin};
    my $tags = defined $mf->{tags} ? [split /,/, $mf->{tags}] : undef;
    my $agent_saved = -e "$BASE_DIR/agent.json";
    if ($saved) {
        if (defined $url) {
            (my $want = $url) =~ s{/+\z}{};
            (my $had = $saved->{url}) =~ s{/+\z}{};
            die "the machine file $file is enrolled at $had, not at $want\n" unless $want eq $had;
        }
        print "reusing the machine file $file (machine $saved->{machine})".($mf->{enroll} ? ": the enrollment token is used only when this machine was revoked\n" : "\n");
    } else {
        die "machine file $file does not exist: enroll the machine first: --enroll TOKEN --broker URL --machine-file $file\n"
            unless $mf->{enroll};
        die "--enroll needs --broker URL (the machine file has no broker yet)\n" unless length($url // '');
    }
    die "--tags LIST is needed: what the agent of this directory is for (a job's tags must all be among them)\n"
        if !$agent_saved and !$tags;
    my $new = sub { # a new enrollment of the machine: the token is used and the file is written (over a revoked one)
        # the directory of the file is made and checked before the token is used
        my ($dir) = $file =~ m{\A(.*)/[^/]*\z};
        remote_agent::make_dir($dir) if defined $dir and length $dir;
        remote_agent::check_credentials_dir($file);
        my $at = $url // $saved->{url};
        my $machine = $mf->{machine} // remote_agent::default_machine_name();
        my $m = remote_agent::enroll_machine(url => $at, token => $mf->{enroll}, machine => $machine, pin => $pin);
        remote_agent::save_machine_file($file, url => $at, machine => $m->{machine}, token => $m->{token});
        print "enrolled machine $m->{machine} at $at; its file is $file (mode 0600, its token is not printed)\n";
        return remote_agent::load_machine_file($file);
    };
    my $reused = $saved ? 1 : 0;
    $saved //= $new->();
    $::ENROLL = {url => $saved->{url}, name => (length($mf->{name} // '') ? $mf->{name} : undef), tags => $tags // [],
        token => $saved->{token}, pin => $pin, machine => 1,
        # a reused file whose machine was revoked, and a token to enroll it again with: the machine's new token
        renew => ($reused && length($mf->{enroll} // '') ? sub { return $new->()->{token} } : undef)};
    return;
}

if($::ENROLL){
    # the enrollment: the user's token, the agent's name and tags; the agent's own token is kept
    # in agent.json, and this run ends
    require remote_agent;
    my $e = $::ENROLL;
    my $have = remote_agent::load_credentials("$BASE_DIR/agent.json");
    if ($e->{machine} and $have) {
        # with a machine file a new agent costs no enrollment token: another name or broker, or a token that was
        # revoked, is a new enrollment of this directory
        my ($hu, $eu) = map {(my $u = $_ // '') =~ s{/+\z}{}; $u} $have->{url}, $e->{url};
        my $why = $hu ne $eu ? "it was enrolled at $hu"
            : (length($e->{name} // '') and $e->{name} ne ($have->{name} // '')) ? "its name is now $e->{name}"
            : (length($have->{token} // '') and !(remote_agent::token_ok(url => $hu, token => $have->{token}, pin => $e->{pin}) // 1)) ? "it was revoked"
            : undef;
        if (defined $why) {
            print "the agent ".($have->{name} // '')." of this directory is enrolled again: $why\n";
            $e->{name} //= $have->{name};
            $have = undef;
        }
    }
    if ($have and length($have->{token} // '')) {
        # this machine has its agent already (agent.json, in the volume): it is reused, not enrolled
        # again, so a run with --enroll after the first one does not make another agent
        (my $url = $e->{url}) =~ s{/+\z}{};
        (my $had = $have->{url} // '') =~ s{/+\z}{};
        if (length($e->{name} // '') and $e->{name} ne ($have->{name} // '')) {
            print STDERR "this machine's agent is $have->{name} (in $BASE_DIR/agent.json), not $e->{name}\n";
            exit 1;
        }
        if ($url ne $had) {
            print STDERR "this machine's agent is enrolled at $had, not at $url\n";
            exit 1;
        }
        print "reusing $have->{name} (enrolled at $had; its token is in $BASE_DIR/agent.json)\n";
        exit 0 unless $::AGENT;   # with --agent the agent runs now, with the token it has
    } else {
        $e->{name} //= remote_agent::new_name();
        # the credentials must be kept before the broker is asked: it consumes the token
        my $kept = eval { remote_agent::check_credentials_dir("$BASE_DIR/agent.json"); 1 };
        unless ($kept) {
            print STDERR $@;
            exit 1;
        }
        my $ask = sub { remote_agent::enroll(url => $e->{url}, token => $e->{token}, name => $e->{name}, tags => $e->{tags}, pin => $e->{pin}, machine => $e->{machine}) };
        my $r = eval { $ask->() };
        if (!$r and $e->{renew} and ($@ // '') =~ m/machine's enrollment was revoked/) {
            print "this machine's enrollment was revoked: it is enrolled again with the token given\n";
            $r = eval { $e->{token} = $e->{renew}->(); $ask->() };
        }
        if (!$r) {
            my $why = ($@ // 'unknown error') =~ s/\s+\z//r;
            print STDERR "$why\n";
            exit 1;
        }
        remote_agent::save_credentials("$BASE_DIR/agent.json", url => $e->{url}, name => $r->{name}, token => $r->{token});
        print "enrolled $r->{name} (tags: ".join(', ', @{$r->{tags}}).") at $e->{url}; its token is in $BASE_DIR/agent.json\n";
        exit 0 unless $::AGENT;   # with --agent the agent runs now, with the token just saved
    }
}
if($::AGENT){
    # a remote agent: it asks the broker for jobs and runs them, until ctrl-C or TERM
    require remote_agent;
    # the restart level (AI_AGENT_RESTART: 1 detached, 2 in agent.sh's loop, which also updates) and the automatic
    # update (AI_AGENT_AUTO_UPDATE=0 turns it off); the agent's state directory keeps restart.last
    my $level = $::ORIG_ENV{AI_AGENT_RESTART} // '';
    $remote_agent::RESTART_LEVEL = $level =~ m/\A[12]\z/ ? 0 + $level : 0;
    $remote_agent::AUTO_UPDATE = (($::ORIG_ENV{AI_AGENT_AUTO_UPDATE} // '') eq '0') ? 0 : 1;
    { no warnings 'once'; $remote_agent::STATE_DIR = $BASE_DIR; }
    # the broker, name and token: the options, else the enrollment's file
    my $saved = remote_agent::load_credentials("$BASE_DIR/agent.json") // {};
    my $url   = $::AGENT->{url}   // $saved->{url};
    my $name  = $::AGENT->{name}  // $saved->{name};
    my $token = $::AGENT->{token} // $saved->{token};
    die "--agent needs a broker (--broker URL, or an enrollment: --enroll)\n" unless length($url // '');
    die "--agent needs a name (--name, or an enrollment)\n" unless length($name // '');
    die "--agent needs its token (an enrollment, --token or AI_AGENT_TOKEN)\n" unless length($token // '');
    # restart: announced only with the chat's control mailbox (a --no-chat agent has none, so it announces 0)
    my $agent = remote_agent->new(url => $url, name => $name,
        work => $::AGENT->{work}, token => $token,
        pin => $::AGENT->{pin}, tools => $::AGENT->{tools},
        restart => ($::AGENT->{chat} ? $remote_agent::RESTART_LEVEL : 0), auto_update => $remote_agent::AUTO_UPDATE,
        project => $::AGENT->{project}, work_given => $::AGENT->{work_given}, fallback => "$BASE_DIR/work");
    my $chat_home;
    if ($::AGENT->{chat}) {
        # the chat of this device: its model is the tunnel's (the host of the account has the key), and
        # each session is a worker in its project (remote_chat.pm); the page's chats reach it through the broker
        $::ORIG_ENV{AI_LOCAL_SERVER} = 'tunnel:';
        ai::chat_setup($BASE_DIR);
        ai::setup_commands();
        require remote_tunnel;
        require remote_chat;
        remote_tunnel::client->new(url => $url, token => $token, pin => $::AGENT->{pin})->install;
        $chat_home = remote_chat->new(url => $url, name => $name, token => $token, pin => $::AGENT->{pin},
            work => $::AGENT->{work}, bound => $::AGENT->{project}, fallback => "$BASE_DIR/work");
    }
    local $SIG{INT}  = sub { $::LOOP = 0 };
    local $SIG{TERM} = sub { $::LOOP = 0 };
    $::LOOP = 1;
    log::audit("remote agent $name: ai.pl version ".utils::version());
    log::audit("remote agent $name: work directory ".$agent->{work});
    log::audit("remote agent $name: project $::AGENT->{project} is the directory $agent->{work}") if defined $::AGENT->{project};
    # the start says whether the account's chats run here (the audit lines show on the terminal of a plain run)
    log::audit($chat_home ? "remote agent $name: chats on (the sessions of the account's projects run here)"
        : "remote agent $name: chats off (--no-chat)");
    $agent->start();
    $chat_home->start() if $chat_home;
    loop::run(sub { !$::LOOP });
    # 75: the agent asked for a restart, 76 for an update (agent.sh starts it again); 0 otherwise
    { no warnings 'once'; exit $remote_agent::EXIT; }
}
ai::chat_setup($BASE_DIR);
if($::TUNNEL_HOST){
    # a tunnel host: it takes the model requests of its account's agents and makes them to the chat's
    # provider, with the chat's key; it runs no chat of its own (see remote_tunnel.pm)
    require remote_agent;
    require remote_tunnel;
    my $saved = remote_agent::load_credentials("$BASE_DIR/agent.json") // {};
    my $url   = $::TUNNEL_HOST->{url}   // $saved->{url};
    my $token = $::TUNNEL_HOST->{token} // $saved->{token};
    die "--tunnel-host needs a broker (--broker URL, or an enrollment: --enroll)\n" unless length($url // '');
    die "--tunnel-host needs its token (an enrollment, --token or AI_AGENT_TOKEN)\n" unless length($token // '');
    die "--tunnel-host needs a provider: the chat's endpoint (AI_LOCAL_SERVER, or an AI_API_KEY)\n"
        unless length($ai::MAIN_ENDPOINT // '');
    my $host = remote_tunnel::host->new(url => $url, token => $token, pin => $::TUNNEL_HOST->{pin},
        endpoint => $ai::MAIN_ENDPOINT, key => do { no warnings 'once'; $ai::MAIN_KEY } // '');
    local $SIG{INT}  = sub { $::LOOP = 0 };
    local $SIG{TERM} = sub { $::LOOP = 0 };
    $::LOOP = 1;
    $host->start();
    loop::run(sub { !$::LOOP });
    exit 0;
}
ai::setup_commands();
if(defined $::UI){
    # the web interface, headless: the chat reads what comes in over HTTP
    die "--ui and -p do not go together\n" if defined $::PROMPT;
    require ui;
    ui::start(port => $::UI, bind => $::UI_BIND, (defined $::UI_TLS ? (tls_cert => $::UI_TLS->[0], tls_key => $::UI_TLS->[1]) : ()), token => (length($::ORIG_ENV{AI_UI_TOKEN} // "") ? $::ORIG_ENV{AI_UI_TOKEN} : undef));
    # the master runs no chat itself: each session has its worker (worker.pm).
    # ctrl-C or TERM ends the interface, and with it the workers
    local $SIG{INT}  = sub { $::LOOP = 0 };
    local $SIG{TERM} = sub { $::LOOP = 0 };
    $::LOOP = 1;
    loop::run(sub { !$::LOOP });
    ai::cleanup_chat();
    ui::stop();
    exit 0;
}
if(defined $::PROMPT){
    # one request and out: -p "text", or -p - for all of stdin
    $::PROMPT = do {local $/; <STDIN>} if $::PROMPT eq '-';
    my $rc = ai::one_shot($::PROMPT);
    ai::cleanup_chat();
    exit $rc;
}
ai::chat_loop();
ai::cleanup_chat();

__END__

=head1 NAME

ai.pl - AI chat and coding agent for the command line

=head1 SYNOPSIS

ai.pl [options]

 Options:
   -h, -help        brief help message
   -man             the whole manual
   -debug           enable debug mode
   -c, -continue    continue the session last used in this directory
   -new             with --ui: a new session, not the last one of this directory
   -p, -prompt TEXT one request, then exit ("-" reads it from stdin)

 Examples:
   ai.pl -c
   ai.pl -p "why does the build fail?" && echo answered
   AI_API_KEY=csk-... ai.pl
   AI_LOCAL_SERVER=http://localhost:8080 AI_PROMPT_TEMPLATE=coder ai.pl
   echo "what is in this directory?" | AI_SESSION=demo ai.pl

=head1 OPTIONS

=over 8

=item B<-h>, B<-help>

Print a brief help message and exit. A wrong option prints it on stderr and exits 2.

=item B<-man>

The whole manual (this text) and exit: through the pager on a terminal.

=item B<-debug>

Enable debug mode.

=item B<-c>, B<-continue>

Continue the session that was last used in the current directory, instead of
starting a new one. A new session is started when there is none. B<AI_SESSION>
wins when it is set.

=item B<-p> I<text>, B<-prompt> I<text>

Not interactive: send I<text> as one request, let the model work on it (tools
included) and exit. C<-> as I<text> reads the request from stdin, all of it.
The exit code is 0 when the model answered, 1 when the request ended with an
error (also: turn limit, token budget) and 130 when it was interrupted.
Together with B<-c> this continues a session one request at a time.

=item B<--ui> [I<port>]

A web interface instead of the terminal: the chat reads its messages from HTTP
and sends its answer as server-sent events. Port 8080 when none is given. The
page is at C<http://127.0.0.1:8080/?token=...>; the address with the token is
printed on stderr when it starts. Every request needs the token (a cookie set by
that address, or an C<Authorization: Bearer> header). C<AI_UI_TOKEN> in the
environment sets the token. Routes: C</events> (the stream), C<POST /message>,
C<POST /abort>, C</state>, C<GET /file> (a file of the session's project: a
picture or a sound inline, a model (C<glb>, C<stl>) with a button for its 3D view, anything else a download), C<POST /voice> (a WAV
recording, recognized
by C<AI_ASR_FILE_URL> (else C<AI_ASR_URL>) and sent to the chat as soon as it is ready), C<GET /voice/live> (the web mic's
live stream, a WebSocket: its audio in binary messages, C<{"type":"end"}> to end it, the words back as messages), C<POST /session>
(switch to another session by its name, or C<{"new": true}> for a new one).
The session last used in this directory is continued, as with C<-c>, unless
C<--new> or C<AI_SESSION> says otherwise. The page shows the conversation of
the session when it connects and after a switch: what was said, the answers, and
the tool calls with their results. A file a tool wrote (C<write>, C<convert>,
C<generate_image>, C<speech>, C<generate_audio>), a picture or a sound a C<bash> call made or changed, and each
file a tool's result (or a job's) names on a line C<[aicli file] NAME>, is listed under its call (a call can list several): a picture is shown inline,
a sound plays, a model has a button for its 3D view (the view loads on the click), and each has a download.

Each session has a worker process of its own (the same chat, forked by this
one): sessions run their turns at the same time, and the page can switch away
from a session that is busy. A worker that sits idle for C<AI_WORKER_IDLE>
seconds (900 by default) is stopped; it starts again with its next message.
Ctrl-C ends the interface and its workers; the stop button of the page stops a
turn. The directory the interface starts in is the root: the directories
of the accounts under it hold the projects (C<root/account/project>). A session is made in a project, its worker
may only write there (and in the temp directory and its own session), and the
prompt of a new session carries the project's C<AGENTS.md>. Slash commands and
uploads come later.

=item B<--new>

With C<--ui>: start a new session instead of continuing the last one of this
directory. Not with C<-c>.

=item B<--tls-cert> I<file>

With C<--ui>: serve the web interface over HTTPS, with this certificate (PEM,
the chain included). Needs C<--tls-key>. The URLs printed are C<https://>, the
cookie is C<Secure>. The Perl module L<Net::SSLeay> is needed (Debian package
C<libnet-ssleay-perl>); without this option it is not loaded. A self-signed
certificate works, the browser asks once to trust it:

  openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj /CN=localhost \
      -keyout ui-key.pem -out ui-cert.pem

=item B<--tls-key> I<file>

The private key (PEM) of C<--tls-cert>. Read at start, after the privileges
are dropped: the user the chat runs as must be able to read it.

=item B<--ui-bind> I<address>

The address the web interface listens on, C<127.0.0.1> by default. An IPv6
address works too: C<::1> for the loopback, C<::> for any address (in the URL it
is in brackets). Any other address than the loopback reaches the chat (its tools
included) from the network: only with a token that is hard to guess, and with
the network you trust.

=item B<--enroll TOKEN>

Enroll this machine as an agent of the broker (C<--broker>). C<--name> defaults to a random UUID, and C<--tags>
is required: what the agent is for (a job's tags must all be among them). The agent's own token
is kept in F<$AI_DIR/agent.json> (mode 0600). With C<--agent> the agent then runs at once, in the same
run; without it the run ends after the enrollment. The next starts need only C<--agent> (the token is read
from that file, so a container with a volume on C<$AI_DIR> keeps it).

=item B<--machine-file FILE>

The machine's credential: a file with the broker's URL, the machine's name and its token (mode 0600). With
C<--enroll TOKEN --broker URL> and no FILE yet, the machine is enrolled and FILE is written: once per machine.
With FILE, no enrollment token is needed: the agent of this C<AI_DIR> is enrolled with the machine's token
(C<--name>, C<--tags>), or reused when it is enrolled already. The run ends then, unless C<--agent> is given too.
The token is never printed. F<agent.sh> keeps this file on the host, out of the agent's container.

=item B<--machine NAME>

The machine's name at its enrollment (C<--machine-file> with C<--enroll>); the short host name by default.
C<--name> names the agent of this directory.

=item B<--project NAME>

With C<--agent>: the directory given by C<--work> is the checkout of project NAME (its jobs and chats run
in that directory itself). Every other project of the account runs under C<$AI_DIR/work>. Needs C<--work>
or C<AI_AGENT_WORK>. The broker learns the project from the agent (announced at each start), so a chat of
that project uses this agent when it is the only one with that checkout. C<AI_AGENT_PROJECT> is the same.

=item B<--agent>

Run as a remote agent, for the jobs of a broker, instead of the chat. The agent
asks the broker (C<--broker>) for a job, runs its program in its working
directory (C<--work>, else C<AI_AGENT_WORK>, else C<$AI_DIR/work>; one directory per project) and
posts the output and the exit code. The agent's container is its limit: it runs what
the broker sends, in there, and a job goes to it by its tags. It needs C<--name> (the
name the broker knows it by). C<--token> (or C<AI_AGENT_TOKEN>) is the agent's credential, from
its enrollment; it is sent with every request, over HTTPS. C<--pin> (optional) is
C<sha256//BASE64> of the broker's public key: the request fails for another key, on top
of the normal check of the certificate. C<--tools FILE> (optional) is a JSON list of typed tools the
chat of the agent's account may call: a program with fixed arguments and typed
parameters (see README.md, "Typed tools"). No model and no key: only the broker is talked to.

=item B<--no-chat>

With C<--agent>, the agent runs the chats of its account, and that is the default: there is nothing
to enable. C<--no-chat> turns them off (the agent then only runs the jobs of the broker). C<--chat>
is still accepted and means the same as the default. The start line says whether the chats are on.

With C<--agent> the agent also runs the chats of its account. Each session the master of the web
interface opens on the agent (a project of the account, C<account/project>) is a chat in a worker of
its own, on the agent's machine: its files, its bash and its jobs are the agent's. The chat's model
requests go through the broker to a tunnel host of the same account (C<--tunnel-host>), so the agent
holds no key. See remote_chat.pm and README.md, "The tunnel".

=item B<--tunnel-host>

Run as the tunnel host of the broker (C<--broker>, C<--name>, C<--token> as for C<--agent>, or the
enrollment in F<$AI_DIR/agent.json>): the machine with the chat's provider and its key. It takes the model
requests the agents of its account make (a chat that runs on a device, see README.md, "Remote agents"),
makes each one to the chat's own provider (C<AI_LOCAL_SERVER> or the cloud key), and posts the answer back
in pieces as it comes. It runs no chat of its own. Enroll it with the tag C<tunnel>
(C<--enroll TOKEN --broker URL --name NAME --tags tunnel>). See remote_tunnel.pm.

=back

=head1 DESCRIPTION

B<ai.pl> is an interactive chat with an LLM that can act: the model can run
tools (file tools, bash, perl, grep, sub-agents) and gets the results back, in
a loop, until it has an answer. Thinking of the model is shown while it streams in, in
its own color.

One turn works like this: the conversation of the session is sent to the
API, the answer is streamed to the terminal, the tool calls in the answer are
executed, their results are appended to the conversation, and the conversation
is sent again. This repeats until an answer has no tool call (or B<AI_MAX_TURNS>
is reached). Ctrl-C while this is going on stops the turn and returns to the
prompt, ctrl-C or ctrl-D at the prompt leaves the chat. With input from a pipe
SIGINT does the same: it stops the turn and the next line is read; a second
one, or one while nothing runs, ends the program with exit code 130. SIGTERM
stops the turn and ends the program.

Input is read with readline when on a terminal (history, completion of
commands with TAB, shift-enter for multi-line input, an empty line sends it).
When stdin is not a terminal every line is one request.

=head1 TOOLS

The model calls a tool through the API: the request carries the tools (with
their arguments as JSON schemas), and the server returns the calls as
B<tool_calls>. The result goes back as a message of its own, with the id of
the call. This is B<AI_TOOL_CALLS=native>, the default. With B<AI_TOOL_CALLS=text>
the tools are described in the system prompt of the B<coder> template (the
B<default> template has no tools) and the model writes a block in its answer:

  ///BASH_7c48+EO_dfd7
  ls -la
  EO_dfd7
  BASH_7c48

The result is sent back as the next message:

  [BASH_7c48 RESULT_d170
  ...
  RESULT_d170]

or C<[BASH_7c48 ERROR_9a78 ... ERROR_9a78]> on failure. Tool calls inside a
thinking block are ignored. A tool call that cannot be parsed is answered with
an error, so the model can try again.

=over 8

=item B<read>, B<lines>, B<write>

Read a file (B<lines>: with line numbers, all or a range like C<10-40>), write
or overwrite a file.

=item B<replace>

Replace a piece of text in a file. The old text must be in the file exactly
once.

=item B<edit>

Apply an ed script to a file: C<Na>, C<Ni>, C<N,Mc> (followed by text and a
line with only a dot), C<N,Md>, C<N,Ms/regex/replacement/g>. An address is a
line number, C<$> or C</regex/>. As in ed, line numbers are those after the
previous command. Nothing is written when a command fails.

=item B<delete>, B<move>, B<mkdir>, B<list>, B<find>

Delete a file or an empty directory, move/rename (never overwrites), create a
directory with its parents, list a directory.

=item B<find>

The entries under a directory whose name matches a Perl regular expression
(all of them for an empty one), sorted, up to 1000. Walks the tree with
opendir/readdir in the chat process. Symbolic links are listed, never followed.

=item B<grep>

A forked child exec()s C<grep -rn>, without a shell.

=item B<bash>

The script is written to a temp file, a forked child process exec()s bash on it.

=item B<python>

A Python 3 script for numeric work, statistics and 3D meshes (numpy, scipy,
matplotlib and trimesh, in the image). It is written to a temp file, and a forked child
exec()s C<python3 -I> on it in the workspace; matplotlib draws without a screen,
and a plot it saves there is shown on the web page. Only where python3 is on the
PATH.

=item B<perl>

The code is eval()ed in a forked child process. With B<AI_PERL_SAFE> it runs
in a L<Safe> compartment instead, where C<require> is trapped: then the modules
of the image (PDL, Audio::Wav) can not be loaded.

=item B<fetch>

Get a web page or file by its URL (http and https). HTML is turned into text,
links are kept as C<[text](url)>. See B<WEB AND PROXIES>.

=item B<search>

Search the web through a SearXNG instance (B<AI_SEARXNG_URL>), the result is a
list of titles, URLs and snippets. The model is only told about this tool
when the variable is set.

=item B<devel>

List what a development language has installed, with versions, so the model
does not guess a module or package name: C<perl> (every module under @INC),
C<python> (packages), C<lua> (rocks), C<c> (libraries known to pkg-config) and
C<bash> (the common tools on the PATH). An optional filter is a regular
expression for the names. The list is kept for the rest of the process. Only
the profiles are offered; the system prompt does not carry the list.

=item B<job>

The jobs of this chat: with no argument the list; with an id (C<J1>, C<J2>, ...) that job's state and its result;
with C<cancel> the job is stopped. A cancelled HTTP job's transfer is stopped; a 3D model's job is cancelled in the
service. A 3D model's state has its progress (the stage and step). A sub-agent does not have it.

=item B<agent>

Give a task to a sub-agent, see B<SUB-AGENTS>.

=back

The other tools, and what each one needs to be offered (a program on the PATH, a
service's URL, a model the server lists), are in the tool table of F<README.md>:
the clock and the place (B<datetime>, B<location>), the models (B<models>,
B<model>, B<look>, B<ask_medical>, B<translate>), pictures (B<image>,
B<convert>, B<generate_image>, B<image_loras>, B<ocr>, B<qr_encode>,
B<qr_decode>), sound and speech (B<speech>, B<voices>, B<create_voice>,
B<generate_audio>, B<transcribe>), documents (B<read_document>), 3D and
printing (B<generate_3d>, B<openscad>, B<openscad_fit>, the slice tools), B<calc> (a
scientific calculator), B<random_number>, the
sessions of the web page, and the typed tools of remote agents.

A slow tool is a job: the call answers the job's id at once, and the result
comes into the chat by itself when the job is done (see B<job>).

The file tools are plain perl in the chat process, they start no process.
Forked tool processes run in their own session with stdin from /dev/null,
stdout and stderr captured, and a minimal environment: none of the B<AI_*>
variables (so not the API key) are passed on. They are stopped at
B<AI_TOOL_TIMEOUT> and on ctrl-C; the program of a job tool (B<convert>, the
slice tools) at its own limit (B<AI_E<lt>TOOLE<gt>_TIMEOUT>). A tool's result can
name the files it wrote with lines C<[aicli file] NAME>: the web page offers each
one. There is no confirmation before a tool runs: use the docker wrapper
(B<aicli.sh>) as the sandbox.

=head1 DISPLAY AND UNDO

The tool calls in an answer are not shown as the model writes them: every
call is one line, followed by the first lines of its result (B<AI_TOOL_LINES>).
B<write>, B<replace> and B<edit> show what they changed as a diff. The model
always gets the complete result. B<AI_TOOL_DISPLAY=full> shows everything.

Every change of the file tools (also of sub-agents) is noted in the session
with a copy of the old content, B</undo> takes back the last one. Changes made
by B<bash> or B<perl> are not covered.

=head1 SYSTEM PROMPT

The system prompt of a session is the prompt template, the tools (template
C<coder>), the project instructions (F<AGENTS.md> of the working directory,
see B<AI_PROJECT_FILE>) and the user's units, time zone and place (the page's settings,
kept per account). The date is not in it: the C<datetime> tool gives it. It is built
once, when the session starts, and stored with the conversation; B</clear> and
B</prompt> build it again.

The start of a conversation is never rewritten afterwards: each request is the
previous one plus the new messages, byte for byte, so that the prompt (prefix)
cache of the API or of a local server keeps working. Only context management
changes older messages, when the context window is nearly full.

=head1 WEB AND PROXIES

B<fetch> and B<search> are HTTP requests in the event loop of the program,
like the requests to the model: they don't block anything, several can run at
once, they end at B<AI_WEB_TIMEOUT> or on ctrl-C, and a page is cut at
B<AI_WEB_MAX_SIZE>. The API key is never sent with them. B<fetch> with an
B<output> saves a PDF or a text in the workspace instead, up to
B<AI_WEB_SAVE_MAX> bytes.

Each kind of request has its own proxy: B<AI_PROXY> for the LLM API,
B<AI_WEB_PROXY> for B<fetch> (both fall back to B<HTTPS_PROXY> and
B<HTTP_PROXY>), B<AI_SEARXNG_PROXY> for B<search> (no fallback, the instance
is asked directly). A proxy is anything curl takes, e.g.
C<http://host:3128>, C<socks5h://host:1080>, C<http://user:pass@host:3128>.
The value C<none> means no proxy, whatever the environment says. B<NO_PROXY>
is honoured.

The SearXNG instance has to allow the JSON format (settings.yml:
C<search: formats: [html, json]>).

=head1 WORKSPACE

The file tools (B<read>, B<lines>, B<write>, B<replace>, B<edit>, B<delete>,
B<move>, B<mkdir>, B<list>, B<find> and the path of B<grep>) are confined to the
workspace: the directory B<ai.pl> is started in, or B<AI_WORKSPACE>. A path
counts by where it really leads: C<..> and symbolic links are resolved before
the check, a path that ends up outside is refused. B<delete> and B<move> work
on a link itself, not on its target. B<AI_WORKSPACE_ALLOW> adds directories,
B</workspace> changes it while chatting.

=head1 SANDBOX

B<bash>, B<perl> and B<grep> run in a forked process. Before the tool starts,
that process confines itself with Landlock, a feature of the Linux kernel
(5.13 or newer): it and everything it starts can only write in the workspace,
B<AI_WORKSPACE_ALLOW>, the temp directory, a few devices like F</dev/null>,
and the paths of B<AI_SANDBOX_WRITE>. Reading is not limited, unless
B<AI_SANDBOX_READ> is set.

No root is needed and nothing is mounted: this is not a container, the process
sees the whole filesystem and gets "Permission denied" where it may not go. A
confined process cannot gain privileges (no sudo). The network is not
restricted. The chat process itself is never confined. B</workspace> shows
the state.

Without Landlock in the kernel the tools run unconfined (B<AI_SANDBOX=on>
makes that an error).

=head1 SUB-AGENTS

With the B<agent> tool the model hands a self-contained task to a sub-agent:
a second conversation with the model, with the system prompt of the session
and all tools except B<agent>, but nothing of the conversation so far. Its
final answer is the result of the tool call. Several B<agent> calls in one
answer work at the same time, at most B<AI_MAX_AGENTS>. With B<AI_PROVIDER>=flm
there is no B<agent> tool at all (the NPU is kept for voice).

A sub-agent is neither a process nor a thread: its request is one more curl
handle and its tools are forked children in the one select() loop of the
program. What it thinks is not printed. The status line shows what it does, with the
tokens it used, and a line per start and tool call is printed (B<AI_AGENT_VIEW>).
Its conversation is saved in the F<agents/> directory of the session, after every
message, so a stuck agent can be read. It stops after B<AI_AGENT_MAX_TURNS> tool
turns (default 20). An agent keeps its own conversation within the context
window: the output of older tool calls is cut, then its oldest steps are
dropped, the task stays.

=head1 RETRIES, USAGE, CONTEXT

Failed requests are retried with exponential backoff when that can help (rate
limit, overload, server and network errors); a rate limit waits as long as the
API asks for. See B<AI_RETRIES>, B<AI_RETRY_DELAY>, B<AI_RETRY_MAX_WAIT>.

The tokens of every request are counted per session and shown after each
answer (B<AI_SHOW_USAGE>, B</usage>). B<AI_TOKEN_BUDGET> limits what a session
may use.

When the conversation gets close to the context window of the model
(B<AI_CONTEXT_TOKENS>, B<AI_CONTEXT_THRESHOLD>), the output of old tool calls
is cut, and if needed the older messages are replaced by a summary written by
the model (B<AI_CONTEXT_SUMMARY>). Removed messages are kept in F<chat.archive>.
B</compact> does this on demand.

=head1 COMMANDS

A line that starts with C</> is a command, it is never sent to the model.

=over 8

=item B</exit> or B</quit>

Exit the chat.

=item B</help>

Show the list of available commands.

=item B</clear>

Forget the conversation of the session, the system prompt is kept.

=item B</history>

Show the input history.

=item B</debug>, B</nodebug>

Enable or disable debug mode.

=item B</tools>

List the tools the model can call.

=item B</undo> [list]

Take back the last change a file tool made (write, replace, edit, delete,
move, mkdir), C<list> shows the changes that can be undone.

=item B</usage> [reset]

Show the token usage and the context size of the session, and its tool calls: how
many of each tool, how many failed, and the time they took in all and on average.
C<reset> starts counting again.

=item B</retry>

Ask the last request again: its answer and what the tools did for it are taken
out of the conversation first (and kept in F<chat.archive>).

=item B</rewind> [n]

Take the last exchange, or the last n, out of the conversation: what you said
and everything that followed.

=item B</compact>

Summarize the older messages now, to free context.

=item B</voice> [seconds]

Record from the microphone, recognize the speech with the recognizer of B<AI_ASR_FILE_URL> (else B<AI_ASR_URL>)
and send the text as the request. At a terminal, Enter starts the recording; while
it runs the footer shows the words so far, Enter sends now, a pause of
B<AI_VOICE_PAUSE> seconds (1.2) after speech sends it, and Esc cancels the
sentence (nothing is sent). At a terminal, Enter starts the recording and
Enter again stops it (B<AI_VOICE_MAX> seconds at most, 60). With a number of
seconds it records that long; without a terminal, B<AI_VOICE_SECONDS> (5). The
recording is made by B<AI_RECORDER> (pw-record), as a child process, into a
private directory of the temp dir (C</tmp/aicli-E<lt>uidE<gt>>), deleted after it
was recognized. A recording with no sound in it is not sent (the recognizer
makes up a word for silence): "[nothing heard]" is shown instead.

While it is made, the footer shows a level meter and, with a recognizer set, the
words recognized so far: every three seconds of new audio go to the recognizer,
and the words that two passes give the same way are final. The text that is
sent at the stop is the recognition of the whole recording.

=item B</live> FILE.wav

Transcribes a WAV file (16-bit mono, 16 kHz) live. Its audio goes to the live
stream of the speech server (the stream routes beside the transcriptions route of
B<AI_ASR_URL>, rocm-inference with C<--nemotron>) in pieces of 80 ms, one push at a
time, and the footer shows the words as the server makes them: the tentative ones
grey, a replaced word in its place, until they are final. At the end the text is
printed, as B</voice> prints what it heard. A file in another format is refused with
the reason. The CLI's microphone (B</voice>) is not live yet: its recorder writes the
file only when it stops. The web page's mic is live (its words come into the message
box while it records).

=item B</context> [summary]

How full the context is (tokens against the window), the number of archived
messages, the compactions of this session and the thinking setting.
B<summary> shows the last summary the model wrote for the older messages.

=item B</thinking> [on|off|<tokens>|default]

The reasoning of the model for this session: on, off, a token budget, or the
default (B<AI_THINKING>). Without an argument it shows the setting.

=item B</thinking-view> [spin|text|off]

How the thinking of the model is shown, for this run: C<spin> (a spinner in the
status line, the default), C<text> (streamed in its color) or C<off>. Without an
argument it shows the view. See B<AI_THINKING_VIEW>.

=item B</system> <text>

Add a system message to the conversation.

=item B</files> [regex]

Add the files of the current directory that match to the conversation. Files
listed (as globs) in F<.aiignore> are skipped.

=item B</workspace> [dir|none]

Show the workspace, or set it to a directory; C<none> lifts the limit.

=item B</chdir> <dir> or B</cd> <dir>

Change the current working directory.

=item B</ls>

List files in the current directory.

=item B</pwd>

Print the current working directory.

=item B</session>

Manage chat sessions.
  /session                 - List all sessions
  /session list            - List all sessions
  /session create <name>   - Create a new session and switch to it
  /session delete <name>   - Delete a session; when it is the current one,
                             a new, empty session takes its place
  /session reset           - Start the current session over: conversation,
                             archive, token counters, undo journal and agent
                             transcripts are removed, its name, system
                             prompt, model and input history stay
  /session rename <old> <new> - Rename a session
  /session rename <new>    - Rename the current session
  /session prune [days] [yes] - Remove the sessions that were not used for
                             that many days (default 30): they are listed
                             and you are asked, unless "yes" is given

The list shows for every session when it was last used and the first thing
that was said in it. A session ai.pl made up a name for and in which nothing
was said is removed when ai.pl ends.
  /session switch <name>   - Switch to a session
  /session <name>          - Switch to a session (shortcut)

Session names consist of letters, digits, C<.>, C<_> and C<->.

=item B</model>

Manage the model of the current session
  /model              - List the models of the API, the current one marked
  /model <model_name> - Set the model for this session

=item B</prompt>

Manage the system prompt of the current session
  /prompt             - List the prompt templates
  /prompt <name>      - Switch the system prompt, the conversation is kept

=back

=head1 SUPPORTED PROVIDERS

Most providers are used through their OpenAI compatible streaming chat
completions API; Anthropic has its own Messages API, which is spoken directly.

=over 8

=item B<Cerebras>

API key prefix: C<csk->

=item B<OpenRouter>

API key prefix: C<sk-or->. B<OPENROUTER_PROVIDER> restricts the upstream
providers (space separated).

=item B<NVIDIA>

API key prefix: C<nvapi->

=item B<OpenAI>

API key prefix: C<sk-> (the longer prefixes win, so C<sk-or-> is OpenRouter).
The newer models get C<max_completion_tokens>; no C<top_k> or C<min_p>. The
model is needed: set B<AI_MODEL>.

=item B<Anthropic>

API key prefix: C<sk-ant->. Default model C<claude-sonnet-5-5> (B<AI_MODEL>
overrides it). B<AI_TOKENS> is the maximum answer length (default 8192, the
API requires one). Tool calls are written in the text as with every provider;
no extended thinking yet. No raw completion (B<AI_RAW>).

=item B<Lemonade>

Local server, no API key needed. Default URL: C<http://localhost:8000>

=item B<Any local server>

Set B<AI_LOCAL_SERVER> to the URL of an OpenAI compatible server (llama.cpp,
lemonade, ...).

=back

The provider is auto-detected from the API key prefix, or explicitly set via
the B<AI_PROVIDER> environment variable.

=head1 ENVIRONMENT VARIABLES

These can also be set in the config file, a shell fragment with C<AI_...=value>
lines.

=over 8

=item B<AI_DIR>

Base directory for configuration and sessions. Default: F<~/.aicli>

=item B<AI_CONFIG>

Path to the configuration file. Default: F<$AI_DIR/config>

=item B<AI_API_KEY>

API key for accessing the AI API.

=item B<AI_PROVIDER>

The provider to use: cerebras, openrouter, nvidia, openai, anthropic, lemonade. If not specified
it is auto-detected from the API key prefix.

=item B<AI_LOCAL_SERVER>

URL of a local OpenAI compatible server (overrides the provider URL).

=item B<AI_MODEL>

Model name, the default for sessions without a model of their own.

=item B<AI_SESSION>

Name of the session to use. Default: a new C<session-E<lt>uuidE<gt>>.

=item B<AI_SESSION_KEEP_DAYS>

At every start, remove the sessions that were not used for this many days,
conversation or not, without asking. Also the default number of days of
B</session prune>. Default: sessions are kept forever.

=item B<AI_PROMPT_TEMPLATE>

System prompt template for new sessions, a file in F<ai/>: C<default> (plain
chat), C<coder> (with the tools) or C<perl> (a Perl developer who works with the
tools and checks each change with C<perl -c>). Default: C<default>

=item B<AI_PROMPT_TEMPLATE_FILE>

Path to a system prompt file, instead of F<ai/$AI_PROMPT_TEMPLATE>.

=item B<AI_CLEAR>

Start the session with an empty conversation and a fresh system prompt.

=item B<AI_HELPER_TIMEOUT>

The seconds a helper's task may run (7200 by default). A task that runs longer is stopped and fails in the chat that asked for
it; the helper keeps its history. See README.md, "Helpers".

=item B<AI_TOKENS>

Maximum number of tokens for a completion. Default: 100000, 8192 with FastFlowLM
(a model that loops on the NPU would otherwise stream for minutes).

=item B<AI_TEMPERATURE>, B<AI_TOP_P>, B<AI_TOP_K>, B<AI_MIN_P>

Sampling settings. Defaults: 0.6, 0.95, 20, 0.0. With the local server (C<AI_PROVIDER=local>) the ones you do not set are
only fallbacks: the model's own value in its file wins, and a value you set is always sent.

A reply the local server ends as a repetition (the loop guard: finish reason C<length>, C<finish_detail> of type
C<repetition>) is not an error and is not asked again: the conversation keeps one copy of the repeats, a half-written
tool call does not run, and a note says so.

=item B<AI_MARKDOWN>

Draw the markdown of the answer for the terminal: headings, bold, italic,
code, lists, quotes, links and tables. Only when the output is a terminal;
0 keeps the text as the model wrote it, 1 draws it anyway. Default: 1 on a
terminal

=item B<AI_TOOL_CALLS>

C<native> (default): the tools are sent with the request (the API's C<tools>),
and the calls come back as the server parses them (C<tool_calls>). The tool
syntax is not in the system prompt then. C<text>: the tool syntax is in the
system prompt and the calls are written in the answer. Anthropic and B<AI_RAW>
always use the text. Calls written in the text are run in both modes.

=item B<AI_VISION>

Set to 1 to offer the B<image> tool, 0 to never offer it. Unset (the default), the
tool is offered when the server's model list has a model with the capability
C<vision>; with no such model, it is not offered. Only for a model that takes
pictures: a text model refuses the request, and the picture then stays in the
conversation.

=item B<AI_IMAGE>

Set to 1 to offer the B<generate_image> tool (with B<AI_IMAGE_URL>), 0 to never offer
it. Unset (the default), it is offered when the server's model list has a model with
the capability C<image>.

=item B<AI_AUDIO>

Set to 1 to offer the B<generate_audio> tool (with B<AI_AUDIO_URL>), 0 to never offer
it. Unset (the default), it is offered when the server's model list has a model with
the capability C<audio>.

=item B<speech>

Speak a text with the local speech model (Qwen3-TTS, the server's C<--models-dir>
or C<--tts>): the WAV file is written to the output name in the workspace; a file of that name already
there is kept, and the sound goes to the first free name (C<name-2.wav>, ...). Arguments:
the text, the voice (the name of a voice directory of the server), the output
(default C<speech_<voice>.wav>), the language (default english) and the seed. Only
with B<AI_SPEECH_URL> set.

=item B<AI_SPEECH_URL>

The base address of the speech service for the B<speech> tool, as the agent
reaches it (for example C<http://host:8000>, the same host as B<AI_IMAGE_URL>). The
tool is only offered when it is set.

=item B<AI_IMAGE_URL>

The base address of the image service for the B<generate_image> tool, as the
agent reaches it (for example C<http://host:8000>). The tool is only offered when
it is set.

=item B<AI_IMAGE_TIMEOUT>

Seconds to wait for an image (default 3600: the service makes one image at a
time). A qwen-image-1 picture is a job of the service, followed after this many
seconds the service is asked to stop it.

=item B<AI_IMAGE_POLL>

Seconds between the state polls of a qwen-image-1 job (default 5); its PNG is
written when the job is done.

=item B<AI_IMAGE_PROXY>

A proxy for the image service. None by default (the service is near), and
C<none> says so too.

=item B<AI_SPEECH_TIMEOUT>

Seconds to wait for speech (default 3600).

=item B<AI_SPEECH_PROXY>

A proxy for the speech service, as B<AI_IMAGE_PROXY>.

=item B<generate_audio>

Generate a sound from a text prompt with the local audio service (B<AI_AUDIO_URL>,
AudioLDM 2): the WAV file is written to the output name in the workspace; a file of that name
already there is kept, and the sound goes to the first free name (C<name-2.wav>, ...). Arguments:
the prompt, the output (default C<audio_<seed>.wav>), the length in seconds (1 to 10, default 5),
the steps (1 to 200, default 100) and the seed (default 0). The same prompt, length, steps and seed
give the same sound. The clip is a job of the audio service (C<POST /v1/audio/jobs>), followed until its WAV is there, as a
picture job is (B<AI_AUDIO_POLL>, B<AI_AUDIO_TIMEOUT>). Only with B<AI_AUDIO_URL> set.

=item B<AI_AUDIO_URL>

The base address of the audio service for the B<generate_audio> tool, as the agent reaches it (for
example C<http://host:8000>, the same host as B<AI_SPEECH_URL>). The tool is only offered when it is set.

=item B<AI_AUDIO_TIMEOUT>

Seconds to wait for a sound (default 3600: the service makes one clip at a time). A clip is a job of the service: after this many
seconds the service is asked to stop it too.

=item B<AI_AUDIO_POLL>

Seconds between the state polls of a clip (default 5); its WAV is written when the job is done.

=item B<AI_AUDIO_PROXY>

A proxy for the audio service, as B<AI_IMAGE_PROXY>.

=item B<AI_OCR>

Set to 1 to offer the B<ocr> tool with the OCR model, 0 to never offer that model
(the tool keeps tesseract). Unset (the default), the model is offered when the server's model list
has a model with the capability C<ocr>.

=item B<AI_OCR_URL>

The base address of the OCR service for the model of the B<ocr> tool, as the agent
reaches it (for example C<http://host:8000>). Empty or unset: B<AI_IMAGE_URL>, the same service. The
model reads a picture as a job of the service (C<POST /v1/ocr/jobs>).

=item B<AI_OCR_TIMEOUT>

Seconds to wait for a picture's text (default 3600). After this many seconds the
service is asked to stop the job too.

=item B<AI_OCR_POLL>

Seconds between the state polls of an OCR job (default 5).

=item B<AI_OCR_PROXY>

A proxy for the OCR service, as B<AI_IMAGE_PROXY>.

=item B<AI_3D>

Set to 1 to offer the B<generate_3d> tool (with B<AI_3D_URL>), 0 to never offer it. Unset (the
default), it is offered when the server's model list has a model with the capability C<3d>.

=item B<AI_3D_URL>

The base address of the 3D service for the B<generate_3d> tool, as the agent reaches it (for
example C<http://host:8000>, the same host as B<AI_IMAGE_URL>). The tool is only offered when it is set.

=item B<AI_3D_TIMEOUT>

Seconds a model may take before its job is given up (default 3600; the job is cancelled in the service).

=item B<AI_3D_POLL>

Seconds between two questions for the state of a model's job (default 5).

=item B<AI_3D_MAX>

The largest picture B<generate_3d> sends, in bytes (default 20000000; 0 for no limit). The web server in front of
the service may take less (nginx's C<client_max_body_size>; the picture goes in base64, a third bigger): its refusal
(HTTP 413) is an error that says the picture's size and to make it smaller with B<convert>.

=item B<AI_IMAGE_MAX>

The largest picture B<generate_image> sends for an edit (its C<image>), in bytes (default 20000000; 0 for no
limit). The web server in front of the service may take less: its refusal (HTTP 413) is an error that says the
picture's size and to make it smaller with B<convert>.

=item B<AI_3D_PROXY>

A proxy for the 3D service, as B<AI_IMAGE_PROXY>.

=item B<AI_ASR_TIMEOUT>, B<AI_ASR_MAX>

The seconds the B<transcribe> tool waits for the text (default 600), and the largest sound file
it sends, in bytes (default 100000000; 0 for no limit).

=item B<AI_IMAGE_MAX>

Largest picture the B<image> tool sends, in bytes. A bigger one is made smaller
with ImageMagick. Default: 5242880 (5 MB, the smallest limit of the APIs), 0 for
no limit.

=item B<AI_CONVERT_MAX>

Largest input of the B<convert> tool, in bytes. Default: 52428800 (50 MB), 0 for
no limit.

=item B<AI_OPENSCAD>

The OpenSCAD program of the B<openscad> tool (a F<.scad> file rendered to an
STL, checked, with a picture) and the B<openscad_fit> tool (whether two parts
fit). Default: B<openscad> on the PATH; without it the tools are not offered.

=item B<AI_STL2GOO>

The stl2goo program of the slice tools (B<slice_inspect>, B<slice_plan>,
B<slice_export>: a resin print from F<.stl> files; B<slice_calibrate> and
B<slice_profile>: its resins). Default: B<stl2goo> on the
PATH; without it the tools are not offered.

=item B<AI_STL2GOO_PROFILES>

stl2goo's profile folders (':'-separated; new resin profiles go to the first),
given to its child as B<STL2GOO_PROFILES>. Default: F<slices/profiles> of the
workspace; stl2goo's own profiles are always found after them.

=item B<AI_RAW>

Use the raw F</v1/completions> endpoint with a prompt formatted here (for
servers without a chat template). Only known for qwen models.

=item B<AI_MAX_TURNS>

Maximum number of requests for one user input (tool loop). Default: 50, 0 for
no limit.

=item B<AI_AGENT_MAX_TURNS>

Maximum number of tool turns of one sub-agent (its requests that make tool calls).
Default: 20. The main loop has its own limit, B<AI_MAX_TURNS>.

=item B<AI_MAX_AGENTS>

Number of sub-agents that work at the same time. Default: 4. Not used with
FastFlowLM, which has no sub-agents.

=item B<AI_AGENT_PROJECT>

The bound project (see C<--project>) when that option is not given. Empty or unset: no bound project.

=item B<AI_DIR>

The agent's own state directory. C<agent.sh> gives each directory its own C<AI_DIR> several levels deep
(under the agent's home volume), so two directories never share an agent file or a session.

=item B<AI_AGENT_RESTART>

Set by F<agent.sh> for C<--agent>: C<2> in its foreground loop (the agent can restart and update), C<1> detached
(docker starts the same container again: restart only), empty or C<0> none. The agent announces it to the broker
with its chat. Without it a restart request is refused in the audit lines. The exit code of C<--agent>: C<75> when
the agent asked for a restart, C<76> for an update (F<agent.sh> then starts it again; an update fetches and builds
the newest version first), C<0> when it was stopped by ctrl-C or TERM.

=item B<AI_AGENT_AUTO_UPDATE>

C<0> when the server must not update this agent by itself (C<agent.sh --no-auto-update>). Announced to the broker
as C<auto_update: false>; the server asks an older agent to update itself otherwise (see README.md).

=item B<AI_AGENT_WORK>

The working directory of C<--agent> when C<--work> is not given: the directory the
jobs run in. Empty or unset: C<$AI_DIR/work>. The pod's entrypoint sets it to C</work>
when that is a mount point (see pods/README.md). The directory is made when it is
missing and checked by writing a file in it before the agent starts (or enrolls): an
error names it and the reason, and exits 1.

=item B<AI_AGENT_VIEW>

Sub-agents show what they do as it happens: a line when one starts and one for
each tool call, prefixed with its number. Set to 0 to hide these lines (their
thinking is never shown). Default: 1

=item B<AI_AGENT_MODEL>

Model for the sub-agents. Default: the model of the session.

=item B<AI_RETRIES>

How often a failed request is tried again. Default: 4, 0 for never.

=item B<AI_RETRY_DELAY>

Seconds before the first retry, doubled for every further one (with jitter,
at most 60). Default: 2

=item B<AI_RETRY_MAX_WAIT>

The longest wait in seconds that a rate limit may ask for, a longer one is an
error. Default: 120

=item B<AI_CONTEXT_TOKENS>

Context window of the model in tokens, 0 for no context management. Default:
what the API reports (model list, or F</props> of a llama.cpp server); when
unknown, the conversation is compacted when the API refuses it as too long.

=item B<AI_CONTEXT_THRESHOLD>

Part of the context window that may be used before compacting. Default: 0.8

=item B<AI_THINKING>

The reasoning of the model: C<on>, C<off>, or a token budget (for servers that
take one, C<reasoning_budget>). Set per session with B</thinking>, which wins
over this. Not set: the server decides. Sent to OpenAI-compatible servers only.

=item B<AI_AUTO_COMPACT>

Compact the conversation right after an answer when it is over the threshold
(B<AI_CONTEXT_THRESHOLD>), so that the work happens between the turns. Not with
B<-p>. Set to 0 to compact only before a request that needs it. Default: 1

=item B<AI_RECORDER>, B<AI_ASR_URL>, B<AI_ASR_FILE_URL>, B<AI_ASR_MODEL>, B<AI_ASR_LANGUAGE>, B<AI_ASR_PROMPT>, B<AI_VOICE_SECONDS>, B<AI_VOICE_PAUSE>

Speech for B</voice>: the recorder program (C<pw-record>: PipeWire, its socket is
shared with the container), the OpenAI compatible transcription endpoint (for
FastFlowLM on the NPU: C<http://localhost:52625/v1/audio/transcriptions>, no
default), the model name it expects (C<whisper-v3:turbo>, what flm serves; the
default when B<AI_ASR_MODEL> is not set), and the default length of a recording in
seconds (5). B<AI_ASR_FILE_URL> is the recognizer of a recording as a whole file, when the live streams are on another server: unset, B<AI_ASR_URL> serves it. The web page's mic is there when either one answers. On the web page the speech model can be chosen in the settings, from the
models the recognizer lists as transcription models (its C</v1/models>); with none
listed the default is used. B<AI_ASR_LANGUAGE> is the language of the speech, a code
such as C<en> or C<nl> (the default is C<en>: with the language left to the recognizer
it heard English as Icelandic); C<auto> sends none, and the recognizer detects it. On
the web page the language can be chosen in the settings, and the live mic sends it with each stream (the English live model takes
C<en> or C<auto>; another language is refused, and the mic says so). B<AI_ASR_PROMPT> is sent with every
recognition as the prompt of the recognizer: words it should spell as given
(names, C<Code me>, C<Perl>), it biases the spelling and does not change the
rest.

=item B<AI_SUMMARY_CHUNKS>

The older part of a long conversation is summarized in pieces that fit a request,
each one updating the summary so far. At most this many pieces (the newest),
default 8; the oldest are left out of the summary (they stay in the archive).

=item B<AI_CONTEXT_SUMMARY>

Set to 0 to drop old messages instead of having the model summarize them.

=item B<AI_TOKEN_BUDGET>

Maximum number of tokens (prompt + completion, all requests) a session may
use. Default: no limit.

=item B<AI_USAGE>

Set to 0 to not ask the API for token usage (C<stream_options>), for servers
that refuse it. Usage is estimated then.

=item B<AI_SHOW_USAGE>

Set to 1 to show the usage line after each answer, 0 to hide it. Default:
shown, except while the footer is on (then it is shown only with 1), because
the footer shows the same numbers.

=item B<AI_GLYPHS>

C<unicode> or C<ascii>: the characters of the status (spinner, separators,
arrows, sum). The default follows the locale: a UTF-8 locale gets unicode,
any other gets ASCII. The footer measures what it prints in columns (wide
East Asian characters count two, combining marks none), and shows emoji as
C<?>, because terminals disagree on how wide they are.

=item B<AI_STATUS>

C<bar> (default): a two-line footer at the bottom of the terminal. Line one
is what is going on (waiting for the model, a tool, each sub-agent with its
tokens), line two the model, tokens, context, speed and cache. The
conversation scrolls above it. C<line>: one status line at the cursor, no
footer. A terminal too small for the footer gets the line too. Set to 0 to
switch the status off.
Default: bar

=item B<AI_TOOL_DISPLAY>

C<brief> (default): one line per tool call and the first lines of its result.
C<full>: the tool calls as the model writes them and the complete results.

=item B<AI_TOOL_LINES>

Number of result lines shown with the brief display. Default: 8

=item B<AI_SHOW_DIFF>, B<AI_DIFF_LINES>

Set B<AI_SHOW_DIFF> to 0 for no diff after a file change. B<AI_DIFF_LINES> is
the maximum number of lines of a diff. Default: 1, 40

=item B<AI_UNDO_MAX_SIZE>

Files bigger than this many bytes are changed without a copy for B</undo>.
Default: 8000000

=item B<AI_WORKSPACE>

The directory the file tools are confined to. Default: the directory ai.pl is
started in. C<none> for no limit.

=item B<AI_WORKSPACE_ALLOW>

More directories the file tools may use (space, comma or colon separated).

=item B<AI_SANDBOX>

The kernel sandbox for bash, perl and grep. C<auto> (default): used when the
kernel has Landlock. C<on>: those tools fail when it has not. C<off>: not
used.

=item B<AI_SANDBOX_WRITE>

More paths, files or directories, the sandboxed tools may write to, e.g.
C</dev/ttyACM0 /sys /proc>.

=item B<AI_SANDBOX_READ>

Limit what the sandboxed tools can read and execute: C<system> for the system
directories, the workspace and the temp directory, or a list of more paths on
top of those. Default: everything can be read.

=item B<AI_PROJECT_FILE>

Files with project instructions, looked for in the working directory and
added to the system prompt (space or comma separated). Empty for none.
Default: C<AGENTS.md>

=item B<AI_PROJECT_FILE_MAX>

Maximum number of bytes taken from a project instruction file. Default: 32768

=item B<AI_THINKING_VIEW>

How the thinking of the model is shown. C<spin> (the default): nothing of it
is written, a spinner runs in the status line while the model thinks, and a
line in a terminal says how long it took. C<text>: the thinking streams in its
own color. C<off>: hidden. B</thinking-view> changes it for one run. With the
status line off, C<spin> shows nothing while the model thinks.

=item B<AI_SHOW_THINKING>

Set to 0 to hide the thinking of the model, the same as C<AI_THINKING_VIEW=off>.
Default: 1

=item B<AI_LOOP_LIMIT>

A turn whose results are all errors, the same errors as the turn before, counts
as stuck. After this many such turns in a row the input is stopped, with the
error named. Default: 4, 0 for never.

=item B<AI_TOOL_TIMEOUT>

Seconds a bash/perl/grep tool may run. Default: 120, 0 for no limit.

=item B<AI_E<lt>TOOLE<gt>_TIMEOUT>

Seconds the program of a job tool may run, by the tool's name in capitals:
B<AI_CONVERT_TIMEOUT>. A job runs in the background, so it is not held to
B<AI_TOOL_TIMEOUT>. Default: the tool's own (600 for convert), else
B<AI_TOOL_TIMEOUT>; 0 for no limit. Only for the tools that run as jobs.

=item B<AI_TOOL_MAX_OUTPUT>

Maximum size of a tool result, the middle of bigger ones is cut out.
Default: 65536, 0 for no limit.

=item B<AI_TOOL_INLINE>

The web page: a tool's whole output up to this many bytes goes with its event;
a bigger one is kept in the session's F<outputs/> folder and fetched when it is
opened. Default: 65536.

=item B<AI_TOOL_OUTPUT_MAX>

The largest output kept in F<outputs/> for the web page, the middle of a bigger
one is cut out. Default: 16777216.

=item B<AI_DEVEL_CACHE>

The folder of the B<devel> lists made when the image was built (one file per
language; bash's list is never taken from it). Default:
F</usr/share/aicli/devel>; a language with no file there is asked at its first
use.

=item B<AI_TOOL_ENV>

Names of extra environment variables to pass to tools (space or comma
separated). Always passed: PATH HOME LOGNAME USER SHELL TERM LANG LC_ALL TZ
TMPDIR SSH_AUTH_SOCK and GIT_*.

=item B<AI_PERL_SAFE>

Run the perl tool in a L<Safe> compartment: C<1> for the default opcode set,
or a list of extra opcodes/opcode tags to permit, e.g. C<:filesys_read>. In a
compartment C<require> is refused, so no module can be loaded (PDL and
Audio::Wav included).

=item B<AI_PS1>, B<AI_PS2>

Prompt and continuation prompt of the input line.

=item B<AI_LOG>

File for the debug log. Without it debug messages go to stderr. Errors always
go to stderr (and to this file): stdout is only the conversation.

=item B<AI_UID>, B<AI_GID>, B<AI_GROUPS>

Only when started as root (in a container): the user id, group id and
supplementary group ids to run as. B<UID> and B<GID> are used when B<AI_UID>
and B<AI_GID> are not set, 1000 when nothing is. Without B<AI_GROUPS> the
supplementary groups of the process are kept (docker C<--group-add>). ai.pl
never runs as root: 0 is not accepted. The base directory is given to that
user.

=item B<DEBUG>

Enable or disable debug mode.

=item B<AI_PROXY>

Proxy for the requests to the LLM API (e.g. http://proxy:8080,
socks5h://proxy:1080). C<none> for no proxy.

=item B<AI_WEB_PROXY>

Proxy for the B<fetch> tool. C<none> for no proxy.

=item B<HTTPS_PROXY>, B<HTTP_PROXY>

Used for both when B<AI_PROXY> or B<AI_WEB_PROXY> is not set.

=item B<NO_PROXY>

Hosts that are reached without a proxy.

=item B<AI_SEARXNG_URL>

URL of the SearXNG instance for the B<search> tool, e.g. http://searx:8888

=item B<AI_SEARXNG_PROXY>

Proxy to reach the SearXNG instance. Default: none.

=item B<AI_SEARCH_RESULTS>

Number of results of a search. Default: 8

=item B<AI_WEB_TIMEOUT>, B<AI_WEB_MAX_SIZE>

Seconds a web request may take, and the number of bytes after which a page is
cut. Default: 30, 2000000

=item B<AI_WEB_SAVE_MAX>

The most bytes of a file B<fetch> saves (its B<output>); a larger one is
refused, nothing is saved. Default: 20000000

=item B<AI_WEB_USER_AGENT>, B<AI_WEB_LANGUAGE>

User-Agent and Accept-Language headers of B<fetch>.

=back

=head1 FILES

=over 8

=item F<~/.aicli/config>

Configuration (see B<ENVIRONMENT VARIABLES>).

=item F<~/.aicli/inputrc>

Readline init file.

=item F<~/.aicli/sessions/E<lt>nameE<gt>/>

One directory per session: C<chat> (the conversation, one JSON message per
line), C<chat.archive> (messages removed by context management), C<prompt> and
C<template> (system prompt), C<model>, C<usage> (token counters), C<cwd> (the directory it was last used in, for
B<-continue>), C<history>
(input history), C<agents/> (conversations of sub-agents), C<undo/> (journal
and copies for B</undo>).

=back

=cut
