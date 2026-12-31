#!/bin/bash
# Make /dev/hidrawN nodes inside the container for the HID devices in
# HIDRAW_IDS (run.sh --ev3 sets the LEGO EV3's 0694:0005), and point a stable
# symlink (/dev/$HIDRAW_LINK, default /dev/ev3) at the first one. Like the
# serial and USB meter nodes, they are the container's own: owned by the
# container's plugdev group, so the host's permissions don't matter and nothing
# from the host /dev is mounted.
#
# Only matching devices get a node: run.sh's cgroup rule allows every hidraw
# device, and a node for a keyboard would let the container read keystrokes.
# For the same reason a node whose device is gone, or is now another device
# (hidraw numbers are reused), is removed.
#
# The hidraw number changes on replug. The entrypoint runs this every 2 s
# (HIDRAW_WATCH), so a replugged brick gets its node back by itself; running it
# by hand does the same. It only calls sudo when something changes.
#
#   hidraw-nodes                   make nodes for the devices present now
#   HIDRAW_IDS="vid:pid ..."       which devices (default: 0694:0005, LEGO EV3)
#   HIDRAW_LINK=name               symlink /dev/<name> to the first one (default: ev3; empty: none)
#   HIDRAW_DEV_ROOT=dir            where /dev is (tests only; default /dev)
#   -q                             no "not plugged in" notice and no node messages
set -euo pipefail

quiet=0
if [ "${1:-}" = -q ]; then
    quiet=1
fi

ids=${HIDRAW_IDS:-"0694:0005"}
link=${HIDRAW_LINK-ev3}
root=${HIDRAW_DEV_ROOT:-/dev}

say() { [ "$quiet" = 1 ] || echo "hidraw-nodes: $*"; }

# vid:pid of /sys/class/hidraw/<name>, from HID_ID=<bus>:0000VVVV:0000PPPP
hid_id() {
    local line
    line=$(grep -m1 '^HID_ID=' "/sys/class/hidraw/$1/device/uevent" 2>/dev/null) || return 1
    line=${line#HID_ID=}
    local v=${line#*:} p
    p=${v#*:}
    v=${v%%:*}
    printf '%04x:%04x\n' "$((16#$v))" "$((16#$p))"
}

wanted() {
    local id
    id=$(hid_id "$1") || return 1
    case " ${ids,,} " in
        *" $id "*) return 0 ;;
    esac
    return 1
}

# Remove nodes for devices that are gone or don't match any more.
for node in "$root"/hidraw*; do
    [ -e "$node" ] || [ -L "$node" ] || continue
    name=${node##*/}
    if ! wanted "$name"; then
        sudo -n rm -f "$node"
        say "removed $node"
    fi
done

first=
for sys in /sys/class/hidraw/hidraw*; do
    [ -e "$sys/dev" ] || continue
    name=${sys##*/}
    wanted "$name" || continue
    IFS=: read -r major minor <"$sys/dev"
    node=$root/$name
    [ -z "$first" ] && first=$name
    # stat gives the device numbers in hex
    if [ -c "$node" ] && [ "$(stat -c '%t:%T:%G:%a' "$node")" = "$(printf '%x:%x' "$major" "$minor"):plugdev:660" ]; then
        continue
    fi
    sudo -n rm -f "$node"
    sudo -n mknod -m 0660 "$node" c "$major" "$minor"
    sudo -n chgrp plugdev "$node"
    say "$node ($(hid_id "$name"))"
done

if [ -n "$link" ]; then
    if [ -n "$first" ]; then
        if [ "$(readlink "$root/$link" 2>/dev/null)" != "$first" ]; then
            sudo -n ln -sfn "$first" "$root/$link"
            say "$root/$link -> $first"
        fi
    elif [ -L "$root/$link" ]; then
        sudo -n rm -f "$root/$link"
        say "removed $root/$link"
    fi
fi

if [ -z "$first" ] && [ "$quiet" = 0 ]; then
    echo "hidraw-nodes: no device from [$ids] is plugged in" >&2
fi
