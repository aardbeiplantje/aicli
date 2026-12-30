package remote_hub;
# The broker's side of the remote agents (see PLAN.md, "remote agents"): the agents that call
# in, the jobs for their tags, and the answers. No sockets here: broker.pl takes the requests
# from its agent listener and gives the hub a send closure per connection.
#
# Enrollment: a logged-in user gets an enrollment token from the web interface (issue_enroll: the
# broker keeps its SHA-256, the token is shown once). An agent enrolls with it:
#   POST /agents/enroll           {"token": T, "name": N, "tags": [...]} -> 200 {"token": agent token}
# The enrollment token is used once: it enrolls one agent, or one machine (below). A user makes a new one for the next.
# A machine is a credential of its own, one per machine (not per directory):
#   POST /agents/enroll           {"token": T, "machine": NAME} -> 200 {"token": machine token}
#   POST /agents/enroll           {"token": MACHINE_TOKEN, "name": N, "tags": [...]} -> 200 {"token": agent token}
# The machine token makes agents of its user, as many as it is asked for, and is never an agent's token.
# The agent's token is shown to the agent once, and the broker keeps its SHA-256 with the agent's
# name, tags and user. enroll/revoke/agents_of are the broker's; the state file keeps them
# (state_file, JSON), and the agents of broker.json stay as they are.
#
# The protocol, over HTTPS (nginx passes it on; the agent checks nginx's certificate as any
# client does):
#   GET  /agents/poll             the agent asks for a job. 200 with the job (JSON), 204 when no
#                                 job came in POLL_WAIT seconds (then it asks again), 409 when the
#                                 agent has a job already.
#   GET  /agents/me               the name of the agent whose token this is, 403 for a token of none (revoked).
#   POST /agents/result/<id>      the answer to a job: {"exit": N, "output": "<base64>"}.
#   POST /agents/tools            the agent's typed tools (remote_tools.pm, the public form):
#                                 {"tools": [{"name", "description", "params"}, ...]}; kept with the
#                                 agent (in the state file), checked by each call
#
# A call of a typed tool (remote_tools.pm) is a job for one named agent of the account: the broker
# checks the arguments against the agent's tools, the agent checks them again and builds the argv.
# The chat's calls come through broker.pl's "call" and "remote_tools" operations.
# Every request carries the agent's token: "Authorization: Bearer <token>". The broker keeps
# only the SHA-256 of each agent's token (agents in broker.json, "token_sha256"); a request
# without the token of a configured agent is 403. The token is the agent's whole credential.
#
# A job is a program and its arguments for a kind's tags (an agent has the tags, the broker
# sends it to one of them that is not busy). One job per agent at a time. A job waits JOB_WAIT
# seconds for an agent; an agent that takes it has timeout + GRACE seconds to answer.
#
# The internal host. The web master (ui.pm) is a host of its account's chats on agents, the same as an agent
# that serves the tunnel: it asks for a token with host_token (broker.pl), which makes the agent
# _master-<account> in memory (internal_name, tag tunnel, never saved, never listed, never sent an exec or
# a call). A second request replaces the token, so the master asks once at a time (ui.pm _host_for). The
# master's host polls the tunnel as an agent does (remote_tunnel.pm). A broker that restarts has none: the
# master asks again when its host is refused (403, on_refused) or its poll ends.

use strict; use warnings;
use JSON::XS ();
use MIME::Base64 ();
use Digest::SHA ();
use remote_tools ();

my $JSON = JSON::XS->new->canonical(1)->utf8;

our $POLL_WAIT = 20;        # seconds a poll is held before the 204
our $JOB_WAIT  = 120;       # seconds a job waits for an agent with its tags
our $GRACE     = 10;        # seconds an agent has to answer beyond the job's timeout
our $ONLINE    = 60;        # an agent polled this recently counts as connected
our $MAX_OUT   = 1024 * 1024;
our $MAX_BODY  = 64 * 1024;
# the tunnel (see the section "The tunnel" below)
our $TUNNEL_WAIT = 60;                 # seconds a request waits for a host of its account
our $TUNNEL_IDLE = 120;                # seconds a host may be silent before its request is ended
our $TUNNEL_KEEP = 300;                # seconds an ended request is kept for its agent to read it
our $TUNNEL_MAX  = 16 * 1024 * 1024;   # the answer of one request, in bytes
our $TUNNEL_BODY = 8 * 1024 * 1024;    # the body an agent sends with a request (a chat's whole conversation)
our $TUNNEL_CHUNK = 256 * 1024;        # a host posts its answer in pieces of this size, at most
our %TUNNEL_HEADER = map {($_ => 1)} qw(content-type accept anthropic-version);
our $MAIL_MAX  = 12 * 1024 * 1024;      # the bytes of a mailbox not read yet, at most (see "The mailboxes")
our $MAIL_IDLE = 600;                  # seconds an empty mailbox nobody reads is kept

# agents: name => {tags => [...], token_sha256 => hex} (from the config and the state file)
sub new {
    my ($class, %c) = @_;
    my (%agents, %enroll, %machines);
    my %by_token;
    my $file = $c{state_file};
    if (defined $file and -f $file) {
        open(my $fh, '<', $file) or die "remote agents: cannot read $file: $!\n";
        my $st = eval { JSON::XS->new->decode(do { local $/; <$fh> }) };
        close($fh);
        die "remote agents: $file is not the state of the agents\n" unless ref($st) eq 'HASH';
        %enroll = %{$st->{enroll} // {}};
        for my $m (sort keys %{$st->{machines} // {}}) {
            my $mc = $st->{machines}{$m};
            die "remote agents: $file has a bad machine '$m'\n"
                unless ref($mc) eq 'HASH' and defined $mc->{user} and defined $mc->{token_sha256}
                and $mc->{token_sha256} =~ m/\A[0-9a-f]{64}\z/;
            $machines{$m} = {user => $mc->{user}, token_sha256 => $mc->{token_sha256}, enrolled => $mc->{enrolled} // 0};
        }
        for my $name (sort keys %{$st->{agents} // {}}) {
            my $a = $st->{agents}{$name};
            die "remote agents: $file has a bad agent '$name'\n"
                unless ref($a) eq 'HASH' and ref($a->{tags}) eq 'ARRAY' and defined $a->{token_sha256};
            $agents{$name} = {tags => [@{$a->{tags}}], token_sha256 => $a->{token_sha256},
                user => $a->{user}, enrolled => $a->{enrolled} // 0, tools => [@{$a->{tools} // []}],
                restart => $a->{restart} // 0, auto_update => $a->{auto_update} // 1,
                (defined $a->{machine} ? (machine => $a->{machine}) : ()),
                (defined $a->{project} ? (project => $a->{project}) : ())};
            $by_token{$a->{token_sha256}}++;
        }
    }
    for my $name (sort keys %{$c{agents} // {}}) {
        my $a = $c{agents}{$name};
        die "remote agents: an agent is a name, its tags and the sha256 of its token, '$name'\n"
            unless ref($a) eq 'HASH' and ref($a->{tags}) eq 'ARRAY'
            and defined $a->{token_sha256} and $a->{token_sha256} =~ m/\A[0-9a-f]{64}\z/;
        die "remote agents: two agents have the same token, '$name'\n" if $by_token{$a->{token_sha256}}++;
        die "remote agents: agent '$name' is in the config and in the state\n" if $agents{$name};
        die "remote agents: an agent's name is letters, digits, '.', '_' or '-': '$name'\n"
            unless $name =~ m/\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/;
        my @tags = @{$a->{tags}};
        for my $t (@tags) {
            die "remote agents: a tag is a short lower-case word, '$t'\n"
                unless !ref($t) and $t =~ m/\A[a-z][a-z0-9-]{0,31}\z/;
        }
        my $user = $a->{user};
        die "remote agents: agent '$name' has an account of a bad name\n"
            if defined $user and $user !~ m/\A[A-Za-z0-9][A-Za-z0-9_]{0,95}\z/;
        $agents{$name} = {tags => [@tags], token_sha256 => $a->{token_sha256}, user => $user, enrolled => 0, tools => [], config => 1};
    }
    return bless {
        file    => $file,
        enroll  => \%enroll,
        machines => \%machines,
        agents  => \%agents,
        seen    => {},     # name => last poll time
        busy    => {},     # name => job id
        pollers => [],     # {name, send, deadline} of the held polls, in order
        queue   => [],     # job ids waiting for an agent, in order
        jobs    => {},     # job id => job (queued or assigned)
        tunnels => {},     # request id => tunnel (see "The tunnel")
        tqueue  => [],     # request ids waiting for a host, in order
        tpollers => [],    # {name, account, send, deadline}: the hosts' held polls
        tcancel  => {},    # host name => ids of its requests the agent cancelled, for its next poll
        mail     => {},    # "agent/session/dir" => mailbox (see "The mailboxes")
        started  => {},    # agent name => time it last announced its tools (its start), in memory only
    }, $class;
}

# The web master's own host (see "The internal host"): an agent named _master-<account>, with the tag
# tunnel, that the broker makes in memory when the master asks for its token (host_token). It is never
# saved, never listed for an account, and never takes an exec job. Enrollment cannot make a name with
# a leading "_" (its first character is a letter or a digit), so the two cannot clash.
sub internal_name { my ($account) = @_; return "_master-$account" }

sub host_token {
    my ($self, $account) = @_;
    return {ok => JSON::XS::false(), error => 'an account (its name) is wanted'}
        unless defined $account and !ref($account) and $account =~ m/\A[A-Za-z0-9][A-Za-z0-9_]{0,95}\z/;
    my $name = internal_name($account);
    my $token = _random_token();
    # a new token replaces the old one: the master that asked before is refused from now on
    $self->{agents}{$name} = {tags => ['tunnel'], token_sha256 => Digest::SHA::sha256_hex($token),
        user => $account, enrolled => time, internal => 1, tools => []};
    return {ok => JSON::XS::true(), token => $token, name => $name};
}

# the listener is for the agents, and their enrollment: always on when the broker has one
sub enabled { return 1 }

sub _save {
    my ($self) = @_;
    return unless defined $self->{file};
    my $tmp = "$self->{file}.tmp$$";
    my $ok = open(my $fh, '>', $tmp);
    if ($ok) {
        chmod(0600, $tmp);
        # the internal hosts are never saved: a broker that restarts has none, and the master asks again
        print {$fh} $JSON->encode({enroll => $self->{enroll}, machines => $self->{machines}, agents => {map {($_ => $self->{agents}{$_})}
            grep {defined $self->{agents}{$_}{user} and !$self->{agents}{$_}{internal}} keys %{$self->{agents}}}});
        $ok = close($fh) && rename($tmp, $self->{file});
    }
    die "remote agents: cannot save the state to $self->{file}: $!\n" unless $ok;
    return;
}

sub _random_token {
    my $raw = '';
    open(my $r, '<:raw', '/dev/urandom') or die "remote agents: no random source: $!\n";
    read($r, $raw, 32) == 32 or die "remote agents: no random source\n";
    close($r);
    (my $t = MIME::Base64::encode_base64($raw, '')) =~ tr{+/=}{-_}d;
    return $t;
}

# a new enrollment token for a user (replaces the earlier one of that user): the token, once
sub issue_enroll {
    my ($self, $user) = @_;
    die "remote agents: a user is needed\n" unless defined $user and length $user;
    my $token = _random_token();
    $self->{enroll}{$user} = Digest::SHA::sha256_hex($token);
    $self->_save();
    return $token;
}

# the machine whose token this is, or undef (a machine token is never an agent's token)
sub machine_of_token {
    my ($self, $token) = @_;
    return undef unless defined $token and length $token;
    my $hash = Digest::SHA::sha256_hex($token);
    for my $m (sort keys %{$self->{machines}}) {
        return $m if $self->{machines}{$m}{token_sha256} eq $hash;
    }
    return undef;
}

# a machine of the user with the enrollment token: a new machine token, or a new one for the same
# user's machine of that name (its agents stay); another user's machine of that name is refused
sub enroll_machine {
    my ($self, $token, $machine, $now) = @_;
    $now //= time;
    my $hash = defined $token && length $token ? Digest::SHA::sha256_hex($token) : '';
    my ($user) = grep {length($self->{enroll}{$_}) && $self->{enroll}{$_} eq $hash} sort keys %{$self->{enroll}};
    return {ok => 0, status => 403, error => 'the enrollment token is not any user\'s'} unless defined $user;
    return {ok => 0, status => 400, error => 'a machine name is letters, digits, "." "_" or "-"'}
        unless defined $machine and !ref($machine) and $machine =~ m/\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/;
    my $old = $self->{machines}{$machine};
    return {ok => 0, status => 409, error => "the machine '$machine' is another account's"}
        if $old and $old->{user} ne $user;
    return {ok => 0, status => 409, error => "the name '$machine' is taken by an agent"} if $self->{agents}{$machine};
    my $mtoken = _random_token();
    $self->{machines}{$machine} = {user => $user, token_sha256 => Digest::SHA::sha256_hex($mtoken), enrolled => $now};
    delete $self->{enroll}{$user};
    $self->_save();
    return {ok => 1, token => $mtoken, machine => $machine};
}

# an agent of a machine (its machine token): the user is the machine's. A new name is made; the name
# of an agent of the same user that is offline gets a new token (its tools are announced again); a
# connected one, another user's, an internal one and a configured one are refused
sub enroll_for_machine {
    my ($self, $machine, $name, $tags, $now) = @_;
    $now //= time;
    my $m = $self->{machines}{$machine} or return {ok => 0, status => 403, error => 'the machine is not enrolled'};
    return {ok => 0, status => 400, error => 'a name is letters, digits, "." "_" or "-"'}
        unless defined $name and !ref($name) and $name =~ m/\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/;
    return {ok => 0, status => 400, error => 'the tags are a list of short lower-case words'}
        unless ref($tags) eq 'ARRAY' and @$tags and !grep {ref($_) or !/\A[a-z][a-z0-9-]{0,31}\z/} @$tags;
    my $a = $self->{agents}{$name};
    if ($a) {
        return {ok => 0, status => 409, error => "the name '$name' is taken"}
            unless defined $a->{user} and $a->{user} eq $m->{user} and !$a->{internal} and !$a->{config};
        return {ok => 0, status => 409, error => "the agent '$name' is connected, or was in the last minute: stop it, and try again in a minute"}
            if $self->_online($name, $now);
    }
    my $agent_token = _random_token();
    $self->{agents}{$name} = {tags => [@$tags], token_sha256 => Digest::SHA::sha256_hex($agent_token),
        user => $m->{user}, enrolled => $now, machine => $machine, tools => [],
        (defined $a && defined $a->{project} ? (project => $a->{project}) : ())};
    $self->_save();
    return {ok => 1, token => $agent_token, name => $name, tags => [@$tags]};
}

# the machines of a user: name, when, and the names of its agents
sub machines_of {
    my ($self, $user) = @_;
    return [map {my $m = $_; {name => $m, enrolled => $self->{machines}{$m}{enrolled},
            agents => [sort grep {defined $self->{agents}{$_}{machine} and $self->{agents}{$_}{machine} eq $m
                and $self->{agents}{$_}{user} eq ($user // '')} keys %{$self->{agents}}]}}
        grep {$self->{machines}{$_}{user} eq ($user // '')} sort keys %{$self->{machines}}];
}

# remove a machine of a user and every agent it made (as revoke does for each)
sub revoke_machine {
    my ($self, $user, $name) = @_;
    my $m = $self->{machines}{$name};
    return {ok => 0, error => "no machine '$name' of yours"} unless $m and $m->{user} eq ($user // '');
    for my $a (sort grep {defined $self->{agents}{$_}{machine} and $self->{agents}{$_}{machine} eq $name
            and $self->{agents}{$_}{user} eq $user} keys %{$self->{agents}}) {
        $self->_remove_agent($a);
    }
    delete $self->{machines}{$name};
    $self->_save();
    return {ok => 1};
}

# enroll an agent with a user's token: {ok, token, name, tags} or {ok => 0, status, error}
sub enroll {
    my ($self, $token, $name, $tags, $now) = @_;
    $now //= time;
    my $hash = defined $token && length $token ? Digest::SHA::sha256_hex($token) : '';
    my ($user) = grep {length($self->{enroll}{$_}) && $self->{enroll}{$_} eq $hash} sort keys %{$self->{enroll}};
    return {ok => 0, status => 403, error => 'the enrollment token is not any user\'s'} unless defined $user;
    return {ok => 0, status => 400, error => 'a name is letters, digits, "." "_" or "-"'}
        unless defined $name and !ref($name) and $name =~ m/\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/;
    return {ok => 0, status => 409, error => "the name '$name' is taken"} if $self->{agents}{$name};
    return {ok => 0, status => 400, error => 'the tags are a list of short lower-case words'}
        unless ref($tags) eq 'ARRAY' and @$tags and !grep {ref($_) or !/\A[a-z][a-z0-9-]{0,31}\z/} @$tags;
    my $agent_token = _random_token();
    $self->{agents}{$name} = {tags => [@$tags], token_sha256 => Digest::SHA::sha256_hex($agent_token),
        user => $user, enrolled => $now};
    # the enrollment token is used once: it enrolls this one agent, and a new one is needed for the next
    delete $self->{enroll}{$user};
    $self->_save();
    return {ok => 1, token => $agent_token, name => $name, tags => [@$tags]};
}

# An agent's about (remote_agent.pm about): what the machine has. Known keys only; strings of at most 80 characters of
# [A-Za-z0-9 ._+()/@,:-] (the text reaches a model's prompt); lists of at most 40 items of at most 40 characters; numbers
# for cores and memory; at most 4 KB in all. Returns (about), (undef) for none, or (undef, reason) when refused.
our $ABOUT_WORD = qr{\A[A-Za-z0-9 ._+()/@,:-]{1,80}\z};
our $ABOUT_ITEM = qr{\A[A-Za-z0-9 ._+()/@,:-]{1,40}\z};
our %ABOUT_KEYS = map {($_ => 1)} qw(os arch cpu cores memory_gb gpu programs devices version);

sub check_about {
    my ($a) = @_;
    return (undef) unless defined $a;
    return (undef, 'the about is an object of the known keys') unless ref $a eq 'HASH';
    for my $k (sort keys %$a) {
        return (undef, "the about has no key $k") unless $ABOUT_KEYS{$k};
    }
    my %out;
    for my $k (qw(os arch cpu version)) {
        next unless defined $a->{$k};
        return (undef, "the about $k is a string of letters, digits and . _ + ( ) / \@ , : - (80 at most)")
            if ref $a->{$k} or $a->{$k} !~ $ABOUT_WORD;
        $out{$k} = $a->{$k};
    }
    for my $k (qw(cores memory_gb)) {
        next unless defined $a->{$k};
        return (undef, "the about $k is a whole number") if ref $a->{$k} or $a->{$k} !~ m/\A\d{1,7}\z/;
        $out{$k} = 0 + $a->{$k};
    }
    for my $k (qw(gpu programs devices)) {
        next unless defined $a->{$k};
        return (undef, "the about $k is a list") unless ref $a->{$k} eq 'ARRAY';
        return (undef, "the about $k has more than 40 items") if @{$a->{$k}} > 40;
        for my $item (@{$a->{$k}}) {
            return (undef, "the about $k has an item of letters, digits and . _ + ( ) / \@ , : - (40 at most)")
                if ref $item or !defined $item or $item !~ $ABOUT_ITEM;
        }
        $out{$k} = [@{$a->{$k}}];
    }
    return (undef, 'the about is more than 4 KB') if length($JSON->encode(\%out)) > 4096;
    return (%out ? \%out : undef);
}

# the agents a user enrolled: name, tags, when, and online (1 when it has a poll held or polled lately)
sub agents_of {
    my ($self, $user) = @_;
    my $now = time;
    return [map {{name => $_, tags => [@{$self->{agents}{$_}{tags}}], enrolled => $self->{agents}{$_}{enrolled},
            online => ($self->_online($_, $now) ? 1 : 0), started => ($self->{started}{$_} // 0),
            restart => ($self->{agents}{$_}{restart} // 0), auto_update => ($self->{agents}{$_}{auto_update} // 1),
            (defined $self->{agents}{$_}{machine} ? (machine => $self->{agents}{$_}{machine}) : (machine => undef)),
            (defined $self->{agents}{$_}{project} ? (project => $self->{agents}{$_}{project}) : (project => undef)),
            (defined $self->{agents}{$_}{about} ? (about => $self->{agents}{$_}{about}) : (about => undef))}}
        grep {defined $self->{agents}{$_}{user} and $self->{agents}{$_}{user} eq ($user // '')
            and !$self->{agents}{$_}{internal}} sort keys %{$self->{agents}}];
}

# remove an agent of a user: its token stops working, its held poll and its job are ended
sub revoke {
    my ($self, $user, $name) = @_;
    my $a = $self->{agents}{$name};
    return {ok => 0, error => "no agent '$name' of yours"}
        unless $a and defined $a->{user} and $a->{user} eq ($user // '') and !$a->{internal};
    $self->_remove_agent($name);
    $self->_save();
    return {ok => 1};
}

sub _remove_agent {
    my ($self, $name) = @_;
    delete $self->{agents}{$name};
    @{$self->{pollers}} = grep {$_->{name} ne $name ? 1 : do {$_->{send}->(204, ''); 0}} @{$self->{pollers}};
    my $id = $self->{busy}{$name};
    $self->_finish($self->{jobs}{$id}, {ok => JSON::XS::false(), error => 'the agent was revoked'})
        if defined $id and $self->{jobs}{$id};
    return;
}


# the name of the agent whose token this is, or undef
sub agent_of_token {
    my ($self, $token) = @_;
    return undef unless defined $token and length $token;
    my $hash = Digest::SHA::sha256_hex($token);
    for my $name (sort keys %{$self->{agents}}) {
        return $name if $self->{agents}{$name}{token_sha256} eq $hash;
    }
    return undef;
}

# an agent takes a job of an account only when it was enrolled by that account, and it has the
# job's tags (the owner check: an agent of one account never runs the projects of another)
sub _eligible {
    my ($self, $name, $job) = @_;
    my $a = $self->{agents}{$name} or return 0;
    return 0 if $a->{internal};   # the master's host takes model requests only (see host_token)
    return 0 unless defined $a->{user} and defined $job->{account} and $a->{user} eq $job->{account};
    return 0 if defined $job->{want} and $job->{want} ne $name;
    return _has_tags($a->{tags}, $job->{tags});
}

sub _has_tags {
    my ($have, $need) = @_;
    my %h = map {($_ => 1)} @$have;
    return !grep {!$h{$_}} @$need;
}

# one request of the agent listener: $req = {method, path, headers (lower-case names), body};
# $send->($status, $body) answers it (now, or later for a held poll)
sub http {
    my ($self, $req, $send, $now) = @_;
    $now //= time;
    my $method = $req->{method} // '';
    my $path = $req->{path} // '';
    if ($method eq 'POST' and $path eq '/agents/enroll') {
        my $r = eval {$JSON->decode($req->{body} // '')};
        return $send->(400, _err('an enrollment is {"token", "name", "tags"} or {"token", "machine"}')) unless ref($r) eq 'HASH';
        my $e;
        if (defined $r->{machine}) {
            $e = $self->enroll_machine($r->{token}, $r->{machine}, $now);
            return $send->($e->{status} // 200, $e->{ok} ? $JSON->encode({ok => JSON::XS::true(), token => $e->{token},
                machine => $e->{machine}}) : _err($e->{error}));
        }
        my $m = $self->machine_of_token($r->{token});
        $e = defined $m ? $self->enroll_for_machine($m, $r->{name}, $r->{tags}, $now)
            : $self->enroll($r->{token}, $r->{name}, $r->{tags}, $now);
        return $send->($e->{status} // 200, $e->{ok} ? $JSON->encode({ok => JSON::XS::true(), token => $e->{token},
            name => $e->{name}, tags => $e->{tags}}) : _err($e->{error}));
    }
    my $h = $req->{headers} // {};
    my ($token) = (($h->{authorization} // '') =~ m/\ABearer ([A-Za-z0-9_-]{16,128})\z/);
    my $name = $self->agent_of_token($token);
    return $send->(403, _err('forbidden')) unless defined $name;
    # is this token still an agent's? (a start with a machine file asks before it reuses agent.json); no sign of life
    return $send->(200, $JSON->encode({ok => JSON::XS::true(), name => $name})) if $method eq 'GET' and $path eq '/agents/me';
    $self->{seen}{$name} = $now;
    return $self->_tunnel_http($name, $req, $send, $now) if $path =~ m{\A/agents/tunnel(?:[/?]|\z)};
    return $self->_mail_http($name, $req, $send, $now) if $path =~ m{\A/agents/mail/};
    if ($method eq 'GET' and $path eq '/agents/poll') {
        return $send->(409, _err('the agent has a job already')) if $self->{busy}{$name};
        # an earlier poll of the same agent is answered as done
        for my $p (grep {$_->{name} eq $name} @{$self->{pollers}}) {
            $p->{send}->(204, '');
        }
        @{$self->{pollers}} = grep {$_->{name} ne $name} @{$self->{pollers}};
        push @{$self->{pollers}}, {name => $name, send => $send, deadline => $now + $POLL_WAIT};
        $self->_match($now);
        return;
    }
    if ($method eq 'POST' and $path eq '/agents/tools') {
        my $r = eval {$JSON->decode($req->{body} // '')};
        return $send->(400, _err('the tools are {"tools": [{"name", "description", "params"}, ...]}'))
            unless ref($r) eq 'HASH' and ref($r->{tools}) eq 'ARRAY';
        my $tools = eval { remote_tools::check_public($r->{tools}) };
        return $send->(400, _err(($@ || 'the tools are refused') =~ s/\n//r)) unless $tools;
        # the project the agent is bound to (its checkout): optional, validated, cleared by a start without one
        my $project = $r->{project};
        return $send->(400, _err('the project is a name of letters, digits, "." "_" or "-"'))
            if defined $project and (ref($project) or $project !~ m/\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/);
        # what the machine has: optional, checked, cleared by a start without one
        my ($about, $why) = check_about($r->{about});
        return $send->(400, _err($why)) if defined $why;
        # restart: 0 (none), 1 (restart, detached) or 2 (restart and update), kept as announced (absent: 0);
        # auto_update: false when the agent is not updated by the server (absent: true)
        my $restart = $r->{restart} // 0;
        return $send->(400, _err('restart is 0, 1 or 2')) if ref($restart) or $restart !~ m/\A[012]\z/;
        return $send->(400, _err('auto_update is true or false'))
            if exists $r->{auto_update} and !(JSON::XS::is_bool($r->{auto_update}) or $r->{auto_update} =~ m/\A[01]\z/);
        $self->{agents}{$name}{restart} = $restart + 0;
        $self->{agents}{$name}{auto_update} = (exists $r->{auto_update} and !$r->{auto_update}) ? 0 : 1;
        $self->{agents}{$name}{tools} = $tools;
        $self->{agents}{$name}{project} = $project;
        $self->{agents}{$name}{about} = $about;
        # the agent announces its tools at each start: the time of the announcement is its start (the master
        # checks it, see "A lost agent" in the README)
        $self->{started}{$name} = $now;
        # the sessions of its last start are over: their mailboxes close now (their readers, the master's pages,
        # hear it at once). The control mailbox stays, and so does a mailbox no start of the agent has touched.
        for my $key (sort keys %{$self->{mail}}) {
            my ($ag, $ses) = split m{/}, $key;
            next unless defined $ses and $ag eq $name and $ses ne '_ctl';
            my $m = $self->{mail}{$key};
            next unless $m->{agent_seen} and !$m->{closed};
            $m->{closed} = 1;
            $self->_mail_readers($key, $m);
        }
        $self->_save;
        return $send->(200, $JSON->encode({ok => JSON::XS::true(), tools => scalar @$tools}));
    }
    if ($method eq 'POST' and $path =~ m{\A/agents/result/([0-9a-f]{24})\z}) {
        my $id = $1;
        my $job = $self->{jobs}{$id};
        return $send->(404, _err('no such job')) unless $job and $job->{state} eq 'assigned' and $job->{agent} eq $name;
        my $r = eval {$JSON->decode($req->{body} // '')};
        return $send->(400, _err('a result is {"exit": N, "output": base64}'))
            unless ref($r) eq 'HASH' and defined $r->{exit} and $r->{exit} =~ m/\A-?\d+\z/;
        my $out = defined $r->{output} ? (eval {MIME::Base64::decode_base64($r->{output})} // '') : '';
        $out = substr($out, 0, $MAX_OUT)."\n[output cut]\n" if length($out) > $MAX_OUT;
        $self->_finish($job, {ok => JSON::XS::true(), exit => $r->{exit} + 0, output => $out});
        $send->(200, $JSON->encode({ok => JSON::XS::true()}));
        $self->_match($now);
        return;
    }
    return $send->(404, _err('no such path'));
}

# a job for an agent with these tags: $done->($result) when it is answered, refused or late
# returns nothing; a job that cannot run now is answered at once
sub submit {
    my ($self, %j) = @_;
    my $now = $j{now} // time;
    my $need = $j{tags} // [];
    my $done = $j{done};
    my $account = $j{account} // '';
    my $want = $j{agent};   # a call of a typed tool names its agent
    my $probe = {account => $account, tags => $need, want => $want};
    my @able = grep {$self->_eligible($_, $probe)} sort keys %{$self->{agents}};
    if (!@able) {
        my $error = defined $want
            ? "no agent named $want of $account is enrolled"
            : "no agent of $account with the tags (@$need) is configured";
        $done->({ok => JSON::XS::false(), error => $error});
        return;
    }
    my @online = grep {$self->_online($_, $now)} @able;
    if (!@online) {
        my $error = defined $want
            ? "the agent $want is not connected"
            : "no agent of $account with the tags (@$need) is connected";
        $done->({ok => JSON::XS::false(), error => $error});
        return;
    }
    my $id = join('', map {sprintf('%02x', int(rand(256)))} 1 .. 12);
    my $job = {id => $id, project => $j{project}, account => $account, tags => [@$need], argv => $j{argv},
        tool => $j{tool}, arguments => $j{arguments}, want => $want,
        timeout => $j{timeout} // 120, state => 'queued', submitted => $now, done => $done};
    $self->{jobs}{$id} = $job;
    push @{$self->{queue}}, $id;
    $self->_match($now);
    return $id;
}

# an agent that has a poll held, or polled lately
sub _online {
    my ($self, $name, $now) = @_;
    return 1 if grep {$_->{name} eq $name} @{$self->{pollers}};
    return ($self->{seen}{$name} // 0) >= $now - $ONLINE;
}

# the queued jobs go to the held polls of agents that are free and have their tags
sub _match {
    my ($self, $now) = @_;
    my @queue = @{$self->{queue}};
    for my $id (@queue) {
        my $job = $self->{jobs}{$id} or next;
        my ($p) = grep {!$self->{busy}{$_->{name}} && $self->_eligible($_->{name}, $job)} @{$self->{pollers}};
        next unless $p;
        $self->_assign($job, $p, $now);
    }
    return;
}

sub _assign {
    my ($self, $job, $p, $now) = @_;
    @{$self->{queue}} = grep {$_ ne $job->{id}} @{$self->{queue}};
    @{$self->{pollers}} = grep {$_ != $p} @{$self->{pollers}};
    $job->{state} = 'assigned';
    $job->{agent} = $p->{name};
    $job->{deadline} = $now + $job->{timeout} + $GRACE;
    $self->{busy}{$p->{name}} = $job->{id};
    my %what = defined $job->{tool} ? (tool => $job->{tool}, arguments => $job->{arguments})
        : (argv => $job->{argv});
    $p->{send}->(200, $JSON->encode({id => $job->{id}, project => $job->{project},
        timeout => $job->{timeout}, %what}));
    return;
}

# the typed tools of an account's agents, for the chat: name, connected or not, its tools
sub tools_of {
    my ($self, $account, $now) = @_;
    $now //= time;
    return [map {{name => $_, online => ($self->_online($_, $now) ? JSON::XS::true() : JSON::XS::false()),
        tools => [@{$self->{agents}{$_}{tools} // []}]}}
        grep {defined $self->{agents}{$_}{user} and $self->{agents}{$_}{user} eq $account and !$self->{agents}{$_}{internal}}
        sort keys %{$self->{agents}}];
}

# the public form of one of an account's agent's tools, or the reason there is none
sub tool_of {
    my ($self, $account, $agent, $tool) = @_;
    my $a = $self->{agents}{$agent};
    return (undef, "no agent named $agent of $account is enrolled")
        unless $a and defined $a->{user} and $a->{user} eq $account and !$a->{internal};
    my ($spec) = grep {$_->{name} eq $tool} @{$a->{tools} // []};
    return (undef, "the agent $agent has no tool $tool (its tools: "
        .(join(', ', map {$_->{name}} @{$a->{tools} // []}) || 'none').")") unless $spec;
    return ($spec, undef);
}


sub _finish {
    my ($self, $job, $res) = @_;
    delete $self->{jobs}{$job->{id}};
    delete $self->{busy}{$job->{agent}} if defined $job->{agent} and ($self->{busy}{$job->{agent}} // '') eq $job->{id};
    $job->{state} = 'done';
    $job->{done}->($res) if $job->{done};
    return;
}

# the time passes: held polls end (204), jobs that waited too long are refused, an agent that
# does not answer loses its job
sub tick {
    my ($self, $now) = @_;
    $now //= time;
    $self->_tunnel_tick($now);
    for my $p (grep {$_->{deadline} <= $now} @{$self->{pollers}}) {
        $p->{send}->(204, '');
    }
    @{$self->{pollers}} = grep {$_->{deadline} > $now} @{$self->{pollers}};
    for my $id (@{[@{$self->{queue}}]}) {
        my $job = $self->{jobs}{$id} or next;
        next unless $now - $job->{submitted} >= $JOB_WAIT;
        @{$self->{queue}} = grep {$_ ne $id} @{$self->{queue}};
        delete $self->{jobs}{$id};
        $job->{done}->({ok => JSON::XS::false(), error => "no agent took the job in $JOB_WAIT s"}) if $job->{done};
    }
    for my $job (grep {$_->{state} eq 'assigned' and $_->{deadline} <= $now} values %{$self->{jobs}}) {
        $self->_finish($job, {ok => JSON::XS::false(), error => "the agent did not answer in time"});
    }
    $self->_match($now);
    return;
}

sub _err { my ($msg) = @_; return $JSON->encode({ok => JSON::XS::false(), error => $msg}) }

# ---------------------------------------------------------------------------------------------
# The tunnel. An agent (a chat on a device) makes a model request to /v1/... ; a host of the same
# account (an enrolled agent with the tag "tunnel", the machine with the key) takes it on its held
# poll, calls the provider and streams the answer back in pieces. The agent reads the answer by
# byte offset on a held GET. Nothing is kept of a request once its agent has read the end.
#
#   POST   /agents/tunnel               (agent) {"method", "path", "headers": {...}, "body"} -> {"id"}
#   GET    /agents/tunnel/poll          (host)  held; 200 with the request, 204 when none came
#   POST   /agents/tunnel/<id>/data     (host)  {"data": base64} the next piece of the answer,
#                                               or {"done": 1, "status": N, "headers": {...}, "error"}
#                                               410 when the request is gone (its agent cancelled it)
#   GET    /agents/tunnel/<id>?from=N   (agent) held; 200 {"data": base64 from N, "next", "done",
#                                               "status", "headers", "error"}, 204 when nothing came
#   DELETE /agents/tunnel/<id>          (agent) cancel: the host is told on its poll, {"cancel": [ids]},
#                                               and stops the provider's request
# ---------------------------------------------------------------------------------------------

sub _is_host {
    my ($self, $name) = @_;
    return 0 unless $self->{agents}{$name};
    return _has_tags($self->{agents}{$name}{tags}, ['tunnel']);
}

sub _host_online {
    my ($self, $account, $now) = @_;
    for my $n (sort keys %{$self->{agents}}) {
        next unless $self->_is_host($n) and defined $self->{agents}{$n}{user} and $self->{agents}{$n}{user} eq $account;
        return 1 if grep {$_->{name} eq $n} @{$self->{tpollers}};
        return 1 if ($self->{seen}{$n} // 0) >= $now - $ONLINE;
    }
    return 0;
}

sub _tunnel_http {
    my ($self, $name, $req, $send, $now) = @_;
    my $method = $req->{method} // '';
    my $path = $req->{path} // '';
    my $account = $self->{agents}{$name}{user};
    my ($query) = $path =~ m/\?(.*)\z/;
    my $bare = $path =~ s/\?.*\z//r;
    if ($method eq 'POST' and $bare eq '/agents/tunnel') {
        return $send->(403, _err('the agent has no account')) unless defined $account;
        my $r = eval {$JSON->decode($req->{body} // '')};
        return $send->(400, _err('a request is {"method", "path", "headers", "body"}')) unless ref($r) eq 'HASH';
        my $m = $r->{method} // '';
        return $send->(400, _err('the method is GET or POST')) unless $m eq 'GET' or $m eq 'POST';
        my $p = $r->{path} // '';
        return $send->(400, _err('the path is /v1/...'))
            unless !ref($p) and $p =~ m{\A/v1/[A-Za-z0-9._~/-]{1,200}\z} and $p !~ m{\.\.};
        my $body = $r->{body} // '';
        return $send->(400, _err('the body is a string')) if ref($body);
        return $send->(413, _err('the body is too big')) if length($body) > $TUNNEL_BODY;
        my %h;
        my $hs = ref($r->{headers}) eq 'HASH' ? $r->{headers} : {};
        for my $k (keys %$hs) {
            my $lk = lc $k;
            next unless $TUNNEL_HEADER{$lk} and defined $hs->{$k} and !ref($hs->{$k}) and length($hs->{$k}) <= 256;
            $h{$lk} = $hs->{$k};
        }
        return $send->(503, _err("no host of your account is connected")) unless $self->_host_online($account, $now);
        my $id = join('', map {sprintf('%02x', int(rand(256)))} 1 .. 12);
        $self->{tunnels}{$id} = {id => $id, owner => $name, account => $account, state => 'queued',
            method => $m, path => $p, headers => \%h, body => $body, buf => '', readers => [],
            created => $now, last => $now};
        push @{$self->{tqueue}}, $id;
        $send->(200, $JSON->encode({ok => JSON::XS::true(), id => $id}));
        $self->_tmatch($now);
        return;
    }
    if ($method eq 'GET' and $bare eq '/agents/tunnel/poll') {
        return $send->(403, _err('this agent is not a host (its tags have no tunnel)')) unless $self->_is_host($name);
        return $send->(403, _err('the host has no account')) unless defined $account;
        if (@{$self->{tcancel}{$name} // []}) {
            my $ids = delete $self->{tcancel}{$name};
            return $send->(200, $JSON->encode({cancel => $ids}));
        }
        @{$self->{tpollers}} = grep {$_->{name} ne $name ? 1 : do {$_->{send}->(204, ''); 0}} @{$self->{tpollers}};
        push @{$self->{tpollers}}, {name => $name, account => $account, send => $send, deadline => $now + $POLL_WAIT};
        $self->_tmatch($now);
        return;
    }
    if ($bare =~ m{\A/agents/tunnel/([0-9a-f]{24})(/data)?\z}) {
        my ($id, $data) = ($1, $2);
        my $t = $self->{tunnels}{$id};
        if ($method eq 'DELETE' and !$data) {
            return $send->(404, _err('no such request')) unless $t and $t->{owner} eq $name;
            my $host = ($t->{state} // '') eq 'taken' ? $t->{host} : undef;
            $self->_tend($t, 499, 'cancelled by the agent', $now);
            if (defined $host) {
                push @{$self->{tcancel}{$host}}, $id;
                $self->_tcancels($host);
            }
            return $send->(200, $JSON->encode({ok => JSON::XS::true()}));
        }
        if ($method eq 'POST' and $data) {
            return $send->(410, _err('the request is gone')) unless $t and ($t->{state} // '') eq 'taken'
                and defined $t->{host} and $t->{host} eq $name;
            my $r = eval {$JSON->decode($req->{body} // '')};
            return $send->(400, _err('a piece is {"data": base64} and the end {"done": 1, "status": N}'))
                unless ref($r) eq 'HASH';
            $t->{last} = $now;
            if (defined $r->{data}) {
                return $send->(400, _err('the piece is base64'))
                    unless !ref($r->{data}) and $r->{data} =~ m{\A[A-Za-z0-9+/]*=*\z};
                my $piece = MIME::Base64::decode_base64($r->{data});
                if (length($t->{buf}) + length($piece) > $TUNNEL_MAX) {
                    $self->_tend($t, 502, 'the answer is too big', $now);
                    return $send->(413, _err('the answer is too big'));
                }
                $t->{buf} .= $piece;
                $self->_treaders($t, $now);
                return $send->(200, $JSON->encode({ok => JSON::XS::true()}));
            }
            if ($r->{done}) {
                my $status = $r->{status} // 200;
                return $send->(400, _err('the status is a number')) unless $status =~ m/\A\d{3}\z/;
                my %rh;
                my $hh = ref($r->{headers}) eq 'HASH' ? $r->{headers} : {};
                for my $k (keys %$hh) {
                    my $v = $hh->{$k};
                    # the headers an agent uses: rate limits and retry hints, nothing else
                    next unless lc($k) =~ m/\A(?:retry-after|x-ratelimit-[a-z-]+|anthropic-ratelimit-[a-z-]+)\z/;
                    $rh{lc $k} = $v if !ref($v) and defined $v and length($v) <= 256;
                }
                my $error = ref($r->{error}) ? undef : $r->{error};
                $t->{headers} = \%rh;
                $self->_tend($t, $status + 0, $error, $now);
                return $send->(200, $JSON->encode({ok => JSON::XS::true()}));
            }
            return $send->(400, _err('a piece is {"data": base64} and the end {"done": 1, "status": N}'));
        }
        if ($method eq 'GET' and !$data) {
            return $send->(404, _err('no such request')) unless $t and $t->{owner} eq $name;
            my $from = ($query // '') =~ m/(?:\A|&)from=(\d{1,12})(?:&|\z)/ ? $1 + 0 : 0;
            push @{$t->{readers}}, {from => $from, send => $send, deadline => $now + $POLL_WAIT};
            $self->_treaders($t, $now);
            return;
        }
    }
    return $send->(404, _err('no such path'));
}

# ---------------------------------------------------------------------------------------------
# The mailboxes. A chat on a device (its agent) talks to the page through two byte streams per
# session: "down" (the chat's output, written by the agent) and "up" (the page's input, written by a
# host of the agent's account). A reader asks from its byte offset: the offset tells the hub what it
# has read, so the bytes before it are dropped. A writer may close its stream (the end).
#
#   POST /agents/mail/<agent>/<session>/<dir>        {"data": base64} or {"close": 1}  -> {"next"}
#   GET  /agents/mail/<agent>/<session>/<dir>?from=N held; 200 {"data", "next", "closed"}, 204 when
#                                                    nothing came; 410 when N is before what is kept
#
# dir "down": the agent writes, a host of its account reads. dir "up": a host writes, the agent reads.
# ---------------------------------------------------------------------------------------------

sub _mail_http {
    my ($self, $name, $req, $send, $now) = @_;
    my $method = $req->{method} // '';
    my ($bare, $query) = split /\?/, ($req->{path} // ''), 2;
    return $send->(404, _err('no such path'))
        unless $bare =~ m{\A/agents/mail/([A-Za-z0-9][A-Za-z0-9._-]{0,62})/([A-Za-z0-9_][A-Za-z0-9_.-]{0,63})/(up|down)\z};
    my ($agent, $session, $dir) = ($1, $2, $3);
    my $a = $self->{agents}{$agent};
    return $send->(404, _err('no such agent')) unless $a and defined $a->{user};
    my $account = $a->{user};
    my $me_agent = $name eq $agent;
    my $me_host = $self->_is_host($name) && defined $self->{agents}{$name}{user} && $self->{agents}{$name}{user} eq $account;
    my $writer_ok = $dir eq 'down' ? $me_agent : $me_host;
    my $reader_ok = $dir eq 'down' ? $me_host : $me_agent;
    my $key = "$agent/$session/$dir";
    return $send->(403, _err('not a writer of this mailbox')) if $method eq 'POST' and !$writer_ok;
    return $send->(403, _err('not a reader of this mailbox')) if $method eq 'GET' and !$reader_ok;
    my $m = $self->{mail}{$key} //= {base => 0, buf => '', closed => 0, readers => [], last => $now};
    $m->{last} = $now;
    $m->{agent_seen} = 1 if $me_agent;   # the agent has read from or written to it (its start closes it, see tools)
    if ($method eq 'POST') {
        return $send->(410, _err('the mailbox is closed')) if $m->{closed};
        my $r = eval {$JSON->decode($req->{body} // '')};
        return $send->(400, _err('a write is {"data": base64} or {"close": 1}')) unless ref($r) eq 'HASH';
        if ($r->{close}) {
            $m->{closed} = 1;
        } else {
            return $send->(400, _err('the data is base64'))
                unless !ref($r->{data}) and defined $r->{data} and $r->{data} =~ m{\A[A-Za-z0-9+/]*=*\z};
            my $piece = MIME::Base64::decode_base64($r->{data});
            return $send->(413, _err('the mailbox is full'))
                if length($m->{buf}) + length($piece) > $MAIL_MAX;
            $m->{buf} .= $piece;
        }
        $self->_mail_readers($key, $m);
        return $send->(200, $JSON->encode({ok => JSON::XS::true(), next => $m->{base} + length($m->{buf})}));
    }
    if ($method eq 'GET') {
        # no offset: from what is kept (a reader that starts now, e.g. a restarted agent's control reader)
        my $from = ($query // '') =~ m/(?:\A|&)from=(\d{1,12})(?:&|\z)/ ? $1 + 0 : $m->{base};
        return $send->(410, _err('the bytes before that are read and gone')) if $from < $m->{base};
        # an offset past the end: the hub has lost what the reader had (a restart), so the reader starts again
        return $send->(410, _err('the bytes after that are not kept')) if $from > $m->{base} + length($m->{buf});
        # the bytes before the offset are read: dropped
        my $drop = $from - $m->{base};
        if ($drop > 0) {
            $drop = length($m->{buf}) if $drop > length($m->{buf});
            substr($m->{buf}, 0, $drop, '');
            $m->{base} += $drop;
        }
        push @{$m->{readers}}, {from => $from, send => $send, deadline => $now + $POLL_WAIT};
        $self->_mail_readers($key, $m);
        return;
    }
    return $send->(404, _err('no such path'));
}

# answer the readers that have something (bytes past their offset, or the close)
sub _mail_readers {
    my ($self, $key, $m) = @_;
    my $total = $m->{base} + length($m->{buf});
    my @left;
    for my $r (@{$m->{readers}}) {
        if ($m->{closed} or $total > $r->{from}) {
            my $from = $r->{from} < $m->{base} ? $m->{base} : $r->{from};
            my $piece = $from < $total ? substr($m->{buf}, $from - $m->{base}) : '';
            $r->{send}->(200, $JSON->encode({ok => JSON::XS::true(), data => MIME::Base64::encode_base64($piece, ''),
                next => $total, closed => ($m->{closed} ? JSON::XS::true() : JSON::XS::false())}));
        } else {
            push @left, $r;
        }
    }
    $m->{readers} = \@left;
    return;
}

# a host takes the queued requests of its account, one per held poll
sub _tmatch {
    my ($self, $now) = @_;
    for my $id (@{[@{$self->{tqueue}}]}) {
        my $t = $self->{tunnels}{$id} or next;
        my ($p) = grep {$_->{account} eq $t->{account}} @{$self->{tpollers}};
        next unless $p;
        @{$self->{tqueue}} = grep {$_ ne $id} @{$self->{tqueue}};
        @{$self->{tpollers}} = grep {$_ != $p} @{$self->{tpollers}};
        $t->{state} = 'taken';
        $t->{host} = $p->{name};
        $t->{last} = $now;
        $p->{send}->(200, $JSON->encode({id => $id, method => $t->{method}, path => $t->{path},
            headers => $t->{headers}, body => $t->{body}}));
    }
    return;
}

# the cancels of a host's requests go out on its held poll (or on its next one)
sub _tcancels {
    my ($self, $host) = @_;
    my $ids = $self->{tcancel}{$host};
    return unless $ids and @$ids;
    my ($p) = grep {$_->{name} eq $host} @{$self->{tpollers}};
    return unless $p;
    @{$self->{tpollers}} = grep {$_ != $p} @{$self->{tpollers}};
    delete $self->{tcancel}{$host};
    $p->{send}->(200, $JSON->encode({cancel => [@$ids]}));
    return;
}

# the request is over: its status, headers and error; its readers are answered at once
sub _tend {
    my ($self, $t, $status, $error, $now) = @_;
    return if ($t->{state} // '') eq 'done';
    @{$self->{tqueue}} = grep {$_ ne $t->{id}} @{$self->{tqueue}};
    $t->{state} = 'done';
    $t->{status} = $status;
    $t->{error} = $error;
    $t->{ended} = $now;
    $t->{headers} //= {};
    $t->{body} = '';
    $self->_treaders($t, $now);
    return;
}

# answer the readers that have something: a piece past their offset, or the end
sub _treaders {
    my ($self, $t, $now) = @_;
    my $total = length($t->{buf});
    my @left;
    for my $r (@{$t->{readers}}) {
        if (($t->{state} // '') eq 'done' or $total > $r->{from}) {
            my $piece = $r->{from} < $total ? substr($t->{buf}, $r->{from}) : '';
            my $done = ($t->{state} // '') eq 'done';
            $r->{send}->(200, $JSON->encode({ok => JSON::XS::true(), data => MIME::Base64::encode_base64($piece, ''),
                next => $total, done => ($done ? JSON::XS::true() : JSON::XS::false()),
                ($done ? (status => $t->{status}, headers => $t->{headers}, error => $t->{error}) : ())}));
            $t->{handed} = 1 if $done;
        } else {
            push @left, $r;
        }
    }
    $t->{readers} = \@left;
    delete $self->{tunnels}{$t->{id}} if $t->{handed} and !@left;
    return;
}

# the time passes for the tunnel: held polls and reads end (204), a request no host took is ended,
# a host that goes silent ends its request, an ended request nobody read is dropped
sub _tunnel_tick {
    my ($self, $now) = @_;
    for my $key (sort keys %{$self->{mail}}) {
        my $m = $self->{mail}{$key};
        for my $r (grep {$_->{deadline} <= $now} @{$m->{readers}}) {
            $r->{send}->(204, '');
        }
        $m->{readers} = [grep {$_->{deadline} > $now} @{$m->{readers}}];
        delete $self->{mail}{$key} if !@{$m->{readers}} and !length($m->{buf}) and $now - $m->{last} >= $MAIL_IDLE;
    }
    for my $p (grep {$_->{deadline} <= $now} @{$self->{tpollers}}) {
        $p->{send}->(204, '');
    }
    @{$self->{tpollers}} = grep {$_->{deadline} > $now} @{$self->{tpollers}};
    for my $t (values %{$self->{tunnels}}) {
        for my $r (grep {$_->{deadline} <= $now} @{$t->{readers}}) {
            $r->{send}->(204, '');
        }
        $t->{readers} = [grep {$_->{deadline} > $now} @{$t->{readers}}];
        if (($t->{state} // '') eq 'queued' and $now - $t->{created} >= $TUNNEL_WAIT) {
            $self->_tend($t, 504, "no host took the request in $TUNNEL_WAIT s", $now);
        } elsif (($t->{state} // '') eq 'taken' and $now - $t->{last} >= $TUNNEL_IDLE) {
            $self->_tend($t, 504, "the host did not answer in $TUNNEL_IDLE s", $now);
        } elsif (($t->{state} // '') eq 'done' and $now - $t->{ended} >= $TUNNEL_KEEP and !@{$t->{readers}}) {
            delete $self->{tunnels}{$t->{id}};
        }
    }
    $self->_tmatch($now);
    return;
}

1;
