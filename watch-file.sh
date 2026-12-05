#!/bin/sh
# Watches a file. When it appears, the command given after it runs (to redo a
# setup, say), and the file is removed. The file is taken (renamed) before the
# command starts, so a touch during a run is kept and starts the next run. A
# command that fails is reported with its exit code, and the watch goes on. Stop
# with Ctrl-C; a run that is interrupted leaves no file behind.
#
# What the watch says, and the command's output (stderr too), goes to the terminal
# and to a log file: watch-file.log in the directory it runs in, or the one -l names.
#
#   ./watch-file.sh FILE COMMAND [ARGS...]                    checks FILE every 2 seconds
#   ./watch-file.sh [-i 0.5] [-l LOG] FILE COMMAND [ARGS...]  every 0.5 seconds (GNU sleep), logs to LOG
#
#   ./watch-file.sh .setup-trigger ./setup.sh --fast
#   touch .setup-trigger                          (from another shell) runs ./setup.sh --fast
#   tail -f watch-file.log                        follows the runs
#
# The command gets no shell: its arguments are passed as they are. A command that
# makes FILE again runs again each time it does, so it must not do that.
interval=2
log=watch-file.log
usage() {
    echo "usage: $0 [-i SECONDS] [-l LOG] FILE COMMAND [ARGS...]" >&2
    exit 2
}
while [ $# -gt 0 ]; do
    case $1 in
        -i) [ $# -ge 2 ] || usage; interval=$2; shift 2 ;;
        -l) [ $# -ge 2 ] || usage; log=$2; shift 2 ;;
        *) break ;;
    esac
done
[ $# -ge 2 ] || usage
file=$1
shift
claimed=$file.run.$$
# a line to the terminal and to the log
say() {
    printf '%s\n' "$*" | tee -a "$log"
}
trap 'rm -f -- "$claimed"; say "watch-file: stopped"; exit 130' INT
trap 'rm -f -- "$claimed"; say "watch-file: stopped"; exit 143' TERM
say "watch-file: waiting for $file (touch it to run: $*, log: $log, Ctrl-C to stop)"
while :; do
    if [ -e "$file" ]; then
        if mv -f -- "$file" "$claimed" 2>/dev/null; then
            {
                echo "== $(date '+%F %T') $file: $*"
                "$@" 2>&1
                rc=$?
                rm -f -- "$claimed"
                echo "== $(date '+%F %T') done, exit $rc"
            } 2>&1 | tee -a "$log"
        elif [ -e "$file" ]; then
            say "watch-file: cannot take $file"
        fi
    fi
    sleep "$interval"
done
