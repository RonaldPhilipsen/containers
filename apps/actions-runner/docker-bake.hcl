target "docker-metadata-action" {}

variable "APP" {
  default = "actions-runner"
}

// RUNNER_VERSION is the tag of GitHub's runner image that this image is built from.
// CI refuses to push a tag that already exists in GHCR, so a change to the
// packages without a new runner release needs a new BUILD. VERSION, the
// image tag, is major.minor.patch.build. Never reset BUILD, because Renovate
// in home-ops orders the tags by it.
variable "RUNNER_VERSION" {
  // renovate: datasource=docker depName=ghcr.io/actions/actions-runner
  default = "2.339.0"
}

variable "BUILD" {
  default = "1"
}

variable "VERSION" {
  default = "${RUNNER_VERSION}.${BUILD}"
}

variable "SOURCE" {
  default = "https://github.com/actions/runner"
}

group "default" {
  targets = ["image-local"]
}

target "image" {
  inherits = ["docker-metadata-action"]
  args = {
    VERSION        = "${VERSION}"
    RUNNER_VERSION = "${RUNNER_VERSION}"
  }
  labels = {
    "org.opencontainers.image.source" = "https://github.com/RonaldPhilipsen/containers"
    "org.opencontainers.image.description" = "GitHub Actions runner with common tools"
  }
}

target "image-local" {
  inherits = ["image"]
  output = ["type=docker"]
  tags = ["${APP}:${VERSION}"]
}

target "image-all" {
  inherits = ["image"]
  platforms = [
    "linux/amd64"
  ]
}
