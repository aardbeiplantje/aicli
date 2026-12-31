#!/bin/bash
#
# Run this machine's agent for a directory: ai.pl --agent in one of the pod images, through
# pods/run.sh. The agent asks the broker for the jobs whose tags it has, runs them in the
# directory, and takes the chats of its account on the project bound to the directory.
#
# Once per machine (the enrollment token is used once, and makes the machine):
#   agent.sh --enroll TOKEN --broker URL        in any directory: enrolls the machine and starts
#                                               the agent there (the web page: new enrollment token)
# Then in any directory, each start:
#   agent.sh                                    the agent of this directory
#   agent.sh -d [...]                           detached: the container restarts by itself
#   agent.sh --project NAME                     this directory is the checkout of the project NAME (kept); without
#                                               it, of the project with the directory's name (aicli.git: aicli)
#   agent.sh --no-project                       forget the NAME: the directory's name again
#   agent.sh --stop                             stop and remove this directory's container
#   agent.sh --no-auto-update | --auto-update   the server updates this directory's agent by itself (on, the
#                                               default) or not (kept for the directory)
#   agent.sh -h                                 this text
#
#   --name NAME, --tags LIST                    the directory's agent (the name is kept from its first start;
#                                               the tags default to "regular" for bash, else the image's name)
#   --bash (default) --rocm --dev --arduino --espidf --android   the image (pods/run.sh)
#   --serial --usb --rtlsdr --nrf-sniffer --bluetooth, their --no- forms, --build --update,
#   --ssh-agent --no-ssh-agent                      passed to pods/run.sh
#   anything else                                   passed to ai.pl, after --agent
#
# Options come in any order. The directory is WORKSPACE, else the current one.
#
# Nothing of your home directory is mounted in a container: of the host an agent gets its directory only.
#
# The machine's credential (machine.json, ai.pl --machine-file) is in a docker volume of its own,
# aicli-agent-machine (AGENT_MACHINE_VOLUME overrides it), mounted only in the enrollment step. A machine.json
# that an older version kept in the host's config directory is moved into it at the next start.
#
# Files. The host keeps ${AICLI_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/aicli} (mode 0700), for this script only:
#   dirs/<id>/name      the directory's agent name (made at its first start)
#   dirs/<id>/project   the project given with --project, if any
#   dirs/<id>/version   the commit and the image of the last update of this directory's agent (see "Restarts")
#   src/                this script's own clone of the project (made at the first update; see "Restarts")
# The containers keep the agents' state in one home volume per image: aicli-agent-<flavor> (AGENT_VOLUME
# overrides it). Each directory's state is AI_DIR=/home/agent/.aicli/agents/<id> in it. <id> is the
# directory's name and a short hash of its full path, so two directories of one name never share an agent.
#
# Each start has two steps. (1) A short container with the machine's volume at /machine enrolls this
# directory's agent (once) and exits. (2) The agent runs without the machine file and without the enrollment
# token: the chat that drives it must not get the machine's credential.
#
# Restarts. The agent can ask for one (the chat's restart_agent tool): ai.pl --agent then exits with 75 after
# its running job, and in the foreground this script starts it again with the same arguments and environment
# (the old container is gone first, at most 15 s; an agent that ran less than 10 s waits 10 s first, see
# AGENT_RESTART_QUICK). With an update (the chat's tool with update yes) the agent exits with 76: this script
# first fetches the newest commit of the project into its own clone ($cfg/src; the address is AICLI_REPO or
# the default of pods/docker-bake.hcl), builds the image of this flavor from that commit (AICLI_REF), and runs
# that clone's agent.sh with the original arguments (without --build, --update and the enrollment token).
# Any failure of an update is one line on stderr, and the agent is started again as it was. ctrl-C or TERM
# ends this script, never restarts it. Detached (-d) there is no loop and no update: docker's restart policy
# starts the container again with its old image. The enrollment step is not restarted.
#
# Every start uses a private copy of pods/ and this script, made when the start begins (a private directory,
# removed at the end): the agent's directory may be, or contain, this checkout, so a file the agent changes
# is never run by this script.
#
# By default there is no bluetooth and no ssh-agent: the chat drives this agent, so your ssh keys are shared
# only with --ssh-agent, and the host's bluetooth only with --bluetooth.
#
# Needs docker, and a directory you can write in (not /, not your home directory). Output: one line.
#
set -euo pipefail

die() {
    echo "agent.sh: $*" >&2
    exit 1
}

# the private copy (made by main, removed by the EXIT trap after main has returned: a global)
priv=""

usage() {
    cat <<'EOF'
usage: agent.sh --enroll TOKEN --broker URL     once: enroll this machine, start the agent here
       agent.sh                                 each start, in any directory
       agent.sh --project NAME | --no-project   bind this directory to a project (or forget it)
       agent.sh -d | --stop | -h
       agent.sh --no-auto-update | --auto-update    the server's automatic update of this agent (kept)
       options: --name NAME --tags LIST --bash --rocm --dev --arduino --espidf --android, the run.sh device flags,
                --build --update, --ssh-agent --no-ssh-agent; anything else goes to ai.pl (see README.md)
       the agent may ask for a restart (exit 75: started again here) or an update (exit 76: the newest
       version is fetched and built first); see the header of this script
EOF
}

# the update of the agent (exit 76): the newest commit of the project in this script's own clone, its image built
# from that commit, then that clone's agent.sh runs with the original arguments (this process is replaced). Returns
# (with one line on stderr) when the update does not happen: the caller starts the agent as it was.
update_agent() {
    local repo commit src
    export GIT_TERMINAL_PROMPT=0   # a question for a password would wait for ever: the fetch fails instead
    src="$cfg/src"
    repo=${AICLI_REPO:-}
    if [ -z "$repo" ]; then
        repo=$(awk '/^variable "AICLI_REPO"/ {f = 1} f && /default *=/ {sub(/^[^"]*"/, ""); sub(/".*$/, ""); print; exit}' "$here/pods/docker-bake.hcl" 2>/dev/null) || repo=""
    fi
    if ! [[ $repo =~ ^https://[A-Za-z0-9._/:-]+$ ]]; then
        echo "agent.sh: the update failed: no address of the project ('$repo'): set AICLI_REPO" >&2
        return 1
    fi
    if [ ! -d "$src/.git" ]; then
        if [ -e "$src" ] && ! rm -rf -- "$src"; then
            echo "agent.sh: the update failed: cannot remove $src" >&2
            return 1
        fi
        if ! git clone --quiet -- "$repo" "$src" >/dev/null 2>&1; then
            echo "agent.sh: the update failed: cannot clone $repo into $src" >&2
            return 1
        fi
    fi
    if ! git -C "$src" -c core.hooksPath=/dev/null fetch --quiet "$repo" main >/dev/null 2>&1; then
        echo "agent.sh: the update failed: cannot fetch main of $repo" >&2
        return 1
    fi
    if ! commit=$(git -C "$src" -c core.hooksPath=/dev/null rev-parse --verify --quiet 'FETCH_HEAD^{commit}'); then
        echo "agent.sh: the update failed: no commit fetched" >&2
        return 1
    fi
    if ! [[ $commit =~ ^[0-9a-f]{40}$ ]]; then
        echo "agent.sh: the update failed: '$commit' is not a commit" >&2
        return 1
    fi
    if ! git -C "$src" -c core.hooksPath=/dev/null checkout --quiet --detach "$commit" >/dev/null 2>&1; then
        echo "agent.sh: the update failed: cannot check out $commit" >&2
        return 1
    fi
    # the image the tag has now (removed after the build when nothing else has it: see below)
    local old_id new_id
    old_id=$(docker image inspect -f '{{.Id}}' "aicli-pod:$flavor" 2>/dev/null) || old_id=""
    # nothing to build when the tag still has the image of that commit (another start may have built an older one since)
    if [ -n "$old_id" ] && [ -f "$mydir/version" ] && [ "$(head -n 1 "$mydir/version")" = "$commit $old_id" ]; then
        echo "agent.sh: no newer version ($commit): the agent starts again as it was"
        return 1
    fi
    # the image of this flavor, built from the commit (the build run.sh does, without a container)
    if ! (
        cd "$src/pods" && env AICLI_REPO="$repo" AICLI_REF="$commit" IMAGE_REPO=aicli-pod \
            AGENT_USER=agent AGENT_UID="$(id -u)" AGENT_GID="$(id -g)" NRFUTIL_REFRESH=0 \
            docker buildx bake ${BUILDER:+--builder "$BUILDER"} --set "$flavor.tags=aicli-pod:$flavor" "$flavor"
    ) >&2; then
        echo "agent.sh: the update failed: the image of $commit does not build" >&2
        return 1
    fi
    [ -z "$stopped" ] || return 1
    new_id=$(docker image inspect -f '{{.Id}}' "aicli-pod:$flavor" 2>/dev/null) || new_id=""
    if ! printf '%s\n' "$commit $new_id" > "$mydir/version"; then
        echo "agent.sh: the update failed: cannot write $mydir/version" >&2
        return 1
    fi
    if [ ! -f "$src/agent.sh" ]; then
        echo "agent.sh: the update failed: $src/agent.sh is not there" >&2
        return 1
    fi
    echo "agent.sh: updated to $commit: starting the new agent.sh"
    # the old image: removed when the tag moved away from it and no other tag has it (never forced, no prune;
    # docker refuses an image a container uses, and that is quiet). No old image is kept for a way back.
    if [ -n "$old_id" ]; then
        local tags
        if [ -n "$new_id" ] && [ "$new_id" != "$old_id" ]; then
            tags=$(docker image inspect -f '{{len .RepoTags}}' "$old_id" 2>/dev/null) || tags=""
            if [ "$tags" = 0 ]; then
                if docker image rm "$old_id" >/dev/null 2>&1; then
                    echo "agent.sh: removed the old image $old_id"
                fi
            fi
        fi
    fi
    # the private copy goes before the exec (an exec runs no trap)
    rm -rf -- "$priv" || true
    trap - EXIT
    exec bash "$src/agent.sh" ${exec_args[@]+"${exec_args[@]}"}
}

main() {
    here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd) || die "cannot find the directory of this script"
    local orig_args=("$@")
    local enroll=""
    local enrolling=0
    local broker=${AICLI_BROKER:-}
    local tags=""
    local agent_name=""
    local project=""
    local set_project=0
    local no_project=0
    local detach=0
    local stop=0
    local flavor=bash
    local runopts=()
    local aiargs=()
    local exec_args=()
    local stopped=""
    local auto_flag=""
    local quick=${AGENT_RESTART_QUICK:-10}

    while [ $# -gt 0 ]; do
        case "$1" in
            --enroll)
                [ $# -ge 2 ] || die "--enroll needs the enrollment token"
                enroll=$2; enrolling=1; shift 2 ;;
            --broker)
                [ $# -ge 2 ] || die "--broker needs the broker's URL"
                broker=$2; shift 2 ;;
            --bash|--rocm|--dev|--arduino|--espidf|--android|--web)
                flavor=${1#--}; [ "$flavor" = web ] && flavor=dev; runopts+=("$1"); shift ;;
            --tags)
                [ $# -ge 2 ] || die "--tags needs a list"
                tags=$2; shift 2 ;;
            --name)
                [ $# -ge 2 ] || die "--name needs a name"
                agent_name=$2; shift 2 ;;
            --project)
                [ $# -ge 2 ] || die "--project needs the project's name"
                project=$2; set_project=1; shift 2 ;;
            --no-project) no_project=1; shift ;;
            -d)       detach=1; shift ;;
            --no-auto-update) auto_flag=off; shift ;;
            --auto-update)    auto_flag=on; shift ;;
            --stop)   stop=1; shift ;;
            -h|--help) usage; exit 0 ;;
            --serial|--no-serial|--usb|--no-usb|--rtlsdr|--no-rtlsdr|--nrf-sniffer|--no-nrf-sniffer| \
            --bluetooth|--no-bluetooth|--build|--update|--ssh-agent|--no-ssh-agent)
                runopts+=("$1"); shift ;;
            *)
                aiargs+=("$1"); shift ;;
        esac
    done

    [ "$set_project" = 0 ] || [ "$no_project" = 0 ] || die "--project and --no-project do not go together"
    if [ "$set_project" = 1 ] && ! [[ $project =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]]; then
        die "a project is a name of letters, digits, '.', '_' or '-' (up to 63): '$project'"
    fi

    command -v docker >/dev/null 2>&1 || die "docker is not installed or not on PATH: the agent runs in a container"
    [ "$(id -u)" != 0 ] || die "refuses to run as root: run it as your own user"

    local dir home base safe hash id cname volume agent_dir
    dir=$(readlink -f -- "${WORKSPACE:-$PWD}") || die "cannot resolve the directory ${WORKSPACE:-$PWD}"
    [ "$dir" != / ] || die "the agent's directory is /: cd into the directory the agent works in"
    home=$(readlink -f -- "$HOME") || die "cannot resolve \$HOME"
    [ "$dir" != "$home" ] || die "the agent's directory is your home ($home): cd into a directory for the agent"
    [ -d "$dir" ] || die "$dir is not a directory"
    [ -w "$dir" ] || die "$dir is not writable by you (uid $(id -u))"

    command -v sha256sum >/dev/null 2>&1 || die "sha256sum is needed for the agent's name"
    base=$(basename "$dir")
    base=${base%.git}
    safe=$(printf '%s' "$base" | LC_ALL=C tr -c 'a-zA-Z0-9_.-' '-')
    hash=$(printf '%s' "$dir" | sha256sum) || die "cannot hash $dir"
    hash=${hash:0:6}
    id="$safe-$hash"
    cname="aicli-agent-$id"
    volume=${AGENT_VOLUME:-aicli-agent-$flavor}
    agent_dir="/home/agent/.aicli/agents/$id"

    local cfg machine_file machine_volume mydir
    cfg=${AICLI_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/aicli}
    machine_file="$cfg/machine.json"   # an older version's: moved into the volume below
    machine_volume=${AGENT_MACHINE_VOLUME:-aicli-agent-machine}
    mydir="$cfg/dirs/$id"

    docker info >/dev/null 2>&1 || die "docker does not answer (is the daemon running, and may you use it?)"

    local state
    if [ "$stop" = 1 ]; then
        if state=$(docker container inspect -f '{{.State.Running}}' "$cname" 2>/dev/null); then
            if [ "$state" = true ]; then
                docker stop "$cname" >/dev/null || die "cannot stop container $cname"
            fi
            docker rm "$cname" >/dev/null || die "cannot remove container $cname"
            echo "stopped and removed $cname (volume $volume kept)"
        else
            echo "no container $cname"
        fi
        exit 0
    fi

    # the host's config: made 0700, and this directory's files in it
    mkdir -p -- "$cfg" || die "cannot make the config directory $cfg"
    chmod 700 -- "$cfg" || die "cannot chmod 700 $cfg"
    mkdir -p -- "$mydir" || die "cannot make $mydir"

    # the volume is made by the first enrollment; ai.pl says so when it has no machine file after all
    local machine_known=0
    if [ -f "$machine_file" ] || docker volume inspect "$machine_volume" >/dev/null 2>&1; then machine_known=1; fi
    if [ "$enrolling" = 0 ] && [ "$machine_known" = 0 ]; then
        die "this machine is not enrolled: agent.sh --enroll TOKEN --broker URL once (web page: new enrollment token)"
    fi
    if [ "$enrolling" = 1 ] && [ -z "$broker" ] && [ "$machine_known" = 0 ]; then
        die "--enroll needs --broker URL (or AICLI_BROKER): the broker of the enrollment"
    fi

    # the automatic update of this directory's agent: off is kept in $mydir/auto-update (the server then does not update
    # it), --auto-update forgets it; the agent gets AI_AGENT_AUTO_UPDATE=0 when it is off
    case "$auto_flag" in
        off) printf 'off\n' > "$mydir/auto-update" || die "cannot write $mydir/auto-update" ;;
        on)  rm -f -- "$mydir/auto-update" || die "cannot remove $mydir/auto-update" ;;
    esac
    local auto_env=""
    if [ -f "$mydir/auto-update" ] && [ "$(head -n 1 "$mydir/auto-update")" = off ]; then
        auto_env=" -e AI_AGENT_AUTO_UPDATE=0"
    fi

    # the project binding of this directory: kept, changed or forgotten
    if [ "$set_project" = 1 ]; then
        printf '%s\n' "$project" > "$mydir/project" || die "cannot write $mydir/project"
    elif [ "$no_project" = 1 ]; then
        rm -f -- "$mydir/project" || die "cannot remove $mydir/project"
    fi
    project=""
    if [ -f "$mydir/project" ]; then
        project=$(head -n 1 "$mydir/project") || die "cannot read $mydir/project"
    fi
    # none given: the project with the directory's name. Always one: an agent without a project would make
    # ACCOUNT/PROJECT directories inside this one; the account's other projects are in the home volume (AI_DIR/work)
    if [ -z "$project" ]; then
        project=$(printf '%s' "$base" | LC_ALL=C tr -c 'a-zA-Z0-9._-' '-')
        while [[ $project =~ ^[^a-zA-Z0-9] ]]; do project=${project:1}; done
        project=${project:0:63}
        [ -n "$project" ] || die "the directory's name ($base) is no project name: --project NAME"
    fi

    # the agent's name: made at the first start from the host name and the directory's name; another
    # directory's agent with that name makes this one's the longer name (with the hash of its path)
    if [ -n "$agent_name" ]; then
        printf '%s\n' "$agent_name" > "$mydir/name" || die "cannot write $mydir/name"
    fi
    if [ ! -f "$mydir/name" ]; then
        local short name other
        short=$(hostname 2>/dev/null || echo agent)
        short=${short%%.*}
        name=$(printf '%s' "$short-$base" | LC_ALL=C tr -c 'a-zA-Z0-9._-' '-')
        while [[ $name =~ ^[^a-zA-Z0-9] ]]; do name=${name:1}; done
        name=${name:0:63}
        [ -n "$name" ] || name=agent
        for other in "$cfg"/dirs/*/name; do
            [ -f "$other" ] || continue
            [ "$other" = "$mydir/name" ] && continue
            if [ "$(head -n 1 "$other")" = "$name" ]; then
                name=$(printf '%s-%s' "$name" "$hash" | cut -c1-63)
                break
            fi
        done
        printf '%s\n' "$name" > "$mydir/name" || die "cannot write $mydir/name"
    fi
    agent_name=$(head -n 1 "$mydir/name") || die "cannot read $mydir/name"
    [ -n "$tags" ] || { [ "$flavor" = bash ] && tags=regular || tags=$flavor; }

    # a container of this directory: running is an error, stopped is removed
    if state=$(docker container inspect -f '{{.State.Running}}' "$cname" 2>/dev/null); then
        [ "$state" != true ] || die "the agent for $dir runs in container $cname: agent.sh --stop stops it"
        docker rm "$cname" >/dev/null || die "cannot remove the stopped container $cname"
    fi

    # the private copy of pods/ and this script: every step below runs from it (see the header)
    # in the user's own runtime directory (/run/user/UID) when there is one, else TMPDIR, else /tmp
    local base=${XDG_RUNTIME_DIR:-}
    { [ -n "$base" ] && [ -d "$base" ] && [ -w "$base" ]; } || base=${TMPDIR:-/tmp}
    priv=$(mktemp -d "$base/agent-sh.XXXXXX") || die "cannot make a private directory in $base"
    chmod 700 -- "$priv" || die "cannot chmod 700 $priv"
    trap '[ -z "$priv" ] || rm -rf -- "$priv"' EXIT
    cp -a -- "$here/pods" "$here/agent.sh" "$priv/" || die "cannot copy pods/ and agent.sh to $priv"
    here=$priv

    echo "agent directory $dir, volume $volume, container $cname, name $agent_name${project:+, project $project}"

    # the arguments of an update: this start's, without the build flags and the enrollment (the token is used up)
    local a skip=0
    for a in "${orig_args[@]}"; do
        if [ "$skip" = 1 ]; then skip=0; continue; fi
        case "$a" in
            --enroll) skip=1 ;;
            --build|--update) ;;
            *) exec_args+=("$a") ;;
        esac
    done

    # (1) the enrollment step: the machine's volume is mounted at /machine (here only), with this directory's
    # agent name and tags; it exits when the agent is enrolled (or was, at an earlier start)
    local enrol=(--machine-file /machine/machine.json --name "$agent_name" --tags "$tags")
    if [ "$enrolling" = 1 ]; then
        # named here: in the container the host name is the container's
        local machine
        machine=$(hostname 2>/dev/null || echo machine)
        machine=$(printf '%s' "${machine%%.*}" | LC_ALL=C tr -c 'a-zA-Z0-9._-' '-' | sed 's/^[^a-zA-Z0-9]*//' | cut -c1-63)
        enrol=(--enroll "$enroll" ${broker:+--broker "$broker"} --machine "${machine:-machine}" "${enrol[@]}")
    fi
    # the enrollment needs the image only, no devices: the flavor and the build options
    local enrol_opts=() o
    for o in ${runopts[@]+"${runopts[@]}"}; do
        case "$o" in
            --bash|--rocm|--dev|--arduino|--espidf|--android|--web|--build|--update) enrol_opts+=("$o") ;;
        esac
    done
    local rc=0
    if [ -f "$machine_file" ]; then
        # the credential goes in over stdin; the host's file is removed only when the volume has it
        # shellcheck disable=SC2016  # expanded in the container
        env WORKSPACE="$dir" WORKSPACE_VOLUME="$machine_volume" WORKSPACE_DIR=/machine NAME="$cname-machine" \
            bash "$here/pods/run.sh" --no-bluetooth --no-ssh-agent ${enrol_opts[@]+"${enrol_opts[@]}"} \
            bash -c 'umask 077; f=/machine/machine.json; cat > $f.new && [ -s $f.new ] && mv $f.new $f' < "$machine_file" || rc=$?
        [ "$rc" = 0 ] || die "cannot move $machine_file into the volume $machine_volume (exit $rc): the agent did not start"
        rm -f -- "$machine_file" || die "cannot remove $machine_file (the volume $machine_volume has it now)"
        echo "moved $machine_file into the docker volume $machine_volume"
    fi
    env WORKSPACE="$dir" WORKSPACE_VOLUME="$machine_volume" WORKSPACE_DIR=/machine HOME_VOLUME="$volume" NAME="$cname" \
        DOCKER_ARGS="${DOCKER_ARGS:-} -e AI_DIR=$agent_dir" \
        bash "$here/pods/run.sh" --no-bluetooth --no-ssh-agent ${enrol_opts[@]+"${enrol_opts[@]}"} "${enrol[@]}" || rc=$?
    [ "$rc" = 0 ] || die "the enrollment step failed (exit $rc): the agent did not start"

    # (2) the agent: this directory, its bound project; no machine file and no enrollment token. Its environment
    # is made per start (nothing is exported here: an update runs this script again with the same environment).
    local ai=(--agent ${aiargs[@]+"${aiargs[@]}"})
    local level=2
    [ "$detach" = 0 ] || level=1
    local agent_args="-e AI_AGENT_WORK=/work -e AI_DIR=$agent_dir${project:+ -e AI_AGENT_PROJECT=$project} -e AI_AGENT_RESTART=$level$auto_env"
    local run_step=(env WORKSPACE="$dir" WORKSPACE_DIR=/work HOME_VOLUME="$volume" NAME="$cname"
        "DOCKER_ARGS=${DOCKER_ARGS:-} $agent_args")
    [ "$detach" = 0 ] || run_step+=(DETACH=1)

    if [ "$detach" = 1 ]; then
        # detached: run.sh returns at once and docker's restart policy starts the agent again after an exit
        "${run_step[@]}" bash "$here/pods/run.sh" --no-bluetooth --no-ssh-agent ${runopts[@]+"${runopts[@]}"} "${ai[@]}"
        return $?
    fi

    # foreground: an exit 75 is a restart, 76 an update (see the header); any other code is this script's exit code
    trap 'stopped=INT' INT
    trap 'stopped=TERM' TERM
    local ran waited
    while :; do
        SECONDS=0
        rc=0
        "${run_step[@]}" bash "$here/pods/run.sh" --no-bluetooth --no-ssh-agent ${runopts[@]+"${runopts[@]}"} "${ai[@]}" || rc=$?
        if { [ "$rc" != 75 ] && [ "$rc" != 76 ]; } || [ -n "$stopped" ]; then
            # a stop by a signal is never a restart: the codes 75 and 76 become 0 then
            if [ "$rc" = 75 ] || [ "$rc" = 76 ]; then rc=0; fi
            exit "$rc"
        fi
        ran=$SECONDS
        if [ "$rc" = 76 ]; then
            echo "agent.sh: the agent asked for an update: fetching the newest version"
            update_agent || true
            # ctrl-C or TERM while it fetched or built: the end, not another start
            [ -z "$stopped" ] || exit 130
        else
            echo "agent.sh: the agent asked for a restart: starting it again"
        fi
        if [ "$ran" -lt "$quick" ]; then
            echo "agent.sh: the agent ran less than $quick s: waiting $quick s before it starts again"
            sleep "$quick"
            [ -z "$stopped" ] || exit 130
        fi
        # the foreground container is --rm: its name is free a moment after its exit
        waited=0
        while docker container inspect "$cname" >/dev/null 2>&1; do
            [ -z "$stopped" ] || exit 130
            [ "$waited" -lt 15 ] || die "the container $cname is still there 15 s after the agent's exit: docker container inspect $cname"
            sleep 1
            waited=$((waited + 1))
        done
    done
}

main "$@"; exit $?
