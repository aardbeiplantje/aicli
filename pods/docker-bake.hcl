# Build definitions for the images of this directory (pods/): the base image (the general dev tools,
# the toolchains, and ai.pl fetched from GitHub at AICLI_REF), and the device images built on it:
# dev, espidf, rocm, arduino and android. bash is the base image under its own name (see README.md).
#
#   docker buildx bake                 build the bash image only (the default group, the fast one)
#   docker buildx bake local           build every image into the local image store
#   docker buildx bake dev             only claude-agent:dev (Rust, Node.js, Go, rtl-sdr, Playwright + Firefox)
#   docker buildx bake espidf          only claude-agent:espidf (ESP-IDF, x86_64 only)
#   docker buildx bake arduino         only claude-agent:arduino
#   docker buildx bake android         only claude-agent:android
#   docker buildx bake rocm            only claude-agent:rocm (x86_64 only)
#   docker buildx bake --print         show the resolved configuration
#   DOCKER_PLATFORM=linux/arm64 docker buildx bake bash dev arduino   the arm64 set
#
# Refresh: pull fresh base images and rebuild (only the layers after the base change):
#   NRFUTIL_REFRESH=$(date +%s) docker buildx bake --pull
#
# Every variable can be overridden from the environment, e.g.
#   AGENT_UID=$(id -u) AGENT_GID=$(id -g) docker buildx bake
# (Bash's UID is a non-exported shell variable, hence the AGENT_ prefix.)

variable "DOCKER_PLATFORM" {
  # Image platform: linux/amd64 (default) or linux/arm64. run.sh sets it to the
  # host's architecture. rocm, espidf and android are amd64 only, so they are not
  # built for arm64.
  default = "linux/amd64"
}

variable "IMAGE_REPO" {
  default = "aicli-pod"
}

variable "AICLI_REGISTRY_HOST" {
  # the registry host the images are pushed to and pulled from (an external registry, set in
  # the environment; bake reads a variable of the same name from it)
  default = ""
}

variable "REGISTRY" {
  # the image prefix of the images: ${AICLI_REGISTRY_HOST}/aicli
  default = "${AICLI_REGISTRY_HOST}/aicli"
}

variable "AICLI_REPO" {
  default = "https://github.com/aardbeiplantje/aicli"
}

# the commit of ai.pl (a full commit id of the repository above; see Dockerfile)
variable "AICLI_REF" {
  default = "de2ebce141ff1e5a5a75aa2d86401078f294c625"
}

variable "UBUNTU_IMAGE" {
  # the image of the base (aicli layer): Ubuntu 24.04, as the claude-agent images of the same name
  default = "ubuntu:24.04"
}

variable "DEBIAN_IMAGE" {
  # the slim image of the fetch stage (curl only, never in an image)
  default = "debian:trixie-slim"
}

variable "ROCM_IMAGE" {
  # the image of the rocm target (Ubuntu 24.04 with ROCm). Pin to a digest or ROCm version tag
  # for reproducible builds.
  default = "rocm/dev-ubuntu-24.04:latest"
}

variable "AGENT_USER" {
  default = "agent"
}

variable "AGENT_UID" {
  default = "1000"
}

variable "AGENT_GID" {
  default = "1000"
}

# rocm: the TheRock nightly index for one GPU family (gfx1151 = Strix Halo)
variable "TORCH_INDEX" {
  default = "https://rocm.nightlies.amd.com/v2/gfx1151/"
}

variable "TORCH_VERSION" {
  default = "2.9.1+rocm7.13.0a20260513"
}

variable "TORCHVISION_VERSION" {
  default = "0.24.0+rocm7.13.0a20260513"
}

variable "TORCHAUDIO_VERSION" {
  default = "2.9.0+rocm7.13.0a20260513"
}

# arduino
variable "ARDUINO_CLI_VERSION" {
  default = "1.5.1"
}

variable "ARDUINO_BOARD_URLS" {
  default = "https://espressif.github.io/arduino-esp32/package_esp32_index.json"
}

variable "ARDUINO_CORES" {
  default = "esp32:esp32"
}

# arduino: usb-multimeter on PyPI (usb_logger)
variable "USB_METER_VERSION" {
  default = "3.0.0"
}

# arduino: nrfutil's refresh (run.sh --update changes it, the layer is built again)
variable "NRFUTIL_REFRESH" {
  default = "0"
}

# android: the build number in commandlinetools-linux-<n>_latest.zip (developer.android.com/studio)
variable "ANDROID_CMDLINE_TOOLS" {
  default = "15859902"
}

variable "ANDROID_PLATFORM" {
  default = "android-35"
}

variable "ANDROID_BUILD_TOOLS" {
  default = "35.0.0"
}

variable "GRADLE_VERSION" {
  default = "8.14.6"
}

variable "NODE_VERSION" {
  # Node.js release from nodejs.org (22.x is LTS)
  default = "22.11.0"
}

variable "PLAYWRIGHT_VERSION" {
  # npm "playwright" package; its Firefox build is installed with it
  default = "1.56.1"
}

variable "ESP_IDF_VERSION" {
  # ESP-IDF release tag (git), cloned and installed in the espidf image
  default = "v6.0.3"
}

variable "ESP_IDF_TARGETS" {
  # chips whose toolchains install.sh fetches (comma-separated)
  default = "esp32,esp32s3"
}

variable "ALL_PROXY" {
  default = ""
}

variable "all_proxy" {
  default = ""
}

variable "HTTP_PROXY" {
  default = ""
}

variable "HTTPS_PROXY" {
  default = ""
}

variable "http_proxy" {
  default = ""
}

variable "https_proxy" {
  default = ""
}

variable "NO_PROXY" {
  default = ""
}

variable "no_proxy" {
  default = ""
}
group "default" {

  targets = ["bash"]
}
# the same as default, by name: every image of the platform (on arm64 the amd64-only
# images are left out)
group "local" {
  targets = DOCKER_PLATFORM == "linux/arm64" ? ["bash", "dev", "arduino"] : ["base", "bash", "dev", "espidf", "rocm", "arduino", "android"]
}

# Shared settings; the leading underscore marks it as not meant to be built alone
target "_common" {
  context    = "."
  dockerfile = "Dockerfile"
  platforms  = [DOCKER_PLATFORM]
  args = {
    USERNAME  = AGENT_USER
    UID       = AGENT_UID
    GID       = AGENT_GID
    AICLI_REPO = AICLI_REPO
    AICLI_REF  = AICLI_REF
    FETCH_IMAGE = DEBIAN_IMAGE
  }
  # Load into the local image store (like "docker build --load"),
  # so "docker run" and the push can see the result.
  output = ["type=docker"]

}

target "base" {
  inherits = ["_common"]
  target   = "base"
  tags     = concat(["${IMAGE_REPO}:base"], AICLI_REGISTRY_HOST == "" ? [] : ["${REGISTRY}/pod-base:latest"])
  args = {
    ROOT_IMAGE = UBUNTU_IMAGE
  }
}

# bash: the base image, under the name run.sh uses for it
target "bash" {
  inherits = ["_common"]
  target   = "base"
  tags     = concat(["${IMAGE_REPO}:bash"], AICLI_REGISTRY_HOST == "" ? [] : ["${REGISTRY}/pod-bash:latest"])
  args = {
    ROOT_IMAGE = UBUNTU_IMAGE
  }
}

# dev: the full dev image (Rust, Node.js, Go, rtl-sdr, Playwright + Firefox)
target "dev" {
  inherits = ["_common"]
  target   = "dev"
  tags     = concat(["${IMAGE_REPO}:dev"], AICLI_REGISTRY_HOST == "" ? [] : ["${REGISTRY}/pod-dev:latest"])
  args = {
    ROOT_IMAGE         = UBUNTU_IMAGE
    NODE_VERSION       = NODE_VERSION
    PLAYWRIGHT_VERSION = PLAYWRIGHT_VERSION
  }
}

# espidf: the ESP-IDF image (idf.py, toolchains for ESP_IDF_TARGETS); amd64 only
target "espidf" {
  inherits = ["_common"]
  target   = "espidf"
  platforms = ["linux/amd64"]
  tags     = concat(["${IMAGE_REPO}:espidf"], AICLI_REGISTRY_HOST == "" ? [] : ["${REGISTRY}/pod-espidf:latest"])
  args = {
    ROOT_IMAGE         = UBUNTU_IMAGE
    ESP_IDF_VERSION    = ESP_IDF_VERSION
    ESP_IDF_TARGETS    = ESP_IDF_TARGETS
  }
}

target "rocm" {
  inherits = ["_common"]
  target   = "rocm"
  tags     = concat(["${IMAGE_REPO}:rocm"], AICLI_REGISTRY_HOST == "" ? [] : ["${REGISTRY}/pod-rocm:latest"])
  args = {
    ROOT_IMAGE          = ROCM_IMAGE
    TORCH_INDEX         = TORCH_INDEX
    TORCH_VERSION       = TORCH_VERSION
    TORCHVISION_VERSION = TORCHVISION_VERSION
    TORCHAUDIO_VERSION  = TORCHAUDIO_VERSION
  }
}

target "arduino" {
  inherits = ["_common"]
  target   = "arduino"
  tags     = concat(["${IMAGE_REPO}:arduino"], AICLI_REGISTRY_HOST == "" ? [] : ["${REGISTRY}/pod-arduino:latest"])
  args = {
    ROOT_IMAGE          = UBUNTU_IMAGE
    ARDUINO_CLI_VERSION = ARDUINO_CLI_VERSION
    ARDUINO_BOARD_URLS  = ARDUINO_BOARD_URLS
    ARDUINO_CORES       = ARDUINO_CORES
    USB_METER_VERSION   = USB_METER_VERSION
    NRFUTIL_REFRESH     = NRFUTIL_REFRESH
  }
}

target "android" {
  inherits = ["_common"]
  target   = "android"
  tags     = concat(["${IMAGE_REPO}:android"], AICLI_REGISTRY_HOST == "" ? [] : ["${REGISTRY}/pod-android:latest"])
  args = {
    ROOT_IMAGE            = UBUNTU_IMAGE
    ANDROID_CMDLINE_TOOLS = ANDROID_CMDLINE_TOOLS
    ANDROID_PLATFORM      = ANDROID_PLATFORM
    ANDROID_BUILD_TOOLS   = ANDROID_BUILD_TOOLS
    GRADLE_VERSION        = GRADLE_VERSION
  }
}
