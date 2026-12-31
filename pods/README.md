# Device images (pods/)

The device images hold what a kind of hardware needs: the boards and their toolchains,
the GPU stack, the USB meters, the radios. Each kind is its own image, and each one is a
remote agent of the broker: it runs `ai.pl --agent` and takes the jobs for its tags (see
PLAN.md, "a thin ai.pl image, device images per kind of hardware"). The main `ai.pl` image
(`local/ai/aicli`, built from the repository root) has no hardware in it.

This directory is the base they are built from. It also holds the device side of the
layout (`run.sh`, `entrypoint.sh`, `usb-meter-nodes.sh`): `run.sh` shares the devices with the
container, and `entrypoint.sh` uses the same list.

| file | what it is |
|------|------------|
| `Dockerfile` | the images: `fetch` (ai.pl from GitHub), `code` (its files, the last layer of each image), `aicli` (slim Debian, or the ROCm image, with what ai.pl needs), `base` and the device stages |
| `docker-bake.hcl` | the build definition of `base` (`docker buildx bake`) |
| `run.sh`, `entrypoint.sh`, `usb-meter-nodes.sh` | the devices of a container (see their headers) |
| `../agent.sh` | an agent for the current directory: the enrollment step and the agent step of `run.sh` (home volume per flavor, `AI_DIR` per directory), `ai.pl --agent` (see its header) |
| `README.md` | this file |

## The base image

`debian:trixie-slim` (`DEBIAN_IMAGE`) with the runtime of ai.pl and nothing else: perl and its modules
(JSON::XS, WWW::Curl, Term::ReadLine::Gnu), bash, grep, find, ca-certificates, and sudo (the entrypoint
makes the serial device nodes with it). No compiler, no Rust, no nodejs, no go, no rtl-sdr: those are for
the images that need them, and the device images add their own programs (arduino, android, rocm).
The ROCm image gets the same layer on top (`ROOT_IMAGE`), since it has perl and bash too.

## ai.pl comes from GitHub

The `fetch` stage does not copy `ai.pl` from a build context. It downloads the repository
archive of one commit, `AICLI_REF`, from `AICLI_REPO` (GitHub), and installs `ai.pl`, its
modules and `ai/` (the templates and the web page) in the layout of the main image: the
modules at `/`, `ai/` under `/ai`. The commit is pinned in the `Dockerfile` and in
`docker-bake.hcl`, so a build gets the same `ai.pl` until the pin is changed.

To move to a newer `ai.pl`, change `AICLI_REF` to the commit you want (a full commit id of
the repository), and build again. The build checks the modules with `perl -cw /ai.pl`.

The repository is public, so the build needs no login. A commit must be pushed before it can
be pinned.

## Build

```
docker buildx bake                       # bash (the default group), into the local image store
docker buildx bake --print               # the resolved settings
AGENT_UID=$(id -u) AGENT_GID=$(id -g) docker buildx bake   # files written into a workspace stay yours
```

`base` is tagged `aicli-pod:base` for local use, and `$REGISTRY/pod-base:latest` (where
`REGISTRY` is `$AICLI_REGISTRY_HOST/aicli`). Push it when the device images are built on
another machine:

```
docker push $AICLI_REGISTRY_HOST/aicli/pod-base:latest
```

## Device images

Each device image is a stage of the `Dockerfile`, built `FROM aicli` (the runtime, not the base
image: ai.pl is its last layer, so a new `AICLI_REF` rebuilds only that layer), and an image
of `docker-bake.hcl`:

| image | stage | what it adds |
|-------|-------|--------------|
| `bash` | base | nothing more: the base image under its own name |
| `rocm` | rocm | on the ROCm image (`ROCM_IMAGE`, with the same ai.pl layer), a Python venv with torch (TheRock's ROCm wheels for `TORCH_INDEX`), numpy, pyarrow, soundfile, pillow, transformers |
| `arduino` | arduino | arduino-cli with the ESP32 core, usb_logger (usb-multimeter, via pipx), nrfutil with ble-sniffer |
| `android` | android | JDK 21, the Android SDK (platform, build tools, platform-tools), Gradle |

`bake` builds one with `docker buildx bake arduino`, or all with `docker buildx bake local`.
`run.sh --arduino`, `--android`, `--rocm` and `--bash` run them, with the devices of
the flavor passed in.

The entrypoint (`entrypoint.sh`) makes the device nodes that `run.sh` asks for, then runs
`ai.pl`: the chat with no arguments, its options (`--agent`, `-p`, `--ui`, ...) with options,
or the command given (`bash`, `bash -c ...`). Two things for an agent's home (`AI_DIR`, `~/.aicli`):
when `/work` is a mount point and `AI_AGENT_WORK` is not set, it sets `AI_AGENT_WORK=/work` (the agent's
work directory; not in the Dockerfile, since without a mount `$AI_DIR/work` in the volume is the one to use);
and when `AI_DIR` is not writable by the user (docker made a volume under it as root), it runs
`sudo -n chown` on that directory and on its `work` (not their contents, and not a mounted `work`), with a message on stderr; a failure is a message,
and `ai.pl` then says what it cannot write.

`run.sh` takes three more environment settings for an agent: `WORKSPACE_DIR` (the path in the container,
default `/work/<name>`), `HOME_VOLUME` (a docker volume mounted at the user's home, none by default) and
`DETACH=1` (`-d --restart unless-stopped` instead of `--rm` and `-i`). `agent.sh` in the repository root
runs an agent for a directory with them, in two steps per start. The first step is the enrollment
(`agent.sh --enroll TOKEN --broker https://PUBLIC_DOMAIN/` once per machine): the machine file goes to a
docker volume of its own (`aicli-agent-machine`, mounted in this step only, as `WORKSPACE_VOLUME`), and the container
of the flavor (`aicli-agent-<flavor>`, its home volume) writes nothing else. The second step runs the agent
for the directory: the directory is `/work` (`AI_AGENT_WORK=/work`), `AI_DIR` is a directory of the home
volume of its own, and `--project NAME` makes the directory the checkout of that project. See README.md,
"Enrollment". Each image is an `ai.pl` container. The device images as remote agents (`ai.pl --agent`
with their tags) come next: see PLAN.md, "a thin ai.pl image, device images per kind of hardware".
