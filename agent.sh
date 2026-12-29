#!/bin/bash
#
# Run this machine's agent for a directory: ai.pl --agent in one of the pod images, through
# pods/run.sh. The agent asks the broker for the jobs whose tags it has, runs them in the
# directory, and takes the chats of its account on the projects of this directory.
#
#   agent.sh --enroll TOKEN [--broker URL] [--tags LIST] [--name NAME]   first start: enroll and run
#   agent.sh                                                             each later start
#   agent.sh -d [...]                  detached: the container restarts by itself
#   agent.sh --stop                    stop and remove this directory's container
#   agent.sh -h                        this text
#
#   --bash (default) --rocm --arduino --android     the image (pods/run.sh)
#   --serial --usb --rtlsdr --nrf-sniffer --bluetooth, their --no- forms, --build --update,
#   --ssh-agent --no-ssh-agent                      passed to pods/run.sh
#   anything else                                   passed to ai.pl, after --agent
#
# Options come in any order. The directory is WORKSPACE, else the current one. It is mounted at
# /work, and the jobs run there (AI_AGENT_WORK=/work). The agent keeps its credentials
# (agent.json) and its state in a docker volume of its own, mounted at the user's home:
# aicli-agent-<id>, or AGENT_VOLUME. <id> is the directory's name and a short hash of its full
# path, so two directories of one name never share an agent.
#
# --enroll: the token is the one the web page gives ("new enrollment token"). The broker is
# --broker, else AICLI_BROKER; it is kept in the agent's file, so later starts do not need it.
# The agent's name defaults to <short hostname>-<directory name>, the tags to "regular" (bash)
# or the image's name.
#
# By default there is no bluetooth and no ssh-agent: the chat drives this agent, so your ssh
# keys are shared only with --ssh-agent, and the host's bluetooth only with --bluetooth.
#
# Needs docker, and a directory you can write in (not /, not your home directory).
# Output: one line, the directory, the volume and the container.
#
set -euo pipefail

die() {
    echo "agent.sh: $*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
usage: agent.sh --enroll TOKEN [--broker URL] [--tags LIST] [--name NAME]   first start
       agent.sh                                                             later starts
       agent.sh -d | --stop | -h
       options: --bash --rocm --arduino --android, the run.sh device flags, --build --update,
                --ssh-agent --no-ssh-agent; anything else goes to ai.pl (see README.md)
EOF
}

here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd) || die "cannot find the directory of this script"

enroll=""
enrolling=0
broker=${AICLI_BROKER:-}
tags=""
agent_name=""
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
volume=${AGENT_VOLUME:-aicli-agent-$id}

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

if [ "$enrolling" = 0 ] && ! docker volume inspect "$volume" >/dev/null 2>&1; then
    die "first start needs --enroll TOKEN (the web page's \"new enrollment token\"): nothing started"
fi

if state=$(docker container inspect -f '{{.State.Running}}' "$cname" 2>/dev/null); then
    [ "$state" != true ] || die "the agent for $dir runs in container $cname: agent.sh --stop stops it"
    docker rm "$cname" >/dev/null || die "cannot remove the stopped container $cname"
fi

ai=(--agent)
if [ "$enrolling" = 1 ]; then
    [ -n "$broker" ] || die "--enroll needs --broker URL (or AICLI_BROKER): the broker of the enrollment"
    if [ -z "$agent_name" ]; then
        short=$(hostname 2>/dev/null || echo agent)
        short=${short%%.*}
        agent_name="$short-$base"
        agent_name=$(printf '%s' "$agent_name" | LC_ALL=C tr -c 'a-zA-Z0-9._-' '-')
        while [[ $agent_name =~ ^[^a-zA-Z0-9] ]]; do agent_name=${agent_name:1}; done
        agent_name=${agent_name:0:63}
        [ -n "$agent_name" ] || agent_name=agent
    fi
    [ -n "$tags" ] || { [ "$flavor" = bash ] && tags=regular || tags=$flavor; }
    ai+=(--enroll "$enroll" --broker "$broker" --tags "$tags" --name "$agent_name")
    echo "agent name: $agent_name (tags: $tags)"
else
    [ -z "$tags" ] || die "--tags is for --enroll"
    [ -z "$broker" ] || ai+=(--broker "$broker")
    [ -z "$agent_name" ] || ai+=(--name "$agent_name")
fi
ai+=(${aiargs[@]+"${aiargs[@]}"})

echo "agent directory $dir, volume $volume, container $cname"

export WORKSPACE="$dir"
export WORKSPACE_DIR=/work
export HOME_VOLUME="$volume"
export NAME="$cname"
export DOCKER_ARGS="${DOCKER_ARGS:-} -e AI_AGENT_WORK=/work"
[ "$detach" = 0 ] || export DETACH=1

exec "$here/pods/run.sh" --no-bluetooth --no-ssh-agent ${runopts[@]+"${runopts[@]}"} "${ai[@]}"
