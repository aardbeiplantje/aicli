#!/bin/bash
#
# Run a shell (or a command) in one of the aicli pod images, with a workspace mounted.
#
#   ./run.sh                    ai.pl (the chat) in the bash image, in the current directory
#   ./run.sh --rocm             the ROCm image instead (GPU devices passed through)
#   ./run.sh --bash             the basic image (general dev tools, ai.pl)
#   ./run.sh --dev              the full dev image (+ Rust, Node.js, Go, rtl-sdr, Playwright + Firefox)
#   ./run.sh --arduino          the arduino-cli/ESP32 image
#   ./run.sh --espidf           the ESP-IDF image (idf.py, x86_64 only)
#   ./run.sh --android          the Android SDK/Gradle image
#   ./run.sh --web              same as --dev (the dev image has the web UI tools too)
#   ./run.sh bash               a shell in the container
#   ./run.sh bash -c 'make'     anything else runs as a command in the container
#   ./run.sh --agent --broker URL --name NAME    ai.pl as a remote agent (its options go to ai.pl)
#   ./run.sh --build            rebuild the selected image first (build cache kept)
#   ./run.sh --update           pull fresh base images, rebuild
#   ./run.sh --no-ssh-agent     don't share your ssh-agent (shared by default)
#   ./run.sh --serial           allow USB serial boards (default for --arduino and --espidf)
#   ./run.sh --no-serial        don't
#   ./run.sh --usb              allow USB power meters (libusb, /dev/bus/usb)
#   ./run.sh --no-usb           don't (default)
#   ./run.sh --rtlsdr           allow NESDR / RTL-SDR dongles (implies --usb)
#   ./run.sh --no-rtlsdr        don't (default)
#   ./run.sh --nrf-sniffer      allow nRF52840 dongles for flashing/sniffing (implies --usb)
#   ./run.sh --no-nrf-sniffer   don't (default)
#   ./run.sh --ev3              allow a LEGO EV3 brick (/dev/ev3, hidraw) and mount the host's
#                               /media/$USER for its UF2 drive
#   ./run.sh --no-ev3           don't (default)
#   ./run.sh --bluetooth        host network + Bluetooth HCI access (default for --bash/--dev/--arduino)
#   ./run.sh --no-bluetooth     don't
#   ./run.sh --camera           allow both camera ports (/dev/video*, /dev/media*, dma_heap) for libcamera
#   ./run.sh --no-camera        don't (default)
#   ./run.sh --port 5173        publish a container port on the host (127.0.0.1), repeatable
#   ./run.sh --restart unless-stopped   keep it across reboots: detached (-d), no --rm
#                                       (policies: no, always, unless-stopped, on-failure)
#   ./run.sh --force            replace the existing container of this project (any flavor)
#                               with the one started now; the home volume and the workspace stay
#
#
# Devices: the ROCm flavor passes /dev/kfd and the GPU nodes through, with the groups
# that own them on this host. Serial and USB are not passed one by one: access to
# every ttyUSB* (major 188), ttyACM* (major 166) and USB (189) device is allowed with
# a device cgroup rule, and the entrypoint mknods the nodes in the container, so
# boards plugged in or re-enumerated after start work without a restart. Nothing
# from the host's /dev is mounted. The agents' containers (built outside this project)
# are configured in the same terms, but without these cgroup rules, which rootless
# Podman cannot apply; see PLAN.md, "Open: remote agents".
#
# Serial: access to every ttyUSB* (major 188) and ttyACM* (major 166) is
# allowed with a device cgroup rule, and the entrypoint mknods
# /dev/ttyUSB0..N and /dev/ttyACM0..N in the container. Boards plugged in or
# re-enumerated after start work without a restart. Nothing from the host's
# /dev is mounted.
#
# USB: the power meters (JT-UM120, FNIRSI) are HID devices that usb_logger reads
# through libusb. The entrypoint mknods /dev/bus/usb/<bus>/<dev> for the meters present
# (usb-meter-nodes.sh), owned by the container's dialout group. A replugged meter needs
# `usb-meter-nodes` run again. Opt-in, because the rule lets the container open any USB
# device on the host.
#
# EV3: the LEGO EV3 brick (0694:0005) is a HID device. A device cgroup rule
# allows the hidraw char major (dynamic, read from /proc/devices), and the
# entrypoint mknods /dev/hidrawN for the brick only (group plugdev) plus a
# /dev/ev3 symlink, then keeps them current every 2 s, so replugging and
# plugging in after start work (see hidraw-nodes.sh). The rule lets the
# container open every hidraw device on the host (keyboards too), which is why
# it's opt-in. Its UF2 drive is not passed as a block device: the host mounts
# it, and /media/$USER (EV3_MEDIA) is bind-mounted at /media/host with rslave
# propagation, so drives mounted after start show up.
#
# Bluetooth: HCI adapters (hci0) live in the host's network namespace, so
# --bluetooth runs the container with --network host, which drops the
# container's network isolation. It also adds NET_ADMIN and NET_RAW for the raw
# HCI socket, and seccomp=unconfined in case Docker's default profile blocks
# AF_BLUETOOTH. Keep bluetoothd running on the host. Opt-out with --no-bluetooth.
#
# The flavor and the options (--rocm/--bash/--dev/--arduino/--espidf/--android/--web,
# --build/--update, --[no-]ssh-agent, --[no-]serial, --[no-]usb, --[no-]bluetooth)
# come first, in any order. "docker buildx bake" on its own builds the bash image
# (the default group); see docker-bake.hcl for the others.
#
# Environment overrides:
#   WORKSPACE      host directory to work in        (default: $PWD)
#   IMAGE_REPO     image repository                  (default: aicli-pod)
#   IMAGE          full image tag                    (default: $IMAGE_REPO:<bash|rocm|dev|arduino|espidf|android>)
#   DOCKER_PLATFORM linux/amd64 or linux/arm64        (default: this host's; rocm, espidf and android are amd64 only)
#   PORTS          container ports to publish on 127.0.0.1, space-separated
#                  (default: none; e.g. PORTS="5173 8080" for a dev server)
#   NAME           container name                    (default: aicli-pod-<flavor>-<workspace>)
#   SSH_AGENT      1 shares $SSH_AUTH_SOCK, 0 doesn't (default: 1)
#   SSH_KNOWN_HOSTS 1 also mounts your ~/.ssh/known_hosts read-only (default: 0)
#   SERIAL         1 allows serial boards, 0 doesn't (default: 1 for arduino and espidf, 0 otherwise)
#   SERIAL_MAX     device nodes created per serial type (default: 8)
#   USB            1 allows USB power meters, 0 doesn't (default: 0)
#   RTLSDR         1 allows RTL-SDR dongles, 0 doesn't (default: 0)
#   RTLSDR_IDS     RTL-SDR vid:pid list          (default: "0bda:2838 0bda:2832")
#   NRF_SNIFFER    1 allows nRF52840 dongles, 0 doesn't (default: 0)
#   NRF_IDS        nRF52840 vid:pid list         (default: "1915:521f 1915:522a", the Nordic DFU bootloader and the running sniffer)
#   EV3            1 allows a LEGO EV3 brick, 0 doesn't (default: 0)
#   EV3_IDS        EV3 vid:pid list              (default: "0694:0005")
#   EV3_MEDIA      host directory where its UF2 drive gets mounted, mounted at /media/host
#                  (default: /media/$USER; empty: don't mount)
#   BLUETOOTH      1 gives Bluetooth access (host network), 0 doesn't (default: 1 for bash/dev/arduino, 0 otherwise)
#   CAMERA         1 passes the camera nodes (both ports), 0 doesn't (default: 0)
#   ALL_PROXY, HTTP_PROXY, HTTPS_PROXY, NO_PROXY (and lowercase)
#                  passed into the container, and used by "docker buildx bake" for
#                  the image build (default: none). A proxy on 127.0.0.1 or localhost
#                  is rewritten to host.docker.internal for the container (not with
#                  host networking). Built into the image history at build time, so no
#                  credentials in the URL.
#   TZ             timezone inside the container, e.g. Europe/Brussels
#                                                 (default: this host's, from TZ, /etc/localtime or /etc/timezone)
#   AGENT_USER     user name inside the image        (default: agent)
#   BUILDER        buildx builder to build with      (default: the active one)
#   DOCKER_ARGS    extra "docker run" arguments, word-split
#   WORKSPACE_DIR  the workspace's path in the container (default: /work/<name>, <name> the
#                  workspace's directory name without .git)
#   WORKSPACE_VOLUME  a docker volume mounted there instead of the host directory (default: none)
#   HOME_VOLUME    a docker volume mounted at the container user's home (default: none; the
#                  agent's credentials and its work directory live there, see agent.sh)
#   DETACH         1 runs in the background (-d, --restart unless-stopped) instead of --rm and
#                  -i/-it (default: 0)
#
set -euo pipefail

here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)

flavor=bash
build=0
ssh_agent=${SSH_AGENT:-1}
serial=${SERIAL:-}
usb=${USB:-0}
rtlsdr=${RTLSDR:-0}
rtlsdr_ids=${RTLSDR_IDS:-"0bda:2838 0bda:2832"}   # RTL2832U: NESDR SMArt (2838), NESDR (2832)
nrf_sniffer=${NRF_SNIFFER:-0}
nrf_ids=${NRF_IDS:-"1915:521f 1915:522a"}         # Nordic nRF52840 Dongle: DFU bootloader, sniffer firmware
ev3=${EV3:-0}
ev3_ids=${EV3_IDS:-"0694:0005"}                   # LEGO MINDSTORMS EV3 brick
ev3_media=${EV3_MEDIA-/media/${USER:-$(id -un)}}
bluetooth=${BLUETOOTH:-}
camera=${CAMERA:-}
restart=no
force=0
refresh=()
ports=()
read -ra ports_env <<<"${PORTS:-}"
ports+=("${ports_env[@]}")
n=$#
i=0
n_a=()
while [ $i -lt $n ]; do
    case "$1" in
        --rocm)    flavor=rocm; shift; n=$((n-1)); ;;
        --bash)    flavor=bash; shift; n=$((n-1)); ;;
        --dev)     flavor=dev; shift; n=$((n-1)); ;;
        --arduino) flavor=arduino; shift; n=$((n-1)); ;;
        --espidf)  flavor=espidf; shift; n=$((n-1)); ;;
        --android) flavor=android; shift; n=$((n-1)); ;;
        --web)     flavor=dev; shift; n=$((n-1)); ;;   # the dev image includes the web UI tools
        --build)   build=1; shift; n=$((n-1)); ;;
        --update)  build=1; refresh=(--pull); shift; n=$((n-1)); ;;
        --ssh-agent)    ssh_agent=1; shift; n=$((n-1)); ;;
        --no-ssh-agent) ssh_agent=0; shift; n=$((n-1)); ;;
        --serial)    serial=1; shift; n=$((n-1)); ;;
        --no-serial) serial=0; shift; n=$((n-1)); ;;
        --usb)       usb=1; shift; n=$((n-1)); ;;
        --no-usb)    usb=0; shift; n=$((n-1)); ;;
        --rtlsdr)    rtlsdr=1; shift; n=$((n-1)); ;;
        --no-rtlsdr) rtlsdr=0; shift; n=$((n-1)); ;;
        --nrf-sniffer)    nrf_sniffer=1; shift; n=$((n-1)); ;;
        --no-nrf-sniffer) nrf_sniffer=0; shift; n=$((n-1)); ;;
        --ev3)          ev3=1; shift; n=$((n-1)); ;;
        --no-ev3)       ev3=0; shift; n=$((n-1)); ;;
        --bluetooth)    bluetooth=1; shift; n=$((n-1)); ;;
        --no-bluetooth) bluetooth=0; shift; n=$((n-1)); ;;
        --camera)       camera=1; shift; n=$((n-1)); ;;
        --no-camera)    camera=0; shift; n=$((n-1)); ;;
        --port)         shift; ports+=("$1"); shift; n=$((n-2)); ;;
        --restart)      shift; restart=${1:-}; shift; n=$((n-2)); ;;
        --force)        force=1; shift; n=$((n-1)); ;;
        *)
            i=$((i+1));
            n_a+=("$1");
            shift;
            ;;
    esac
done

case "$restart" in
    no|always|unless-stopped|on-failure|on-failure:*) ;;
    *) echo "run.sh: bad --restart policy: '$restart' (no, always, unless-stopped, on-failure)" >&2; exit 2 ;;
esac

IMAGE_REPO=${IMAGE_REPO:-aicli-pod}
IMAGE=${IMAGE:-$IMAGE_REPO:$flavor}
WORKSPACE=$(readlink -f "${WORKSPACE:-$PWD}")
AGENT_USER=${AGENT_USER:-agent}
BUILDER=${BUILDER:-}
# Build for this host's architecture (amd64 is the bake default). DOCKER_PLATFORM
# overrides it; linux/arm64 on an amd64 host needs binfmt/qemu and is slow.
case "$(uname -m)" in
    x86_64|amd64)  host_arch=amd64 ;;
    aarch64|arm64) host_arch=arm64 ;;
    *) echo "run.sh: unsupported host architecture: $(uname -m)" >&2; exit 2 ;;
esac
DOCKER_PLATFORM=${DOCKER_PLATFORM:-linux/$host_arch}
case "$DOCKER_PLATFORM" in
    linux/amd64|linux/arm64) ;;
    *) echo "run.sh: bad DOCKER_PLATFORM: $DOCKER_PLATFORM (linux/amd64 or linux/arm64)" >&2; exit 2 ;;
esac
arch=${DOCKER_PLATFORM#linux/}
if [ "$arch" = arm64 ]; then
    case "$flavor" in
        rocm|espidf|android) echo "run.sh: $flavor is amd64 only; there is no arm64 build" >&2; exit 2 ;;
    esac
fi
SERIAL_MAX=${SERIAL_MAX:-8}
if [ -z "$serial" ]; then
    { [ "$flavor" = arduino ] || [ "$flavor" = espidf ]; } && serial=1 || serial=0
fi
if [ -z "$bluetooth" ]; then
    { [ "$flavor" = bash ] || [ "$flavor" = dev ] || [ "$flavor" = arduino ]; } && bluetooth=1 || bluetooth=0
fi
# A host with no Bluetooth controller gives the container nothing, and the
# cause is on the host (the usual one: the firmware package is missing, so the
# driver binds but the controller never comes up). Warn, don't stop.
if [ "$bluetooth" = 1 ]; then
    bt_missing=0
    if command -v btmgmt >/dev/null 2>&1; then
        bt_info=$(btmgmt info 2>/dev/null || true)
        if [ -n "$bt_info" ]; then
            if [[ "$bt_info" == *"0 items"* ]]; then bt_missing=1; fi
        elif ! compgen -G '/sys/class/bluetooth/hci*' >/dev/null; then
            bt_missing=1
        fi
    elif ! compgen -G '/sys/class/bluetooth/hci*' >/dev/null; then
        bt_missing=1
    fi
    if [ "$bt_missing" = 1 ]; then
        echo "run.sh: warning: no Bluetooth controller is up on this host, so the container gets none." >&2
        echo "  on the host: sudo btmgmt info; sudo dmesg -T | grep -i -E 'firmware|btusb|hci'" >&2
        echo "  'Failed to load firmware' means the firmware package is missing (Ubuntu: linux-firmware)" >&2
    fi
fi
if [ -z "$camera" ]; then
    camera=0
fi

# ~/rocm-hip.git -> /work/rocm-hip
ws_name=$(basename "$WORKSPACE")
ws_name=${ws_name%.git}
NAME=${NAME:-aicli-pod-$flavor-$(tr -c 'a-zA-Z0-9_.\n-' '-' <<<"$ws_name")}
container_home=/home/$AGENT_USER
container_ws=${WORKSPACE_DIR:-/work/$ws_name}
HOME_VOLUME=${HOME_VOLUME:-}
detach=${DETACH:-0}
# DETACH=1 is --restart unless-stopped, detached; --restart POLICY replaces it.
[ "$detach" = 1 ] && [ "$restart" = no ] && restart=unless-stopped

# The image user can't be root; fall back to 1000 if run as root.
uid=$(id -u); gid=$(id -g)
[ "$uid" = 0 ] && uid=1000
[ "$gid" = 0 ] && gid=1000

# apt reads only http_proxy and https_proxy. If ALL_PROXY is an http(s) proxy and
# they're unset, use it for them too (socks proxies are left alone: apt can't use them).
if [[ "${ALL_PROXY:-}" == http* ]]; then
    [ -n "${http_proxy:-}" ] || http_proxy=$ALL_PROXY
    [ -n "${https_proxy:-}" ] || https_proxy=$ALL_PROXY
fi

# Rebuild when the image is missing or is for the other architecture (same tag).
have_arch=$(docker image inspect -f '{{.Architecture}}' "$IMAGE" 2>/dev/null || true)
if [ "$build" = 1 ] || [ "$have_arch" != "$arch" ]; then
    # docker-bake.hcl holds the build definition. Uses the same builder as a
    # plain "docker buildx bake" (the active one) unless BUILDER is set, so
    # both share one build cache.
    nrfutil_refresh=${NRFUTIL_REFRESH:-0}
    [ ${#refresh[@]} -gt 0 ] && nrfutil_refresh=$(date +%s)
    (
        cd "$here"
        IMAGE_REPO=$IMAGE_REPO AGENT_USER=$AGENT_USER DOCKER_PLATFORM=$DOCKER_PLATFORM \
        ALL_PROXY=${ALL_PROXY:-} all_proxy=${all_proxy:-} HTTP_PROXY=${HTTP_PROXY:-} HTTPS_PROXY=${HTTPS_PROXY:-} \
        http_proxy=${http_proxy:-} https_proxy=${https_proxy:-} NO_PROXY=${NO_PROXY:-} no_proxy=${no_proxy:-} \
        AGENT_UID=$uid AGENT_GID=$gid \
        NRFUTIL_REFRESH=$nrfutil_refresh \
            docker buildx bake ${BUILDER:+--builder "$BUILDER"} "${refresh[@]}" \
                --set "$flavor.tags=$IMAGE" "$flavor"
    )
fi

# One container per project (NAME), whatever its flavor. If one exists, docker
# would refuse the new one: --force replaces it (stop + rm), otherwise say how
# to start the existing one. The home volume and the workspace are not touched.
if docker container inspect "$NAME" >/dev/null 2>&1; then
    if [ "$force" = 1 ]; then
        old=$(docker container inspect -f '{{.Config.Image}}' "$NAME")
        docker rm -f "$NAME" >/dev/null
        echo "run.sh: replaced container $NAME ($old) with $IMAGE" >&2
    else
        state=$(docker container inspect -f '{{.State.Status}}, image {{.Config.Image}}' "$NAME")
        echo "run.sh: container $NAME already exists ($state)." >&2
        echo "  start it:          docker start $NAME   (attach: docker attach $NAME)" >&2
        echo "  replace it with $IMAGE: add --force" >&2
        exit 1
    fi
fi

# shellcheck disable=SC2054  # commas in --tmpfs options are intentional
args=(
    --init
    --name "$NAME"
    --hostname "$NAME"
    --tmpfs /tmp:rw,suid,exec,size=1G
    --tmpfs /var/tmp:rw,suid,exec,size=1G
    -v "${WORKSPACE_VOLUME:-$WORKSPACE}:$container_ws"
    -w "$container_ws"
    -e TERM="${TERM:-xterm-256color}"
)

# -i or -it: whether the terminal is there, and not when the container is
# detached (a detached one has no terminal to attach). --rm or --restart POLICY
# is decided at the end, since docker refuses the two together.
if [ "$restart" = no ]; then
    if [ -t 0 ] && [ -t 1 ]; then
        args+=(-it)
    else
        args+=(-i)
    fi
fi

# Pass devices through and add whatever groups own them on *this* host
# (replaces the hardcoded --group-add 109/986/992).
declare -A gids=()
add_dev() {
    local dev=$1
    [ -c "$dev" ] || return 0
    args+=(--device="$dev")
    local gid
    gid=$(stat -c %g "$dev")
    [ "$gid" != 0 ] && gids[$gid]=1
    return 0
}

case "$flavor" in
    rocm)
        add_dev /dev/kfd                              # ROCm compute
        for d in /dev/dri/card* /dev/dri/renderD*; do # GPU
            add_dev "$d"
        done
        args+=(
            --security-opt seccomp=unconfined
            --ipc=host
            --ulimit memlock=-1:-1
            --ulimit stack=67108864:67108864
            --ulimit nofile=65536:65536
        )
        ;;
    dev)
        # Firefox (Playwright, in the dev image) uses /dev/shm; Docker's 64 MB
        # default makes it crash on larger pages.
        args+=(--shm-size=1g)
        ;;
esac

# Cameras (libcamera): both CSI ports' video, media and v4l-subdev nodes (the
# sensors are subdevs, libcamera opens them), and the DMA heaps its buffers come
# from. Nodes that don't exist are skipped, so this is safe with one camera or none.
if [ "$camera" = 1 ]; then
    cam_nodes=()
    for d in /dev/video* /dev/media* /dev/v4l-subdev* /dev/dma_heap/*; do
        [ -c "$d" ] && cam_nodes+=("$d")
        add_dev "$d"
    done
    echo "run.sh: camera nodes passed: ${#cam_nodes[@]} (${cam_nodes[*]:-none})" >&2
    # libcamera reads each media device's udev properties from /run/udev/data;
    # without the host's udev database it finds no camera. Read-only is enough.
    if [ -d /run/udev ]; then
        args+=(-v /run/udev:/run/udev:ro)
    fi
    # CAMERA_DEBUG=1 turns on libcamera's log, to see why a camera is not found
    if [ "${CAMERA_DEBUG:-0}" = 1 ]; then
        args+=(-e 'LIBCAMERA_LOG_LEVELS=*:WARNING,RPI:DEBUG,PipelineHandler:DEBUG')
    fi
fi

# Serial boards: allow whole device types (name:major), not single devices,
# so boards plugged in later work too. The entrypoint creates the nodes.
# Don't add ttyS (major 4): it shares its major with the virtual consoles.
if [ "$serial" = 1 ]; then
    serial_types=(ttyUSB:188 ttyACM:166)
    for t in "${serial_types[@]}"; do
        args+=(--device-cgroup-rule "c ${t#*:}:* rmw")
    done
    args+=(-e "SERIAL_NODES=${serial_types[*]}" -e "SERIAL_MAX=$SERIAL_MAX")
    # said, so a start shows what was asked for: the rule is only as good as the
    # daemon that applies it (a rootless one cannot), and the nodes are the
    # entrypoint's, not the rule's
    echo "run.sh: serial: cgroup rules for ${serial_types[*]} asked (the entrypoint makes the nodes)" >&2
fi

# RTL-SDR dongles and nRF52840 dongles: same USB nodes as the meters, with their
# IDs added to the list usb-meter-nodes looks for (USB_EXTRA_IDS). The host's
# dvb_usb_rtl28xxu driver may claim an RTL-SDR first; librtlsdr detaches it from
# inside the container. An nRF52840 dongle shows up as ttyACM once its sniffer
# firmware runs (covered by --serial); the bootloader ID is for flashing it.
extra_ids=()
if [ "$rtlsdr" = 1 ]; then
    usb=1
    read -ra rtl_list <<<"$rtlsdr_ids"
    extra_ids+=("${rtl_list[@]}")
fi
if [ "$nrf_sniffer" = 1 ]; then
    usb=1
    read -ra nrf_list <<<"$nrf_ids"
    extra_ids+=("${nrf_list[@]}")
fi
if [ ${#extra_ids[@]} -gt 0 ]; then
    args+=(-e "USB_EXTRA_IDS=${extra_ids[*]}")
fi

# USB power meters: the entrypoint makes their /dev/bus/usb nodes (USB_METERS).
if [ "$usb" = 1 ]; then
    args+=(--device-cgroup-rule "c 189:* rmw" -e USB_METERS=1)
    echo "run.sh: usb: cgroup rule for major 189 asked (the entrypoint makes the nodes)" >&2
fi

# LEGO EV3: allow the hidraw major; the entrypoint makes the brick's nodes
# (HIDRAW_IDS). The UF2 drive: bind-mount the host's media directory.
if [ "$ev3" = 1 ]; then
    hidraw_major=$(awk '$2 == "hidraw" { print $1 }' /proc/devices)
    if [ -n "$hidraw_major" ]; then
        args+=(--device-cgroup-rule "c $hidraw_major:* rmw" -e "HIDRAW_IDS=$ev3_ids")
        echo "run.sh: ev3: cgroup rule for hidraw major $hidraw_major asked (the entrypoint makes the nodes)" >&2
    else
        echo "run.sh: warning: no hidraw driver on this host, so --ev3 passes no HID device." >&2
    fi
    if [ -d "$ev3_media" ]; then
        args+=(-v "$ev3_media:/media/host:rslave")
    else
        echo "run.sh: warning: $ev3_media doesn't exist, so the EV3's UF2 drive isn't mounted (set EV3_MEDIA)." >&2
    fi
fi

# Bluetooth HCI: host network namespace, raw HCI socket caps, and the bluetooth
# group (109 on this host) for adapter access.
if [ "$bluetooth" = 1 ]; then
    # Host networking copies the host's /etc/hosts, which has no entry for the
    # container hostname, so sudo warns "unable to resolve host". Add one.
    args+=(--network host
        --add-host "$NAME:127.0.0.1"
        --cap-add NET_ADMIN --cap-add NET_RAW
        --security-opt seccomp=unconfined)
    gids[109]=1
fi

# Add the groups that own the passed-through devices (and bluetooth, above).
for g in "${!gids[@]}"; do
    args+=(--group-add "$g")
done

# Nothing of your home directory is mounted, ever, also not read-only: of the host the container gets the
# workspace only (and the ssh-agent's socket, when shared). What it needs to keep is in docker volumes.
[ -n "$HOME_VOLUME" ] && args+=(-v "$HOME_VOLUME:$container_home")

# Your git name and address, as git has them for the workspace, go along as environment
if command -v git >/dev/null 2>&1; then
    git_name=${GIT_AUTHOR_NAME:-$(git -C "$WORKSPACE" config user.name 2>/dev/null || true)}
    git_email=${GIT_AUTHOR_EMAIL:-$(git -C "$WORKSPACE" config user.email 2>/dev/null || true)}
    [ -n "$git_name" ] && args+=(-e "GIT_AUTHOR_NAME=$git_name" -e "GIT_COMMITTER_NAME=${GIT_COMMITTER_NAME:-$git_name}")
    [ -n "$git_email" ] && args+=(-e "GIT_AUTHOR_EMAIL=$git_email" -e "GIT_COMMITTER_EMAIL=${GIT_COMMITTER_EMAIL:-$git_email}")
fi

# ssh-agent: the socket is mounted, never the keys. The container user has
# your UID, so it can use the socket.
# accept-new trusts unknown hosts on first use (changed keys still fail), so a
# restart never stops at a host key prompt. Your host known_hosts is NOT
# mounted by default: one outdated entry there (e.g. GitHub's old RSA key)
# would turn "unknown, accept" into "changed, refuse". SSH_KNOWN_HOSTS=1
# mounts it read-only as the system-wide file anyway.
if [ "$ssh_agent" = 1 ] && [ -S "${SSH_AUTH_SOCK:-}" ]; then
    case "$(readlink -f -- "$SSH_AUTH_SOCK")" in
        "$(readlink -f -- "$HOME")"/*)
            echo "run.sh: the ssh-agent's socket is in your home directory: not shared with the container" >&2
            ssh_agent=0 ;;
    esac
fi
if [ "$ssh_agent" = 1 ] && [ -S "${SSH_AUTH_SOCK:-}" ]; then
    args+=(-v "$SSH_AUTH_SOCK:/run/ssh-agent.sock" -e SSH_AUTH_SOCK=/run/ssh-agent.sock
        -e "GIT_SSH_COMMAND=${GIT_SSH_COMMAND:-ssh -o StrictHostKeyChecking=accept-new}")
    [ "${SSH_KNOWN_HOSTS:-0}" = 1 ] && [ -f "$HOME/.ssh/known_hosts" ] \
        && args+=(-v "$HOME/.ssh/known_hosts:/etc/ssh/ssh_known_hosts:ro")
fi
# The sandbox of ai.pl (landlock, in the forked tools): off for an agent's container.
# The tools an agent runs are the work of the machine, not of one chat: they need
# /dev/kfd, /dev/bus/usb, the serial ports and the home directory, which the
# workspace-only policy does not allow. AI_SANDBOX=none turns the policy off; a
# value from the environment (DOCKER_ARGS="-e AI_SANDBOX=...") still wins.
args+=(-e "AI_SANDBOX=${AI_SANDBOX:-none}")

# Timezone: the host's, so logs and file times match the host clock. TZ from the
# environment wins; otherwise the zone /etc/localtime (or /etc/timezone) names.

# Timezone: the host's, so logs and file times match the host clock. TZ from the
# environment wins; otherwise the zone /etc/localtime (or /etc/timezone) names.
host_tz=${TZ:-}
if [ -z "$host_tz" ] && [ -L /etc/localtime ]; then
    link=$(readlink -f /etc/localtime)
    case "$link" in
        */zoneinfo/*) host_tz=${link#*/zoneinfo/} ;;
    esac
fi
if [ -z "$host_tz" ] && [ -r /etc/timezone ]; then
    host_tz=$(tr -d '[:space:]' </etc/timezone)
fi
[ -n "$host_tz" ] && args+=(-e "TZ=$host_tz")

# Proxy for downloads (curl, pip, apt): passed through as set here. A proxy on
# this host's loopback is unreachable from a bridge-network container, so point
# it at host.docker.internal, which run.sh maps to the host. With host networking
# (--bluetooth) localhost works as it is.
proxy_vars=(ALL_PROXY all_proxy HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy)
host_net=0
[ "$bluetooth" = 1 ] && host_net=1
proxy_set=0
for v in "${proxy_vars[@]}"; do
    val=${!v:-}
    [ -n "$val" ] || continue
    proxy_set=1
    if [ "$host_net" = 0 ]; then
        val=$(sed -E 's#(^|[:/@])(127\.0\.0\.1|localhost)([:/]|$)#\1host.docker.internal\3#' <<<"$val")
    fi
    args+=(-e "$v=$val")
done
if [ "$proxy_set" = 1 ] && [ "$host_net" = 0 ]; then
    args+=(--add-host host.docker.internal:host-gateway)
fi

# Published ports: bound to 127.0.0.1 on the host, so a dev server in the
# container opens at http://127.0.0.1:<port> there. Dev servers must listen
# on 0.0.0.0 (not localhost) inside the container to be reachable.
for p in "${ports[@]}"; do
    [[ "$p" =~ ^[0-9]+$ ]] || { echo "run.sh: bad port: $p" >&2; exit 2; }
    args+=(-p "127.0.0.1:$p:$p")
done

# --restart POLICY keeps the container across reboots; it runs detached (-d).
if [ "$restart" != no ]; then
    args+=(-d --restart "$restart")
fi

# shellcheck disable=SC2206
[ -n "${DOCKER_ARGS:-}" ] && args+=($DOCKER_ARGS)

# Without a restart policy the container is removed when it exits (--rm), since
# docker refuses --rm together with --restart. A --restart in the args counts too.
policy=$restart
for ((i = 0; i < ${#args[@]}; i++)); do
    case "${args[i]}" in
        --restart=*) policy=${args[i]#--restart=} ;;
        --restart)   policy=${args[i+1]:-no} ;;
    esac
done
[ "$policy" = no ] && args=(--rm "${args[@]}")

exec docker run "${args[@]}" "$IMAGE" "${n_a[@]}"
