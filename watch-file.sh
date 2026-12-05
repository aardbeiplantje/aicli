#!/bin/sh
# Watches a file. When it appears, the command given after it runs (to redo a
# setup, say), and the file is removed. The file is taken (renamed) before the
# command starts, so a touch during a run is kept and starts the next run. A
# command that fails is reported with its exit code, and the watch goes on. Stop
# with Ctrl-C; a run that is interrupted leaves no file behind.
#
#   ./watch-file.sh FILE COMMAND [ARGS...]        checks FILE every 2 seconds
#   ./watch-file.sh -i 0.5 FILE COMMAND [ARGS...] checks every 0.5 seconds (GNU sleep)
#
#   ./watch-file.sh .setup-trigger ./setup.sh --fast
#   touch .setup-trigger                          (from another shell) runs ./setup.sh --fast
#
# The command gets no shell: its arguments are passed as they are. A command that
# makes FILE again runs again each time it does, so it must not do that.
interval=2
if [ "$1" = "-i" ]; then
    [ $# -ge 2 ] || { echo "usage: $0 [-i SECONDS] FILE COMMAND [ARGS...]" >&2; exit 2; }
    interval=$2
    shift 2
fi
if [ $# -lt 2 ]; then
    echo "usage: $0 [-i SECONDS] FILE COMMAND [ARGS...]" >&2
    exit 2
fi
file=$1
shift
claimed=$file.run.$$
trap 'rm -f -- "$claimed"; exit 130' INT
trap 'rm -f -- "$claimed"; exit 143' TERM
echo "watch-file: waiting for $file (touch it to run: $*, Ctrl-C to stop)"
while :; do
    if [ -e "$file" ]; then
        if mv -f -- "$file" "$claimed" 2>/dev/null; then
            echo "== $(date '+%F %T') $file: $*"
            "$@"
            rc=$?
            rm -f -- "$claimed"
            echo "== $(date '+%F %T') done, exit $rc"
        elif [ -e "$file" ]; then
            echo "watch-file: cannot take $file" >&2
        fi
    fi
    sleep "$interval"
done
