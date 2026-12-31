# Two stages share one "system" stage:
#
#   base   small: ai.pl and the basic unix tools (bash, git, curl, text tools).
#   dev    base + the dev tools (python3, C/C++ with make, cmake and pkg-config), image
#          conversion (ImageMagick, ffmpeg), the perl tool's PDL and Audio::Wav, lame,
#          and the list of their modules for the devel tool, made at build time.
#
# The default target (the last stage) is dev, which is what aicli.sh runs. Hardware is
# not in these images: each kind of device (arduino, rocm, android, usb meters, rtl-sdr,
# nrf) is its own image in its own repository, which runs ai.pl as a remote agent.
# docker build --target base gives the small image.
#
# The package installs come before the COPY of ai.pl and ai/ in each stage. Docker
# caches layers in order, so a change to the code would otherwise rebuild every
# install after it. Both stages copy the code themselves (dev does not build on
# base), so a code change rebuilds only the copy and the steps after it.
#
# Ubuntu, not Debian: the specific stages that come later (ROCm, arduino-cli) start
# from Ubuntu images, so the layers share one distribution.

ARG BASE_IMAGE=ubuntu:24.04

# --------------------------------------------------------------------------
FROM ${BASE_IMAGE} AS system
ENV DEBIAN_FRONTEND=noninteractive

# ai.pl dependencies: Perl, the JSON and readline modules, WWW::Curl for the HTTP
# requests, the CA certificates for the HTTPS APIs, and Net::SSLeay for the
# web interface over https (ai.pl --tls-cert); tzdata: the time zones of the settings and the datetime tool
RUN apt-get update && apt-get install -y --no-install-recommends \
        perl libjson-xs-perl libwww-curl-perl libterm-readline-gnu-perl libdata-uuid-perl \
        libnet-ssleay-perl ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/*

# the unix tools the model uses: a shell, the text tools, git, and the network tools
RUN apt-get update && apt-get install -y --no-install-recommends \
        bash ripgrep grep findutils coreutils diffutils patch \
        git openssh-client openssl \
        curl wget socat iproute2 \
    && rm -rf /var/lib/apt/lists/*

# --------------------------------------------------------------------------
FROM system AS base
ENV DEBIAN_FRONTEND=noninteractive

# ai.pl and its modules, named one by one (a glob would also take scratch files)
COPY ai.pl ai.pm health.pm helper_files.pm highlight.pm helpers.pm live_speech.pm md.pm remote_agent.pm remote_bind.pm remote_chat.pm remote_hub.pm remote_tools.pm remote_tunnel.pm tui.pm utils.pm ui.pm worker.pm /
COPY ai /ai
RUN perl -cw /ai.pl

ENV HOME=/ai
USER root
WORKDIR /ai
#ENTRYPOINT ["strace", "-f", "-tt", "-s", "512", "/usr/bin/perl", "/ai.pl"]
ENTRYPOINT ["/usr/bin/perl", "/ai.pl"]

# --------------------------------------------------------------------------
FROM system AS dev
ENV DEBIAN_FRONTEND=noninteractive

# the development tools: python3 (with numpy, scipy and matplotlib: the python tool's numeric work, statistics and
# plots), and the C/C++ toolchain with make, cmake and pkg-config
RUN apt-get update && apt-get install -y --no-install-recommends \
        python3 python3-dev python3-numpy python3-scipy python3-matplotlib python3-pip \
        build-essential clang libssl-dev libperl-dev pkg-config make cmake \
    && rm -rf /var/lib/apt/lists/*

# trimesh (the python tool's meshes: load, repair, check, convert, scale, booleans) and manifold3d (its booleans): not in
# Ubuntu 24.04 (only from 25.04), so pip, pinned to a version and to the SHA-256 of each wheel (amd64 and arm64 for
# manifold3d), wheels only, and --no-deps: numpy stays Ubuntu's. Update a version together with its hashes (PyPI's JSON)
RUN printf '%s\n' \
        'trimesh==5.2.6 --hash=sha256:157a7a72b69928e3664e308635e9ab70cd494fa49d6dbaab8882b6d1e65a7ae4' \
        'manifold3d==4.0.0 --hash=sha256:a254da59383757433c932aada68a3b016495678eeb86d428f287189fefbc6db4 --hash=sha256:39c9e622ec774a602b51ee1d1ea5fe97a77b76e8b02b85f48c6ce357488be0fc' \
        > /tmp/python-requirements.txt \
    && pip install --no-cache-dir --no-deps --require-hashes --only-binary=:all: --break-system-packages \
        -r /tmp/python-requirements.txt \
    && rm /tmp/python-requirements.txt \
    && python3 -c 'import trimesh, manifold3d; trimesh.creation.box().difference(trimesh.creation.icosphere(radius=0.6))'

# image conversion and media: ImageMagick (the convert tool and the image tool), ffmpeg,
# the perl tool's modules, PDL (arrays, FFT) and Audio::Wav (WAV files), lame (an MP3
# encoder), the perl docs, the QR codes (qrencode writes them, the qr_encode tool and the web
# interface's login code; zbarimg, from zbar-tools, reads them, the qr_decode tool), and the pipewire
# recorder (voice), and the documents' text (read_document and translate's file): catdoc (Word .doc, RTF, and xls2csv,
# catppt), poppler-utils (pdftotext)
RUN apt-get update && apt-get install -y --no-install-recommends \
        imagemagick ffmpeg catdoc poppler-utils \
        pdl libaudio-wav-perl lame perl-doc \
        qrencode zbar-tools pipewire-bin \
        tesseract-ocr tesseract-ocr-eng tesseract-ocr-nld tesseract-ocr-deu tesseract-ocr-fra \
    && rm -rf /var/lib/apt/lists/*

# OpenSCAD (the openscad tool): a snapshot, as Ubuntu's 2021.01 needs an X server for a picture and has not the fast
# Manifold backend. The AppImage is unpacked (no FUSE), without its python. Mesa draws the pictures on the CPU (llvmpipe):
# the container has no GPU. The site keeps a snapshot for about a year: when it is gone (404), take a newer one with the
# sum of its .sha256. BOSL2 (BSD-2-Clause): threads, screws, joints, for the models that write the .scad
ARG OPENSCAD_VERSION=2026.12.22
ARG OPENSCAD_SHA256=bb3f25afc6238764088971175202b5694b37d97efc2ecbabacb186a673a69679
ARG BOSL2_VERSION=2.0.794
ARG BOSL2_SHA256=419d1115f0f2444d3046e44cec139d70870c5380e5e0d36790129c119c6b1550
RUN if [ "$(dpkg --print-architecture)" = amd64 ]; then set -e; \
        apt-get update; \
        apt-get install -y --no-install-recommends libegl1 libgl1 libglx0 libopengl0 libegl-mesa0 libgl1-mesa-dri; \
        rm -rf /var/lib/apt/lists/*; \
        cd /opt; \
        curl -fsSL --retry 5 -o openscad.AppImage "https://files.openscad.org/snapshots/OpenSCAD-${OPENSCAD_VERSION}-x86_64.AppImage"; \
        echo "${OPENSCAD_SHA256}  openscad.AppImage" | sha256sum -c; \
        chmod +x openscad.AppImage; \
        ./openscad.AppImage --appimage-extract > /dev/null; \
        rm openscad.AppImage; \
        mv squashfs-root openscad; \
        rm -rf openscad/usr/bin/openscad-python openscad/usr/bin/python* openscad/usr/bin/pip* openscad/usr/bin/pydoc* openscad/usr/bin/2to3* openscad/usr/lib/python3.10; \
        curl -fsSL --retry 5 -o bosl2.tgz "https://github.com/BelfrySCAD/BOSL2/archive/refs/tags/v${BOSL2_VERSION}.tar.gz"; \
        echo "${BOSL2_SHA256}  bosl2.tgz" | sha256sum -c; \
        mkdir -p openscad/usr/share/openscad/libraries/BOSL2; \
        tar xzf bosl2.tgz -C openscad/usr/share/openscad/libraries/BOSL2 --strip-components=1 --wildcards '*/*.scad' '*/LICENSE' --exclude='*/tests/*' --exclude='*/examples/*'; \
        rm bosl2.tgz; \
        chmod -R a+rX openscad; \
        ln -s /opt/openscad/usr/bin/openscad /usr/local/bin/openscad; \
        echo 'cube(1);' > /tmp/t.scad; \
        openscad --render --viewall --autocenter -o /tmp/t.png /tmp/t.scad; \
        test -s /tmp/t.png; \
        printf 'include <BOSL2/std.scad>\ninclude <BOSL2/threading.scad>\nthreaded_rod(d=10, l=10, pitch=2);\n' > /tmp/t.scad; \
        openscad --hardwarnings -o /tmp/t.stl /tmp/t.scad; \
        test -s /tmp/t.stl; \
        rm /tmp/t.scad /tmp/t.png /tmp/t.stl; \
    fi

# stl2goo (the slice tools: .stl to .goo for a resin printer), from stl-slicer (MIT), pinned to a commit: its C engine and
# XS glue built in /opt/stl-slicer, which keeps its profiles next to its lib (stl2goo finds them there), and a link on the
# PATH (stl2goo, and stl-strength for strength_check). No make install: the profiles would not be found. Update STL_SLICER_COMMIT to a newer commit of its main branch.
# The check: a 10 mm cube through inspect and plan, with the progress lines the slice tools read, and through
# stl-strength (a load on a fixed face, its report written)
ARG STL_SLICER_COMMIT=88e78a9fae45de1fedd808d89cb206d64febcce9
RUN set -e; \
    git init -q /opt/stl-slicer; \
    cd /opt/stl-slicer; \
    git fetch -q --depth 1 https://github.com/aardbeiplantje/stl-slicer.git "${STL_SLICER_COMMIT}"; \
    git checkout -q FETCH_HEAD; \
    test "$(git rev-parse HEAD)" = "${STL_SLICER_COMMIT}"; \
    rm -rf .git; \
    perl Makefile.PL > /dev/null; \
    make > /dev/null; \
    rm -f src/*.o; \
    chmod -R a+rX /opt/stl-slicer; \
    ln -s /opt/stl-slicer/bin/stl2goo /usr/local/bin/stl2goo; \
    ln -s /opt/stl-slicer/bin/stl-strength /usr/local/bin/stl-strength; \
    mkdir -p /tmp/s/slices; \
    cd /tmp/s; \
    perl -e 'my @v = map {[map {$_ * 10} @$_]} ([0,0,0],[1,0,0],[1,1,0],[0,1,0],[0,0,1],[1,0,1],[1,1,1],[0,1,1]); \
        my @f = ([0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]); \
        print "\0" x 80, pack("V", scalar @f), map {pack("f<12 v", 0, 0, 0, map(@{$v[$_]}, @$_), 0)} @f' > cube.stl; \
    stl2goo inspect --stl /tmp/s/cube.stl --dir /tmp/s/slices --name t --progress 2> err.txt > out.json; \
    grep -q '^progress: part 1/1: orientation$' err.txt; \
    stl2goo plan --job /tmp/s/slices/t --choices '{"parts":[{"orient":"c0"}]}' --progress > out.json; \
    grep -q '"plan_hash"' out.json; \
    mkdir /tmp/s/strength; \
    stl-strength --stl /tmp/s/cube.stl --fix -z --load +z=5,0,0 --strength-mpa 40 --cell 1 --dir /tmp/s/strength --name check > strength.json; \
    test -f /tmp/s/strength/check/report.html; \
    cd /; \
    rm -rf /tmp/s

COPY ai.pl ai.pm health.pm helper_files.pm highlight.pm helpers.pm live_speech.pm md.pm remote_agent.pm remote_bind.pm remote_chat.pm remote_hub.pm remote_tools.pm remote_tunnel.pm tui.pm utils.pm ui.pm worker.pm /
COPY ai /ai
RUN perl -cw /ai.pl
RUN perl -I/ -Mai -e 'tools::devel_build("/usr/share/aicli/devel")'

ENV HOME=/ai
USER root
WORKDIR /ai
#ENTRYPOINT ["strace", "-f", "-tt", "-s", "512", "/usr/bin/perl", "/ai.pl"]
ENTRYPOINT ["/usr/bin/perl", "/ai.pl"]
