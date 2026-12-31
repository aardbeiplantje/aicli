#!/bin/bash
# Container entrypoint: makes the serial and USB device nodes that run.sh asks for, then runs
# ai.pl (the chat, and its options such as --agent), or the command given.
set -e

# Serial device nodes. run.sh sets SERIAL_NODES ("ttyUSB:188 ttyACM:166") and
# allows those majors with a device cgroup rule. Create /dev/<name>0..N-1 so a
# board plugged in (or re-enumerated) later can be opened without a restart.
# A node without a board behind it fails to open with ENXIO.
if [ -n "${SERIAL_NODES:-}" ]; then
    for t in $SERIAL_NODES; do
        name=${t%%:*} major=${t#*:}
        for ((i = 0; i < ${SERIAL_MAX:-8}; i++)); do
            [ -e "/dev/$name$i" ] && continue
            sudo -n mknod -m 0660 "/dev/$name$i" c "$major" "$i" \
                && sudo -n chgrp dialout "/dev/$name$i" \
                || echo "entrypoint: can't create /dev/$name$i" >&2
        done
    done
fi

# USB power meters (run.sh --usb sets USB_METERS=1 and allows USB major 189):
# make /dev/bus/usb nodes for the meters plugged in now. A meter replugged later
# needs usb-meter-nodes run again, since its device number changes.
if [ "${USB_METERS:-0}" = 1 ]; then
    usb-meter-nodes -q || echo "entrypoint: usb-meter-nodes failed" >&2
fi

# HID devices (run.sh --ev3 sets HIDRAW_IDS and allows the hidraw major): make
# their /dev/hidrawN nodes and the /dev/ev3 symlink, then keep them current in
# the background, since the hidraw number changes on replug. The loop outlives
# the exec below; --init reaps it when the container stops.
if [ -n "${HIDRAW_IDS:-}" ]; then
    hidraw-nodes || echo "entrypoint: hidraw-nodes failed" >&2
    if [ "${HIDRAW_WATCH:-1}" = 1 ]; then
        (while sleep 2; do hidraw-nodes -q >/dev/null 2>&1 || true; done) &
    fi
fi

# The agent's work directory (ai.pl --agent): /work when it is a mount point (a volume or a
# host directory mounted there). Not set in the Dockerfile: without a mount /work would be
# lost with a --rm container, while $AI_DIR/work is in the home volume.
if [ -z "${AI_AGENT_WORK:-}" ] && mountpoint -q /work; then
    export AI_AGENT_WORK=/work
fi

# The credentials directory (${AI_DIR:-$HOME/.aicli}): a volume mounted under it is created by
# docker as root, and ai.pl could not write agent.json there. Take over that one directory
# (not its contents) with sudo, when we cannot write it. A failure is a message only: ai.pl
# then says what it cannot write.
# The same for its work directory (docker made that one too, for the mount), but never for a
# directory of the host that is mounted there.
aidir=${AI_DIR:-$HOME/.aicli}
for d in "$aidir" "$aidir/work"; do
    if [ -d "$d" ] && [ ! -w "$d" ] && ! mountpoint -q "$d"; then
        echo "entrypoint: $d is not writable by $(id -un) (owner uid $(stat -c %u "$d" 2>/dev/null || echo '?')); taking it over with sudo" >&2
        sudo -n chown "$(id -u):$(id -g)" "$d" \
            || echo "entrypoint: sudo -n chown of $d failed; ai.pl will say what it cannot write" >&2
    fi
done

# The machine's volume (agent.sh, the enrollment step only): docker makes a new one as root
if mountpoint -q /machine && [ ! -w /machine ]; then
    sudo -n chown "$(id -u):$(id -g)" /machine \
        || echo "entrypoint: sudo -n chown of /machine failed; ai.pl will say what it cannot write" >&2
fi

# The home is a volume (agent.sh, HOME_VOLUME): the tools may write in the directories programs keep there (ssh's
# known_hosts, caches), so they are the same after a restart. The sandbox of ai.pl allows the project only. Not the
# whole home: ~/.aicli has the agents' credentials, ~/.local/bin is first on PATH, ~/.config has git's settings.
# More of them: AI_SANDBOX_WRITE (DOCKER_ARGS="-e AI_SANDBOX_WRITE=..."), which is kept.
if mountpoint -q "$HOME"; then
    for d in .ssh .cache .npm .local/share .local/state; do
        if ! mkdir -p "$HOME/$d"; then
            echo "entrypoint: cannot make $HOME/$d: the tools cannot write there" >&2
            continue
        fi
        AI_SANDBOX_WRITE="${AI_SANDBOX_WRITE:+$AI_SANDBOX_WRITE }$HOME/$d"
    done
    if [ -d "$HOME/.ssh" ]; then
        chmod 0700 "$HOME/.ssh" || echo "entrypoint: cannot chmod 0700 $HOME/.ssh" >&2
    fi
    export AI_SANDBOX_WRITE
fi

# the arguments: none is ai.pl (the chat); options (-x, --flag ..., --agent) are ai.pl's;
# anything else is run as a command (bash, bash -c ..., arduino-cli ...)
if [ $# -eq 0 ]; then
    exec /usr/bin/perl /ai.pl
fi
case "$1" in
    -*) exec /usr/bin/perl /ai.pl "$@" ;;
    *)  exec "$@" ;;
esac
