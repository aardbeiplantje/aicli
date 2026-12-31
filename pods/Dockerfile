# The images of this directory (pods/): the base image, an Ubuntu 24.04 with the general dev tools
# (the compiler, the interpreters, the analysers, perl and its modules, ai.pl's runtime) and ai.pl
# with its modules, fetched from this project's repository on GitHub at the commit AICLI_REF.
# The device images add their own programs and their devices' side (see README.md); they are
# built on the base image, except rocm, which is built on the ROCm image: the same ai.pl layer
# goes on that image too (it has perl and bash, the layer adds what ai.pl loads).
#
# The layers, bottom up:
#   fetch   the repository's files of AICLI_REF (curl is only here, not in the images)
#   code    the files of ai.pl and the entrypoint, nothing else (a scratch stage)
#   aicli   ROOT_IMAGE + the runtime packages of ai.pl + the user (no ai.pl yet)
#   base    aicli + the general dev tools + code: the image of the bash target too
#   dev     base + Rust, Node.js, Go, rtl-sdr, Playwright with Firefox (the full dev image)
#   espidf  base + ESP-IDF (idf.py, toolchains for ESP_IDF_TARGETS), amd64 only
#   arduino, android, rocm   base or aicli + their programs + code
#
# base and dev are the same shape as the claude-agent images of the same name: the general dev
# tools for every image, the web tools (Rust, Node.js, Go, Playwright) in dev. An agent of the
# bash image can build C/C++ and run Python and Perl; an agent of the dev image can also build
# Rust and Node projects and check web UIs with Firefox.
#
# code is the LAST layer of every image, so a new AICLI_REF rebuilds only that layer and the perl
# check, not the packages and toolchains under it.
#
# docker-bake.hcl sets the build arguments: ROOT_IMAGE is the image the aicli layer is put on.

ARG ROOT_IMAGE=ubuntu:24.04
ARG FETCH_IMAGE=debian:trixie-slim

# --------------------------------------------------------------------------
# fetch: ai.pl and the modules it loads, from the repository archive of one commit (pinned, so the
# same ai.pl in every build until AICLI_REF is changed). Its layout is the one of the main image:
# the modules at /, the templates and the web page under /ai. Copied into the images as /.
FROM ${FETCH_IMAGE} AS fetch
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*
# (after the packages above, so a new AICLI_REF does not run them again)
ARG AICLI_REPO=https://github.com/aardbeiplantje/aicli
ARG AICLI_REF=480a2939782d1da8ddc14788deeb202c9d45fff7
RUN set -eux; \
    tmp=$(mktemp -d); \
    curl -fsSL "${AICLI_REPO}/archive/${AICLI_REF}.tar.gz" -o "$tmp/src.tar.gz"; \
    mkdir "$tmp/src"; \
    tar -xzf "$tmp/src.tar.gz" -C "$tmp/src" --strip-components=1; \
    mkdir -p /out; \
    install -m 0755 "$tmp/src/ai.pl" /out/ai.pl; \
    install -m 0644 "$tmp/src/ai.pm" "$tmp/src/health.pm" "$tmp/src/helper_files.pm" "$tmp/src/helpers.pm" "$tmp/src/highlight.pm" "$tmp/src/live_speech.pm" "$tmp/src/md.pm" "$tmp/src/remote_agent.pm" "$tmp/src/remote_chat.pm" \
        "$tmp/src/remote_bind.pm" "$tmp/src/remote_hub.pm" "$tmp/src/remote_tools.pm" "$tmp/src/remote_tunnel.pm" "$tmp/src/tui.pm" "$tmp/src/utils.pm" "$tmp/src/ui.pm" \
        "$tmp/src/worker.pm" /out/; \
    cp -r "$tmp/src/ai" /out/ai; \
    echo "$(printf %.12s "$AICLI_REF") $(date -u -r "$tmp/src/ai.pl" +%F)" > /out/version; \
    rm -rf "$tmp"

# code: the files of ai.pl's layer, as a stage of their own with nothing in it but them. Every image
# copies it in as its LAST layer (see "code" in each target below), so a new AICLI_REF rebuilds only
# that layer and the perl check of each image, not the packages and toolchains under it.
FROM scratch AS code
COPY --from=fetch /out/ /
COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh
COPY --chmod=0755 usb-meter-nodes.sh /usr/local/bin/usb-meter-nodes
COPY --chmod=0755 hidraw-nodes.sh /usr/local/bin/hidraw-nodes
# --------------------------------------------------------------------------
# aicli: the runtime of ai.pl on ROOT_IMAGE, and the general dev tools every image shares.
# Packages: perl with the modules ai.pl loads (JSON::XS, the curl binding WWW::Curl,
# Term::ReadLine::Gnu for the chat's input), bash, grep and find (the tools of a session),
# ca-certificates (HTTPS to the providers and the broker), and sudo, which the entrypoint uses
# to make the device nodes that run.sh asks for. Then the general development tools (the
# compiler, the interpreters, the analysers), as in the claude-agent images of the same name:
# an agent of any image can build and run what it is asked to. The images that need more
# (Rust, Node.js, Go, ESP-IDF, the device programs) add it in their own stage.
FROM ${ROOT_IMAGE} AS aicli
ARG USERNAME=agent
ARG UID=1000
ARG GID=1000
ENV DEBIAN_FRONTEND=noninteractive
USER root
# Ubuntu's base drops man pages and docs (dpkg excludes); remove that so man, perldoc
# and the packages below keep their documentation.
RUN rm -f /etc/dpkg/dpkg.cfg.d/excludes \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
        ca-certificates curl git sudo less jq python3 python3-serial \
        openssh-client \
        build-essential cmake ninja-build clang perl \
        lua5.4 luajit python-is-python3 \
        python3-dev python3-pip python3-venv \
        fonts-dejavu-core fontconfig \
        ripgrep fd-find file tree zip unzip xz-utils rsync wget patch \
        diffutils procps htop strace lsof git-lfs poppler-utils \
        gdb valgrind clang-format clang-tidy lld ccache pkg-config \
        autoconf automake libtool libtool-bin bear \
        libssl-dev zlib1g-dev libffi-dev libsqlite3-dev sqlite3 \
        liblua5.4-dev luarocks pipx shellcheck shfmt \
        iproute2 iputils-ping dnsutils netcat-openbsd socat \
        cpanminus perl-doc libperl-dev perltidy \
        libdbi-perl libdbd-sqlite3-perl libtext-csv-perl libyaml-libyaml-perl \
        libmoose-perl libreadonly-perl \
        libjson-xs-perl libwww-curl-perl libterm-readline-gnu-perl libdata-uuid-perl \
        libnet-ssleay-perl libcrypt-openssl-rsa-perl libauthen-pam-perl qrencode \
        time man-db manpages tmux vim-tiny gawk psmisc moreutils bc ncdu \
        entr direnv tzdata \
 && { apt-cache show ltrace >/dev/null 2>&1 \
        && apt-get install -y --no-install-recommends ltrace \
        || echo "ltrace is not in this release: skipped" >&2; } \
 && ln -sf /usr/bin/fdfind /usr/local/bin/fd \
 && rm -rf /var/lib/apt/lists/*
# ssh for git (a clone of a new host, without a terminal to ask): the host is accepted and kept at once
RUN install -d -m 0755 /etc/ssh/ssh_config.d \
 && printf 'Host *\n    StrictHostKeyChecking accept-new\n' > /etc/ssh/ssh_config.d/aicli.conf

# Non-root user with the requested UID/GID (docker-bake.hcl passes the host's, so files written
# into a mounted workspace are the host user's). Ubuntu 24.04 images ship an "ubuntu" user at
# uid 1000, which would clash with most host users: it is removed first.
RUN set -eux; \
    if id -u ubuntu >/dev/null 2>&1; then userdel -r ubuntu || userdel ubuntu; fi; \
    if getent group ubuntu >/dev/null; then groupdel ubuntu || true; fi; \
    if ! getent group "${GID}" >/dev/null; then groupadd -g "${GID}" "${USERNAME}"; fi; \
    useradd -m -u "${UID}" -g "${GID}" -s /bin/bash "${USERNAME}"; \
    for g in video render dialout plugdev; do \
        if getent group "$g" >/dev/null; then usermod -aG "$g" "${USERNAME}"; fi; \
    done; \
    echo "${USERNAME} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/${USERNAME}"; \
    chmod 0440 "/etc/sudoers.d/${USERNAME}"

USER ${USERNAME}
ENV HOME=/home/${USERNAME} \
    PATH=/home/${USERNAME}/.local/bin:${PATH} \
    AI_PROMPT_TEMPLATE=coder
WORKDIR /home/${USERNAME}
RUN mkdir -p "${HOME}/work"

# the device nodes that run.sh asks for, then ai.pl (the chat; options such as --agent), or the
# command given. usb-meter-nodes makes the USB meters' nodes, hidraw-nodes the EV3 brick's.
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
# no arguments: ai.pl, the chat (the entrypoint)
CMD []

# --------------------------------------------------------------------------
# base: the general dev tools on ROOT_IMAGE; the bash target of docker-bake.hcl is this too
FROM aicli AS base
# code: ai.pl and its files, the device nodes of the entrypoint (the last layer, see "code" above)
COPY --from=code / /
RUN perl -cw /ai.pl

# --------------------------------------------------------------------------
# dev: the full dev image: base + Go and rtl-sdr from Ubuntu's apt, Node.js LTS from the
# official tarball, Playwright with Firefox (for checking web UIs), Rust (rustup).
# Same shape as the claude-agent image of the same name.
FROM base AS dev
ARG USERNAME=agent
ARG TARGETARCH
ARG NODE_VERSION=22.11.0
ARG PLAYWRIGHT_VERSION=1.56.1
USER root
# qemu-system-arm is amd64 only: on arm64 the dev image skips it. Fonts are for
# screenshots: without them emoji and some scripts are boxes, and Arial/Helvetica
# metrics differ. Firefox (Playwright's build) needs /dev/shm; run.sh sets
# --shm-size for this image.
RUN apt-get update \
 && apt-get install -y --no-install-recommends golang-go \
        rtl-sdr v4l-utils ffmpeg mpv \
        fonts-noto-core fonts-noto-color-emoji fonts-liberation \
 && if [ "${TARGETARCH}" = amd64 ]; then apt-get install -y --no-install-recommends qemu-system-arm; fi \
 && rm -rf /var/lib/apt/lists/*

# Node.js (npm included) into /usr/local, checked against the sha256 list that
# nodejs.org publishes for this version. One tarball per architecture. Ubuntu's
# nodejs is too old for current tooling, so it is not used.
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright \
    NODE_PATH=/usr/local/lib/node_modules
RUN set -eux; \
    cd /tmp; \
    case "${TARGETARCH}" in amd64) node_arch=x64 ;; arm64) node_arch=arm64 ;; *) echo "unsupported: ${TARGETARCH}" >&2; exit 1 ;; esac; \
    base="https://nodejs.org/dist/v${NODE_VERSION}"; \
    tarball="node-v${NODE_VERSION}-linux-${node_arch}.tar.xz"; \
    curl -fsSLO "${base}/${tarball}"; \
    curl -fsSLO "${base}/SHASUMS256.txt"; \
    grep " ${tarball}\$" SHASUMS256.txt | sha256sum -c -; \
    tar -xJf "${tarball}" -C /usr/local --strip-components=1 --no-same-owner; \
    rm -f "${tarball}" SHASUMS256.txt; \
    node --version; npm --version

# Playwright and its Firefox build, in /opt so it doesn't live in the home
# volume and is readable by the agent user. --with-deps installs the shared
# libraries Firefox needs (as root here). Only Firefox is installed.
RUN npm install -g "playwright@${PLAYWRIGHT_VERSION}" \
 && playwright install --with-deps firefox \
 && chmod -R a+rX /opt/ms-playwright \
 && rm -rf /var/lib/apt/lists/* /root/.npm /tmp/* \
 && playwright --version
USER ${USERNAME}

# Rust (rustc, cargo, clippy, rustfmt) via rustup, for the user, stable channel.
RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile default --default-toolchain stable \
 && "${HOME}/.cargo/bin/cargo" --version
ENV PATH=${HOME}/.cargo/bin:${PATH}

# code: ai.pl (the last layer, see "code" above)
COPY --from=code / /
RUN perl -cw /ai.pl

# --------------------------------------------------------------------------
# espidf: ESP-IDF from a pinned release tag, cloned into ~/esp/esp-idf, with the toolchains
# for ESP_IDF_TARGETS installed under ~/.espressif (both in the image, as with the arduino
# target). amd64 only: run.sh and docker-bake.hcl refuse arm64.
FROM base AS espidf
ARG USERNAME=agent
ARG ESP_IDF_VERSION=v6.0.3
ARG ESP_IDF_TARGETS=esp32,esp32s3
USER root
# openocd (from the ESP-IDF tools) needs libusb
RUN apt-get update \
 && apt-get install -y --no-install-recommends libusb-1.0-0 \
 && rm -rf /var/lib/apt/lists/*
USER ${USERNAME}

# export.sh finds IDF_PATH from its own location only under bash (under dash it
# fails with "Could not automatically detect IDF_PATH"), so these steps run in bash.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN git clone --depth 1 --branch "${ESP_IDF_VERSION}" --recursive --shallow-submodules \
        https://github.com/espressif/esp-idf.git "${HOME}/esp/esp-idf" \
 && "${HOME}/esp/esp-idf/install.sh" "${ESP_IDF_TARGETS}" \
 && export IDF_PATH="${HOME}/esp/esp-idf" \
 && . "${IDF_PATH}/export.sh" \
 && idf.py --version

# idf.py and the toolchains on PATH in every login and interactive shell
RUN echo 'export IDF_PATH="$HOME/esp/esp-idf"' >> "${HOME}/.bashrc" \
 && echo '. "$IDF_PATH/export.sh" >/dev/null 2>&1' >> "${HOME}/.bashrc"
SHELL ["/bin/sh", "-c"]

# code: ai.pl (the last layer, see "code" above)
COPY --from=code / /
RUN perl -cw /ai.pl

# --------------------------------------------------------------------------
# rocm: the base layer on the ROCm image (ROOT_IMAGE, see docker-bake.hcl) with a Python venv for the
# agent user: torch, torchvision and torchaudio are the ROCm wheels that go with TheRock (AMD's ROCm
# build), from TheRock's nightly index for one GPU family (TORCH_INDEX; gfx1151 by default). The
# versions are one matching nightly set. The other packages are pinned. numpy stays 1.26.x,
# since pyarrow 17 does not work with NumPy 2.
FROM base AS rocm
ARG USERNAME=agent
ARG UID=1000
ARG GID=1000
ARG TORCH_INDEX=https://rocm.nightlies.amd.com/v2/gfx1151/
ARG TORCH_VERSION=2.9.1+rocm7.13.0a20260513
ARG TORCHVISION_VERSION=0.24.0+rocm7.13.0a20260513
ARG TORCHAUDIO_VERSION=2.9.0+rocm7.13.0a20260513
ARG NUMPY_VERSION=1.26.4
ARG PYARROW_VERSION=17.0.0
ARG SOUNDFILE_VERSION=0.14.0
ARG PILLOW_VERSION=13.0.0
ARG TRANSFORMERS_VERSION=5.5.1
USER root
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 python3-venv python3-pip \
 && rm -rf /var/lib/apt/lists/*
USER ${USERNAME}
# The downloads are large (the torch wheels alone are ~700 MB), so this is split into layers and
# uses a pip cache mount: a failed or timed-out download resumes from the wheels already fetched,
# and finished layers stay cached. Needs the BuildKit builder (the default for docker buildx bake).
RUN python3 -m venv "${HOME}/venv" \
 && "${HOME}/venv/bin/pip" --version
ENV PATH=${HOME}/venv/bin:${PATH} \
    PIP_RETRIES=10 \
    PIP_TIMEOUT=300
# torch, torchvision, torchaudio and numpy (torch's own deps come from the same index)
RUN --mount=type=cache,target=/var/cache/pip-rocm,uid=${UID},gid=${GID} \
    PIP_CACHE_DIR=/var/cache/pip-rocm \
 && pip install --extra-index-url "${TORCH_INDEX}" \
        "torch==${TORCH_VERSION}" "torchvision==${TORCHVISION_VERSION}" \
        "torchaudio==${TORCHAUDIO_VERSION}" "numpy==${NUMPY_VERSION}"
# the rest, from PyPI
RUN --mount=type=cache,target=/var/cache/pip-rocm,uid=${UID},gid=${GID} \
    PIP_CACHE_DIR=/var/cache/pip-rocm \
 && pip install "numpy==${NUMPY_VERSION}" "pyarrow==${PYARROW_VERSION}" \
        "soundfile==${SOUNDFILE_VERSION}" "pillow==${PILLOW_VERSION}" \
        "transformers==${TRANSFORMERS_VERSION}"
# check that the stack imports (no GPU is needed for that)
RUN python -c "import numpy, pyarrow, soundfile, PIL, transformers, torch, torchvision, torchaudio; print('torch', torch.__version__, 'hip', torch.version.hip, '| transformers', transformers.__version__, '| pyarrow', pyarrow.__version__)"
# code: ai.pl (the last layer, see "code" above)
COPY --from=code / /
RUN perl -cw /ai.pl

# --------------------------------------------------------------------------
# arduino: arduino-cli with the ESP32 core, usb_logger for the JT-UM120 and FNIRSI USB power
# meters (usb-multimeter from PyPI, via pipx; pyusb needs libusb), and nrfutil (Nordic), pinned by
# sha256: the device command flashes the nRF52840 dongle's sniffer firmware, and ble-sniffer reads
# its serial output. The devices come from run.sh (--arduino), not from the image.
FROM base AS arduino
ARG USERNAME=agent
ARG ARDUINO_CLI_VERSION=1.5.1
ARG ARDUINO_BOARD_URLS="https://espressif.github.io/arduino-esp32/package_esp32_index.json"
ARG ARDUINO_CORES="esp32:esp32"
ARG USB_METER_VERSION=3.0.0
ARG NRFUTIL_URL="https://files.nordicsemi.com/artifactory/swtools/external/nrfutil/executables/x86_64-unknown-linux-gnu/nrfutil-x86_64-unknown-linux-gnu-1.4.2-8a9090a"
ARG NRFUTIL_SHA256=a14996288928a92081cadeefd2dd37fcb54ee99a568fd4eaa6fb9586a51fba57
ARG NRFUTIL_DEVICE=device=2.17.5
ARG NRFUTIL_REFRESH=0
USER root
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl python3 python3-venv pipx libusb-1.0-0 \
 && rm -rf /var/lib/apt/lists/*
USER ${USERNAME}

# arduino-cli from the official GitHub release
RUN mkdir -p "${HOME}/.local/bin" \
 && curl -fsSL "https://github.com/arduino/arduino-cli/releases/download/v${ARDUINO_CLI_VERSION}/arduino-cli_${ARDUINO_CLI_VERSION}_Linux_64bit.tar.gz" \
      | tar -xz -C "${HOME}/.local/bin" arduino-cli \
 && arduino-cli version

# board cores (ESP32 by default)
RUN arduino-cli config init \
 && arduino-cli config set board_manager.additional_urls ${ARDUINO_BOARD_URLS} \
 && arduino-cli core update-index \
 && arduino-cli core install ${ARDUINO_CORES} \
 && arduino-cli cache clean \
 && arduino-cli core list

# usb_logger (the rsfzi/JT-UM120-usb-power-data-logger project), into ~/.local/bin via pipx;
# pyusb talks to the meter through libusb, which needs its shared library
RUN pipx install "usb-multimeter==${USB_METER_VERSION}" \
 && usb_logger --help >/dev/null

# nrfutil, installed for the agent user in ~/.local/bin (on PATH). Its launcher is pinned by
# sha256; it is then upgraded to the latest release, and ble-sniffer is installed at latest.
# Changing NRFUTIL_REFRESH ("run.sh --update") re-runs the upgrade and the ble-sniffer install.
RUN echo "nrfutil refresh: ${NRFUTIL_REFRESH}" \
 && mkdir -p "${HOME}/.local/bin" \
 && curl -fsSL -o "${HOME}/.local/bin/nrfutil" "${NRFUTIL_URL}" \
 && echo "${NRFUTIL_SHA256}  ${HOME}/.local/bin/nrfutil" | sha256sum -c - \
 && chmod 0755 "${HOME}/.local/bin/nrfutil" \
 && nrfutil self-upgrade \
 && nrfutil install "${NRFUTIL_DEVICE}" \
 && nrfutil install ble-sniffer --force \
 && nrfutil device --help >/dev/null \
 && nrfutil ble-sniffer --help >/dev/null

# code: ai.pl (the last layer, see "code" above)
COPY --from=code / /
RUN perl -cw /ai.pl

# --------------------------------------------------------------------------
# android: JDK 21 (the image's; the current Android Gradle Plugin and Gradle 8.14 run on it), the SDK command-line tools with
# one platform, build tools and platform-tools (adb), and Gradle. The SDK and Gradle live in the
# user's home, so sdkmanager can add platforms without root. Phones are not reachable over USB
# here (no device passthrough for them): use wireless debugging, adb pair and adb connect to the
# phone's IP:port.
FROM base AS android
ARG USERNAME=agent
ARG ANDROID_CMDLINE_TOOLS=15859902
ARG ANDROID_PLATFORM=android-35
ARG ANDROID_BUILD_TOOLS=35.0.0
ARG GRADLE_VERSION=8.14.6
USER root
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl unzip openjdk-21-jdk-headless \
 && rm -rf /var/lib/apt/lists/*
USER ${USERNAME}
ENV JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 \
    ANDROID_HOME=${HOME}/android-sdk \
    ANDROID_SDK_ROOT=${HOME}/android-sdk \
    GRADLE_HOME=${HOME}/gradle-${GRADLE_VERSION}
ENV PATH=${GRADLE_HOME}/bin:${ANDROID_HOME}/cmdline-tools/latest/bin:${ANDROID_HOME}/platform-tools:${PATH}
RUN set -eux; \
    mkdir -p "${ANDROID_HOME}/cmdline-tools"; \
    curl -fsSL -o "${HOME}/cmdline-tools.zip" \
      "https://dl.google.com/android/repository/commandlinetools-linux-${ANDROID_CMDLINE_TOOLS}_latest.zip"; \
    unzip -q "${HOME}/cmdline-tools.zip" -d "${ANDROID_HOME}/cmdline-tools"; \
    mv "${ANDROID_HOME}/cmdline-tools/cmdline-tools" "${ANDROID_HOME}/cmdline-tools/latest"; \
    rm "${HOME}/cmdline-tools.zip"
RUN yes | sdkmanager --licenses >/dev/null \
 && sdkmanager "platform-tools" "platforms;${ANDROID_PLATFORM}" "build-tools;${ANDROID_BUILD_TOOLS}" \
 && adb version
RUN curl -fsSL -o "${HOME}/gradle.zip" \
      "https://services.gradle.org/distributions/gradle-${GRADLE_VERSION}-bin.zip" \
 && unzip -q "${HOME}/gradle.zip" -d "${HOME}" \
 && rm "${HOME}/gradle.zip" \
 && gradle --version

# code: ai.pl (the last layer, see "code" above)
COPY --from=code / /
RUN perl -cw /ai.pl
