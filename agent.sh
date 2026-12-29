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
#   agent.sh --project NAME                     bind this directory to the project NAME (kept)
#   agent.sh --no-project                       forget the binding
#   agent.sh --stop                             stop and remove this directory's container
#   agent.sh -h                                 this text
#
#   --name NAME, --tags LIST                    the directory's agent (the name is kept from its first start;
#                                               the tags default to "regular" for bash, else the image's name)
#   --bash (default) --rocm --arduino --android     the image (pods/run.sh)
#   --serial --usb --rtlsdr --nrf-sniffer --bluetooth, their --no- forms, --build --update,
#   --ssh-agent --no-ssh-agent                      passed to pods/run.sh
#   anything else                                   passed to ai.pl, after --agent
#
# Options come in any order. The directory is WORKSPACE, else the current one.
#
# Files. The host keeps ${AICLI_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/aicli} (mode 0700):
#   machine.json        the machine's credential (ai.pl --machine-file); mounted only in the enrollment step
#   dirs/<id>/name      the directory's agent name (made at its first start)
#   dirs/<id>/project   the bound project, if any
# The containers keep the agents' state in one home volume per image: aicli-agent-<flavor> (AGENT_VOLUME
# overrides it). Each directory's state is AI_DIR=/home/agent/.aicli/agents/<id> in it. <id> is the
# directory's name and a short hash of its full path, so two directories of one name never share an agent.
#
# Each start has two steps. (1) A short container with the machine file mounted at /machine enrolls this
# directory's agent (once) and exits. (2) The agent runs without the machine file and without the enrollment
# token: the chat that drives it must not get the machine's credential.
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

usage() {
    cat <<'EOF'
usage: agent.sh --enroll TOKEN --broker URL     once: enroll this machine, start the agent here
       agent.sh                                 each start, in any directory
       agent.sh --project NAME | --no-project   bind this directory to a project (or forget it)
       agent.sh -d | --stop | -h
       options: --name NAME --tags LIST --bash --rocm --arduino --android, the run.sh device flags,
                --build --update, --ssh-agent --no-ssh-agent; anything else goes to ai.pl (see README.md)
EOF
}

here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd) || die "cannot find the directory of this script"

enroll=""
enrolling=0
broker=${AICLI_BROKER:-}
tags=""
agent_name=""
project=""
set_project=0
no_project=0
detach=0
stop=0
flavor=bash
runopts=()
aiargs=()

while [ $# -gt 0 ]; do
    case "$1" in
        --enroll)
            [ $# -ge 2 ] || die "--enroll needs the enrollment token"
            enroll=$2; enrolling=1; shift 2 ;;
        --broker)
            [ $# -ge 2 ] || die "--broker needs the broker's URL"
            broker=$2; shift 2 ;;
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
        --stop)   stop=1; shift ;;
        -h|--help) usage; exit 0 ;;
        --bash|--rocm|--arduino|--android)
            flavor=${1#--}; runopts+=("$1"); shift ;;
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

cfg=${AICLI_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/aicli}
machine_file="$cfg/machine.json"
mydir="$cfg/dirs/$id"

docker info >/dev/null 2>&1 || die "docker does not answer (is the daemon running, and may you use it?)"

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

if [ "$enrolling" = 0 ] && [ ! -f "$machine_file" ]; then
    die "this machine is not enrolled: agent.sh --enroll TOKEN --broker URL once (web page: new enrollment token)"
fi
if [ "$enrolling" = 1 ] && [ -z "$broker" ] && [ ! -f "$machine_file" ]; then
    die "--enroll needs --broker URL (or AICLI_BROKER): the broker of the enrollment"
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

# the agent's name: made at the first start from the host name and the directory's name; another
# directory's agent with that name makes this one's the longer name (with the hash of its path)
if [ -n "$agent_name" ]; then
    printf '%s\n' "$agent_name" > "$mydir/name" || die "cannot write $mydir/name"
fi
if [ ! -f "$mydir/name" ]; then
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

echo "agent directory $dir, volume $volume, container $cname, name $agent_name${project:+, project $project}"

# (1) the enrollment step: the machine file is mounted at /machine (here only), with this directory's
# agent name and tags; it exits when the agent is enrolled (or was, at an earlier start)
enrol=(--machine-file /machine/machine.json --name "$agent_name" --tags "$tags")
if [ "$enrolling" = 1 ]; then
    # named here: in the container the host name is the container's
    machine=$(hostname 2>/dev/null || echo machine)
    machine=$(printf '%s' "${machine%%.*}" | LC_ALL=C tr -c 'a-zA-Z0-9._-' '-' | sed 's/^[^a-zA-Z0-9]*//' | cut -c1-63)
    enrol=(--enroll "$enroll" ${broker:+--broker "$broker"} --machine "${machine:-machine}" "${enrol[@]}")
fi
# the enrollment needs the image only, no devices: the flavor and the build options
enrol_opts=()
for o in ${runopts[@]+"${runopts[@]}"}; do
    case "$o" in
        --bash|--rocm|--arduino|--android|--build|--update) enrol_opts+=("$o") ;;
    esac
done
rc=0
env WORKSPACE="$cfg" WORKSPACE_DIR=/machine HOME_VOLUME="$volume" NAME="$cname" \
    DOCKER_ARGS="${DOCKER_ARGS:-} -e AI_DIR=$agent_dir" \
    "$here/pods/run.sh" --no-bluetooth --no-ssh-agent ${enrol_opts[@]+"${enrol_opts[@]}"} "${enrol[@]}" || rc=$?
[ "$rc" = 0 ] || die "the enrollment step failed (exit $rc): the agent did not start"

# (2) the agent: this directory, its bound project; no machine file and no enrollment token
ai=(--agent ${aiargs[@]+"${aiargs[@]}"})
export WORKSPACE="$dir"
export WORKSPACE_DIR=/work
export HOME_VOLUME="$volume"
export NAME="$cname"
export DOCKER_ARGS="${DOCKER_ARGS:-} -e AI_AGENT_WORK=/work -e AI_DIR=$agent_dir${project:+ -e AI_AGENT_PROJECT=$project}"
[ "$detach" = 0 ] || export DETACH=1

exec "$here/pods/run.sh" --no-bluetooth --no-ssh-agent ${runopts[@]+"${runopts[@]}"} "${ai[@]}"
