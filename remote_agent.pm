package remote_agent;
# The agent side of the remote agents (see PLAN.md, "remote agents"): `ai.pl --agent` on a
# machine that has devices. It asks the broker for a job (a long poll), runs the job's program
# in its own working directory, and posts the answer. No chat, no model, no API key here.
#
# The agent's credential is its token (from its enrollment; the broker keeps only its SHA-256).
# The broker is reached over HTTPS and its certificate is checked as any client checks it (the
# public CA). No certificate of the agent's own. A pin (--pin) is optional: the public key of the
# server must be that one as well (it breaks at a renewal with a new key, so only when wanted).
#
# A job is a program and its arguments, never a shell. The agent runs what the broker sends, in
# its own container (that is its limit); a job goes to it by its tags (the broker's check).
# Everything waits in the event loop (utils.pm): a poll, a job, a post.

use strict; use warnings;
use JSON::XS ();
use MIME::Base64 ();
use File::Path ();
use POSIX ();
use Time::HiRes ();
use utils ();
use remote_tools ();

my $JSON = JSON::XS->new->canonical(1)->utf8;

our $MAX_OUT = 1024 * 1024;   # the output of a job that is posted, at most this many bytes
our $RETRY   = 5;             # seconds before the next poll after an error

# Restarts and updates (PLAN.md, "remote agents"; agent.sh): the chat asks for one through the control mailbox
# (remote_chat.pm). A restart ends the loop after the running job has posted its result (at most $RESTART_WAIT
# seconds) and the process exits with $EXIT: 75 for a restart, 76 for an update (agent.sh fetches and builds
# the newest version first). $RESTART_LEVEL is what AI_AGENT_RESTART says: 0 none, 1 restart only (detached:
# docker starts the same container again), 2 restart and update (the foreground agent.sh runs the loop).
our $RESTART_WAIT = 60;        # seconds a running job gets to finish and post its result before a restart
our $UPDATE_WAIT  = 600;       # the same before an update: the server may ask it by itself, and a build or a test is not cut
our $RESTART_AGE  = 60;        # seconds a restart request is good for (as an open is)
our $RESTART_LEVEL = 0;        # set by ai.pl from AI_AGENT_RESTART
our $STATE_DIR;                # set by ai.pl: the agent's state directory (restart.last is kept there)
our $AUTO_UPDATE = 1;          # set by ai.pl from AI_AGENT_AUTO_UPDATE (0 announces auto_update false)
our $RESTARTING = 0;           # a restart or update is under way: no job is polled, no session opened
our $EXIT = 0;                 # the exit code of the agent when its loop ends: 75 restart, 76 update
our %OPEN;                     # job id => 1 while its program runs or its result is posted (the restart waits for these)

sub new {
    my ($class, %a) = @_;
    my $url = $a{url} // die "remote agent: the broker's URL is needed (https://...)\n";
    $url =~ s{/+\z}{};
    my $name = $a{name} // die "remote agent: a name is needed\n";
    die "remote agent: a name is letters, digits, '.', '_' or '-': '$name'\n"
        unless $name =~ m/\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/;
    my $work = $a{work} // die "remote agent: a working directory is needed (--work DIR)\n";
    # the typed tools (remote_tools.pm): the chat calls them by name
    my $tools = remote_tools::load($a{tools} // []);
    my $pin = $a{pin};
    if (defined $pin) {
        die "remote agent: a pin is sha256//BASE64 of the server's public key, '$pin'\n"
            unless $pin =~ m{\Asha256//[A-Za-z0-9+/]{43}=\z};
        die "remote agent: this curl cannot pin a public key (no CURLOPT_PINNEDPUBLICKEY)\n"
            unless defined eval { curl::CURLOPT_PINNEDPUBLICKEY() };
    }
    my $token = $a{token} // '';
    die "remote agent: a token is needed (--token, or AI_AGENT_TOKEN)\n"
        unless $token =~ m/\A[A-Za-z0-9_-]{16,128}\z/;
    my $bound = $a{project};
    if (defined $bound) {
        die "remote agent: a project is a name of letters, digits, '.', '_' or '-': '$bound'\n"
            unless $bound =~ m/\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/;
        die "remote agent: a bound project needs its directory (--work, or AI_AGENT_WORK)\n"
            unless defined $a{work_given} and $a{work_given};
        die "remote agent: a bound project needs the directory of the other projects (fallback)\n"
            unless defined $a{fallback} and length $a{fallback};
    }
    my $restart = $a{restart} // 0;
    die "remote agent: restart is 0, 1 or 2, '$restart'\n" unless $restart =~ m/\A[012]\z/;
    return bless {
        restart   => $restart,
        auto_update => ($a{auto_update} // 1) ? 1 : 0,
        bound     => $bound,
        fallback  => $a{fallback},
        url       => $url,
        name      => $name,
        tools     => $tools,
        work      => $work,
        token     => $token,
        pin       => $pin,
        headers   => $a{headers} // [],   # extra request headers (tests)
        poll_wait => $a{poll_wait} // 30,
        jobs      => 0,
    }, $class;
}

sub _say { my ($msg) = @_; log::audit("remote agent: $msg"); return }

# the tools first (the broker keeps them: a call is checked against them), then the first poll;
# then one poll after each job and each error
sub start {
    my ($self) = @_;
    _make_dir($self->{work});
    _say("project $self->{bound} is the directory $self->{work}") if defined $self->{bound};
    _say("agent $self->{name} asks $self->{url}, work in $self->{work}, tools: ".join(', ', sort keys %{$self->{tools}}));
    $self->{about} = about();
    $self->_announce();
    return $self;
}

# What this machine has, for the broker and the model: read cheaply (each probe optional; a probe that fails leaves its part
# out), no host name, no user name, no path, no address, no environment. A string the broker would refuse (see
# remote_hub.pm check_about) is left out here. Returns a hash ref, or undef when nothing was read.
our $ABOUT_WORD = qr{\A[A-Za-z0-9 ._+()/@,:-]{1,80}\z};
our @ABOUT_PROGRAMS = qw(gcc clang cmake make ninja cargo go node python3 perl java gradle adb arduino-cli nrfutil hipcc docker git openscad);

sub _slurp {
    my ($path) = @_;
    my $fh;
    unless (open($fh, '<', $path)) {
        log::info("about: cannot read $path: $!") unless $!{ENOENT};
        return undef;
    }
    local $/;
    my $text = <$fh>;
    log::info("about: cannot read $path: $!") unless defined $text;
    close($fh) or log::info("about: cannot close $path: $!");
    return $text;
}

# a program on PATH: its path, or undef
sub _on_path {
    my ($prog) = @_;
    for my $dir (split /:/, $ENV{PATH} // '') {
        next unless length $dir;
        return "$dir/$prog" if -f "$dir/$prog" and -x _;
    }
    return undef;
}

# AMD: gfx_target_version 110501 is gfx1151 (major, minor and step; the step in hex)
sub _gfx_word {
    my ($v) = @_;
    return sprintf('gfx%d%x%x', int($v / 10000), int($v / 100) % 100, $v % 100);
}

# the lines a program prints within $secs: it is killed (by its PID) when it takes longer; () on a failure
sub _run_limited {
    my ($prog, $secs, @args) = @_;
    my $pid = open(my $ph, '-|', $prog, @args);
    unless (defined $pid) {
        log::info("about: cannot run $prog: $!");
        return ();
    }
    my @lines;
    my $done = eval {
        local $SIG{ALRM} = sub { die "limit\n" };
        Time::HiRes::ualarm($secs * 1_000_000);
        @lines = <$ph>;
        Time::HiRes::ualarm(0);
        1;
    };
    Time::HiRes::ualarm(0);
    unless ($done) {
        kill('KILL', $pid) or log::info("about: cannot kill $prog ($pid): $!");
        waitpid($pid, 0) or log::info("about: cannot wait for $prog ($pid): $!");
        return ();
    }
    close($ph) or log::info("about: $prog gave no GPU names (exit ".($? >> 8).")");
    return @lines;
}

sub _gpus {
    my @gpus;
    if (-e '/dev/kfd' and -r '/dev/kfd' and -w '/dev/kfd') {
        for my $f (sort glob('/sys/class/kfd/kfd/topology/nodes/*/properties')) {
            my $text = _slurp($f) // next;
            my ($v) = $text =~ m/^gfx_target_version\s+(\d+)/m;
            next unless defined $v and $v > 0;
            my $w = _gfx_word($v);
            push @gpus, $w unless grep {$_ eq $w} @gpus;
        }
    }
    if (defined(my $smi = _on_path('nvidia-smi'))) {
        for my $n (_run_limited($smi, 1.5, '--query-gpu=name', '--format=csv,noheader')) {
            (my $w = lc($n // '')) =~ s/^\s+|\s+$//g;
            $w =~ s/\s+/-/g;
            push @gpus, substr($w, 0, 40) if length $w and $w =~ m/\A[a-z0-9._+-]+\z/;
        }
    }
    return [@gpus[0 .. ($#gpus < 39 ? $#gpus : 39)]];
}

sub about {
    my %a;
    my $osrel = _slurp('/etc/os-release');
    if (defined $osrel and $osrel =~ m/^PRETTY_NAME="?([^"\n]*)"?/m) { $a{os} = $1 }
    my (undef, undef, undef, undef, $machine) = POSIX::uname();
    $a{arch} = $machine if defined $machine;
    my $cpuinfo = _slurp('/proc/cpuinfo');
    if (defined $cpuinfo) {
        my ($model) = $cpuinfo =~ m/^model name\s*:\s*(.*?)\s*$/m;
        $a{cpu} = $model if defined $model;
        my $n = () = $cpuinfo =~ m/^processor\s*:/mg;
        $a{cores} = $n if $n;
    }
    my $meminfo = _slurp('/proc/meminfo');
    if (defined $meminfo and $meminfo =~ m/^MemTotal:\s+(\d+)\s+kB/m) { $a{memory_gb} = int($1 / 1048576 + 0.5) }
    my $gpus = _gpus();
    $a{gpu} = $gpus if @$gpus;
    my @progs = grep {defined _on_path($_)} @ABOUT_PROGRAMS;
    $a{programs} = \@progs if @progs;
    my @devs = sort map {m{([^/]+)\z} ? $1 : ()} (glob('/dev/ttyUSB*'), glob('/dev/ttyACM*'));
    $a{devices} = \@devs if @devs;
    my $version = utils::version();
    $a{version} = $version if defined $version;
    # the strings a broker would refuse are left out (the list keeps the others)
    for my $k (qw(os arch cpu version)) {
        delete $a{$k} if defined $a{$k} and $a{$k} !~ $ABOUT_WORD;
    }
    for my $k (qw(gpu programs devices)) {
        next unless defined $a{$k};
        my @ok = grep {m/\A[A-Za-z0-9 ._+()\/@,:-]{1,40}\z/} @{$a{$k}};
        if (@ok) { $a{$k} = \@ok } else { delete $a{$k} }
    }
    return %a ? \%a : undef;
}

# the public form of the tools (name, description, parameters: no program, no flags) to the broker
sub _announce {
    my ($self) = @_;
    my @public = map {remote_tools::public_of($self->{tools}{$_})} sort keys %{$self->{tools}};
    # the bound project (its name) goes with the tools; a start without one clears it at the broker
    # what the machine has (about): read once at the start, sent with the tools; no about when none could be read
    # restart: 1 or 2 when the agent can restart (the chat's control mailbox is on: no restart without it); auto_update
    # false when this agent is not updated by the server (AI_AGENT_AUTO_UPDATE=0); both are sent at each start
    my $body = $JSON->encode({tools => \@public, (defined $self->{bound} ? (project => $self->{bound}) : ()),
        (defined $self->{about} ? (about => $self->{about}) : ()),
        restart => $self->{restart} + 0, (!$self->{auto_update} ? (auto_update => JSON::XS::false()) : ())});
    loop::http(method => 'POST', url => $self->{url} . '/agents/tools', data => $body,
        headers => $self->_headers("Content-Type: application/json"), timeout => 60, pin => $self->{pin},
        on_done => sub {
            my ($req) = @_;
            if (defined $req->{error} or $req->{code} != 200) {
                log::error("remote agent: the broker did not take the tools: ".($req->{error} // $req->{code}));
                return loop::timer($RETRY, sub { $self->_announce() });
            }
            _say(scalar(@public)." tools announced");
            $self->_poll();
        });
    return;
}

sub _headers {
    my ($self, @extra) = @_;
    return [@extra, "Authorization: Bearer $self->{token}", "Accept: application/json", @{$self->{headers}}];
}

sub _poll {
    my ($self) = @_;
    return if $RESTARTING;   # no new job while the agent restarts (the broker's job waits for the next agent)
    loop::http(method => 'GET', url => $self->{url} . '/agents/poll', data => '',
        headers => $self->_headers(), timeout => $self->{poll_wait} + 10, pin => $self->{pin},
        on_done => sub { $self->_polled(@_) });
    return;
}

sub _polled {
    my ($self, $req) = @_;
    if (defined $req->{error} and $req->{code} != 204) {
        $self->{down} = 1;
        log::error("remote agent: the broker did not answer the poll: ".($req->{error} // $req->{code}).", next poll in $RETRY s");
        return $self->_later();
    }
    _say("the broker answers again") if $self->{down};
    $self->{down} = 0;
    return $self->_poll() if $req->{code} == 204;
    my $job = eval {$JSON->decode($req->{body} // '')};
    if (ref($job) ne 'HASH' or !defined $job->{id}) {
        log::error("remote agent: a job the broker sent is not a job");
        return $self->_later();
    }
    $self->_run($job);
    return;
}

sub _later {
    my ($self) = @_;
    loop::timer($RETRY, sub { $self->_poll() });
    return;
}

sub _run {
    my ($self, $job) = @_;
    my $id = $job->{id};
    my $project = $job->{project} // '';
    $self->{jobs}++;
    if ($RESTARTING) {
        _say("job $id: not run, the agent restarts");
        return $self->_result($id, 75, "the agent restarts: the job is not run\n") if $id =~ m/\A[0-9a-f]{24}\z/;
        return;
    }
    return $self->_run_tool($job) if defined $job->{tool};
    my $argv = $job->{argv};
    if ($id !~ m/\A[0-9a-f]{24}\z/ or ref($argv) ne 'ARRAY' or !@$argv or grep {ref($_) or !defined $_} @$argv) {
        _say("job $id: not a job");
        return $self->_result($id, 2, "the job is not a program and its arguments\n");
    }
    return $self->_spawn($job, $argv, $job->{timeout} // 120);
}

# a typed tool of the agent (remote_tools.pm): its name must be one of the agent's, and its arguments
# are checked against its full spec; the argv is built here, never by the broker or the chat
sub _run_tool {
    my ($self, $job) = @_;
    my $id = $job->{id};
    my $tool = $job->{tool};
    if ($id !~ m/\A[0-9a-f]{24}\z/) {
        _say("job $id: not a job");
        return $self->_result($id, 2, "the job is not a tool call\n");
    }
    my $spec = $self->{tools}{$tool // ''};
    if (!$spec) {
        _say("job $id: refused, $tool is not a tool of this agent");
        return $self->_result($id, 126, "refused: $tool is not a tool of this agent (its tools: "
            .join(', ', sort keys %{$self->{tools}}).")\n");
    }
    my $argv = eval { remote_tools::argv($spec, $job->{arguments}) };
    if (!$argv) {
        my $why = $@ || "the arguments are refused\n";
        _say("job $id: $tool refused: ".($why =~ s/\n//r));
        return $self->_result($id, 2, $why);
    }
    my $timeout = $job->{timeout} // $spec->{timeout};
    $timeout = $spec->{timeout} if $timeout > $spec->{timeout};
    return $self->_spawn($job, $argv, $timeout, "tool $tool");
}

# the program of a job, run in the project's directory on the agent; its output and exit code
# are the answer
sub _spawn {
    my ($self, $job, $argv, $timeout, $what) = @_;
    my $id = $job->{id};
    my $project = $job->{project} // '';
    # account/project: the broker's names (its accounts have no dash, see broker.pl)
    if ($project !~ m{\A[A-Za-z0-9][A-Za-z0-9_]{0,95}/[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z}) {
        return $self->_result($id, 2, "no such project\n");
    }
    my $dir = project_dir(project => $project, bound => $self->{bound}, work => $self->{work}, fallback => $self->{fallback});
    eval { File::Path::make_path($dir); 1 } or return $self->_result($id, 1, "cannot make $dir\n");
    _say("job $id: ".($what // $argv->[0])." in $project");
    $OPEN{$id} = 1;
    my $t0 = time;
    loop::spawn(sub {
        chdir($dir) or die "cannot enter $dir: $!\n";
        exec {$argv->[0]} @$argv;
        die "cannot run $argv->[0]: $!\n";
    }, timeout => $timeout, on_done => sub {
        my ($out, $exit, $sig, $why) = @_;
        $out //= '';
        $out .= "[stopped: $why]\n" if length($why // '');
        my $code = length($why // '') ? 124 : $exit;
        _say("job $id: exit $code after ".(time - $t0)." s, ".length($out)." bytes of output");
        $self->_result($id, $code, $out);
    });
    return;
}

# the answer of a job: exit code and output (base64, at most MAX_OUT bytes); then the next poll
sub _result {
    my ($self, $id, $exit, $out) = @_;
    $out = substr($out, 0, $MAX_OUT)."\n[output cut]\n" if length($out) > $MAX_OUT;
    my $body = $JSON->encode({exit => $exit + 0, output => MIME::Base64::encode_base64($out, '')});
    loop::http(method => 'POST', url => $self->{url} . "/agents/result/$id", data => $body,
        headers => $self->_headers("Content-Type: application/json"), timeout => 60, pin => $self->{pin}, on_done => sub {
            my ($req) = @_;
            delete $OPEN{$id};   # posted (or failed): the job is over for a restart
            if (defined $req->{error} or $req->{code} != 200) {
                log::error("remote agent: the broker did not take the result of job $id: ".($req->{error} // $req->{code}));
            } else {
                _say("job $id: the broker took the result");
            }
            $self->_poll();
        });
    return;
}

# A restart or update request of the control mailbox (remote_chat.pm): {restart => ID, at => TIME, update => BOOL}.
# Accepted when this agent can restart (AI_AGENT_RESTART), the ID is new (restart.last holds the ID of the last one
# done: the mailbox keeps the request and this agent reads it again after its start), the request is young, the update
# has level 2, and the ID can be written to restart.last (before anything else: no restart without it). Returns 1 when
# accepted, else undef (the reason is in the audit lines).
sub restart_request {
    my ($id, $at, $update) = @_;
    return _restart_refused("a restart request has no valid ID")
        unless defined $id and !ref $id and $id =~ m/\A[0-9a-f]{16,64}\z/;
    return _restart_refused("a restart request came to an agent that cannot restart (AI_AGENT_RESTART is not set)")
        unless $RESTART_LEVEL >= 1;
    return _restart_refused("an update request came to an agent with AI_AGENT_RESTART=1 (detached: it cannot update)")
        if $update and $RESTART_LEVEL < 2;
    return _restart_refused("a restart is under way") if $RESTARTING;
    my $last = _read_restart_last();
    return undef if defined $last and $last eq $id;   # the same request again (the mailbox keeps it): nothing to do
    return _restart_refused("a restart request is old, ignored")
        unless defined $at and !ref $at and $at =~ m/\A\d{1,12}\z/ and time() - $at <= $RESTART_AGE;
    return _restart_refused("no state directory for restart.last") unless defined $STATE_DIR and length $STATE_DIR;
    my $why = _write_restart_last($id);
    return _restart_refused("the restart is not done: $why") if defined $why;
    $RESTARTING = 1;
    $EXIT = $update ? 76 : 75;
    _say(($update ? "update" : "restart")." asked: the agent stops after its running jobs (".(scalar(keys %OPEN))." running), at most ".($update ? $UPDATE_WAIT : $RESTART_WAIT)." s");
    _drain(time(), $update ? $UPDATE_WAIT : $RESTART_WAIT);
    return 1;
}

sub _restart_refused {
    my ($why) = @_;
    log::audit("remote agent: $why");
    return undef;
}

sub _read_restart_last {
    my $file = "$STATE_DIR/restart.last";
    return undef unless defined $STATE_DIR and -f $file;
    open(my $fh, '<', $file) or return undef;
    my $id = <$fh>;
    close($fh);
    return undef unless defined $id;
    chomp $id;
    return $id;
}

# the ID of the restart kept in restart.last (atomically, checked). Returns undef, or the reason it failed.
sub _write_restart_last {
    my ($id) = @_;
    my $file = "$STATE_DIR/restart.last";
    my $tmp = "$file.tmp$$";
    umask(077);
    open(my $fh, '>', $tmp) or return "cannot write $tmp: $!";
    my $wrote = print {$fh} "$id\n";
    my $closed = close($fh);
    unless ($wrote and $closed) { unlink($tmp); return "cannot write $tmp: $!" }
    unless (rename($tmp, $file)) { my $e = $!; unlink($tmp); return "cannot rename $tmp to $file: $e" }
    return undef;
}

# the loop ends once no job is open (or $wait seconds passed): $EXIT says why the process ends
sub _drain {
    my ($t0, $wait) = @_;
    my $open = scalar keys %OPEN;
    if (!$open or time() - $t0 >= $wait) {
        _say($open ? "$open job(s) still running after $wait s: the agent stops anyway" : "no job running: the agent stops");
        _say("exit $EXIT: the agent is started again by agent.sh");
        $::LOOP = 0;
        return;
    }
    loop::timer(0.5, sub { _drain($t0, $wait) });
    return;
}

# a name for an agent that was not given one: a random UUID (version 4), e.g. 3f0c…-…
sub new_name {
    open(my $fh, '<:raw', '/dev/urandom') or die "remote agent: no random source: $!\n";
    my $n = read($fh, my $b, 16);
    close($fh);
    die "remote agent: no random source\n" unless defined $n and $n == 16;
    vec($b, 6, 8) = (ord(substr($b, 6, 1)) & 0x0f) | 0x40;   # version 4
    vec($b, 8, 8) = (ord(substr($b, 8, 1)) & 0x3f) | 0x80;   # variant 10
    my $h = unpack('H*', $b);
    return join '-', substr($h, 0, 8), substr($h, 8, 4), substr($h, 12, 4), substr($h, 16, 4), substr($h, 20, 12);
}

# A directory that must be made (the work directory): made when missing, a failure dies with the call and the path
sub make_dir {
    return _make_dir(@_);
}

sub _make_dir {
    my ($dir) = @_;
    return if -d $dir;
    File::Path::make_path($dir, {error => \my $err});
    if (@$err) {
        my ($path, $msg) = %{$err->[0]};
        die "remote agent: cannot make the directory $dir: $msg (at $path)\n";
    }
    die "remote agent: cannot make the directory $dir: it is not a directory afterwards\n" unless -d $dir;
    return;
}

# Dies unless a file can really be written and removed in $dir: a temporary file beside the file
# that is wanted. $what says what the directory is for; the message names the directory, the
# reason, the owner's uid of the directory and our uid, and $note (e.g. "the token was not used").
sub _check_dir_writable {
    my ($dir, $what, $note) = @_;
    my $owner = (stat($dir))[4];
    my $who = defined $owner ? "owned by uid $owner" : "not statable: $!";
    my $fail = sub {
        my ($reason) = @_;
        die "remote agent: cannot keep $what in $dir: $reason ($dir is $who, this process runs as uid $>"
            .(length($note // '') ? "; $note" : "").")\n";
    };
    $fail->("not a directory") unless -d $dir;
    my $tmp = "$dir/.aicli-write-check.$$";
    open(my $fh, '>', $tmp) or $fail->("cannot create $tmp: $!");
    my $wrote = print {$fh} "ok\n";
    my $closed = close($fh);
    $fail->("cannot write $tmp: $!") unless $wrote and $closed;
    unlink($tmp) or $fail->("cannot remove $tmp: $!");
    return 1;
}

# the credentials file's directory (agent.json beside it), checked before the enrollment consumes the token
sub check_credentials_dir {
    my ($file) = @_;
    my ($dir) = $file =~ m{\A(.*)/[^/]*\z};
    $dir = '.' unless defined $dir and length $dir;
    return _check_dir_writable($dir, "the agent's credentials", "the enrollment token was not used");
}

# the work directory of --agent: made when missing, then checked by writing a file in it
sub check_work_dir {
    my ($dir) = @_;
    _make_dir($dir);
    return _check_dir_writable($dir, "the agent's work directory", "the agent did not start");
}

# Enrollment (once per machine): the user's enrollment token and the agent's name and tags go to
# the broker, which answers the agent's own token. Synchronous: it runs before the agent's loop.
# Dies with the broker's reason when it refuses.
# the machine's default name: the short host name, cleaned to what the broker takes
sub default_machine_name {
    require Sys::Hostname;
    my $h = Sys::Hostname::hostname();
    $h = '' unless defined $h;
    $h =~ s/\..*//s;
    (my $n = $h) =~ tr/a-zA-Z0-9._-/-/c;
    $n =~ s/\A[^A-Za-z0-9]+//;
    $n = substr($n, 0, 63);
    return length($n) ? $n : 'machine';
}

# the directory of a project of an account (the name is "account/project"). Without a bound project it is
# under the work directory; with one, the bound project's directory is the work directory itself and every
# other project is under the fallback (the agent's own directory, never inside the user's checkout)
sub project_dir {
    my (%a) = @_;
    my $project = $a{project} // '';
    my ($acct, $name) = split m{/}, $project, 2;
    return undef unless defined $name;
    if (defined $a{bound}) {
        return $a{work} if $name eq $a{bound};
        return "$a{fallback}/$project";
    }
    return "$a{work}/$project";
}

# a machine's enrollment (once per machine): the enrollment token and the machine's name go to the broker,
# which answers the machine's token: {token, machine}. Dies with the broker's reason when it refuses.
sub enroll_machine {
    my (%a) = @_;
    my $r = _post_enroll(url => $a{url}, pin => $a{pin}, body => {token => $a{token}, machine => $a{machine}});
    die "enroll: the broker did not answer a machine token\n" unless length($r->{token} // '');
    return {token => $r->{token}, machine => $r->{machine} // $a{machine}};
}

# an agent's enrollment: with the enrollment token (once) or with the machine's token (machine => 1: a
# refusal of the machine token is the machine's revocation)
sub enroll {
    my (%a) = @_;
    my $r = _post_enroll(url => $a{url}, pin => $a{pin}, machine => $a{machine},
        body => {token => $a{token}, name => $a{name}, tags => $a{tags}});
    return {token => $r->{token}, name => $r->{name}, tags => $r->{tags}};
}

# is the agent's token still good at the broker? 1 yes, 0 no (revoked), undef when the broker does not say
sub token_ok {
    my (%a) = @_;
    (my $url = $a{url}) =~ s{/+\z}{};
    my $done = 0;
    my $req = loop::http(method => 'GET', url => "$url/agents/me",
        headers => ["Authorization: Bearer $a{token}", "Accept: application/json"],
        timeout => 30, pin => $a{pin}, on_done => sub {$done = 1});
    loop::run(sub {$done});
    return undef if defined $req->{error} and !$req->{code};
    return ($req->{code} // 0) == 200 ? 1 : ($req->{code} // 0) == 403 ? 0 : undef;
}

sub _post_enroll {
    my (%a) = @_;
    my $url = ($a{url} // die "enroll: the broker's URL is needed\n");
    $url =~ s{/+\z}{};
    my $body = $JSON->encode($a{body});
    my $done = 0;
    my $req = loop::http(method => 'POST', url => "$url/agents/enroll", data => $body,
        headers => ["Content-Type: application/json", "Accept: application/json"],
        timeout => 60, pin => $a{pin}, on_done => sub {$done = 1});
    loop::run(sub {$done});
    my $r = eval {$JSON->decode($req->{body} // '')};
    if (defined $req->{error} and ref($r) ne 'HASH') {
        die "enroll: the broker did not answer: ".($req->{error})."\n";
    }
    if ($a{machine} and ($req->{code} // 0) == 403) {
        die "enroll: this machine's enrollment was revoked: remove its machine file and enroll again\n";
    }
    die "enroll: ".($r->{error} // "the broker refused (HTTP $req->{code})")."\n" unless ref($r) eq 'HASH' and $r->{ok};
    return $r;
}

# the agent's credentials, kept in its own file (mode 0600): the broker's URL, the name, the token
sub save_credentials {
    my ($file, %c) = @_;
    my $tmp = "$file.tmp$$";
    umask(077);
    open(my $fh, '>', $tmp) or die "cannot write $tmp: $!\n";
    print {$fh} $JSON->encode({url => $c{url}, name => $c{name}, token => $c{token}});
    close($fh) or die "cannot write $tmp: $!\n";
    rename($tmp, $file) or die "cannot write $file: $!\n";
    return;
}

# the machine's file (mode 0600, one per machine): the broker's URL, the machine's name and its token
sub save_machine_file {
    my ($file, %c) = @_;
    my $tmp = "$file.tmp$$";
    umask(077);
    open(my $fh, '>', $tmp) or die "cannot write $tmp: $!\n";
    my $wrote = print {$fh} $JSON->encode({url => $c{url}, machine => $c{machine}, token => $c{token}});
    my $closed = close($fh);
    die "cannot write $tmp: $!\n" unless $wrote and $closed;
    rename($tmp, $file) or die "cannot write $file: $!\n";
    return;
}

# the machine's file: undef when there is none; dies when it is not one
sub load_machine_file {
    my ($file) = @_;
    return undef unless -e $file;
    open(my $fh, '<', $file) or die "cannot read $file: $!\n";
    my $c = eval {$JSON->decode(do { local $/; <$fh> })};
    close($fh);
    die "$file is not a machine file (url, machine, token)\n"
        unless ref($c) eq 'HASH' and length($c->{url} // '') and length($c->{machine} // '') and length($c->{token} // '');
    return $c;
}

sub load_credentials {
    my ($file) = @_;
    return undef unless -f $file;
    open(my $fh, '<', $file) or die "cannot read $file: $!\n";
    my $c = eval {$JSON->decode(do { local $/; <$fh> })};
    close($fh);
    die "$file is not the credentials of an agent\n" unless ref($c) eq 'HASH';
    return $c;
}

1;
