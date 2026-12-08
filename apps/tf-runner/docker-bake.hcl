target "docker-metadata-action" {}

variable "APP" {
  default = "tf-runner"
}

// UPSTREAM_VERSION is the tofu-controller release, without the v prefix. The
// controller and the runner must have the same version. CI refuses to push a
// tag that already exists in GHCR, so a new OpenTofu or another change to the
// image needs a new REVISION. VERSION, the image tag, is both together. Never
// reset REVISION, also not for a new upstream release: Renovate in home-ops
// orders the tags by REVISION first.
variable "UPSTREAM_VERSION" {
  // renovate: datasource=github-releases depName=flux-iac/tofu-controller
  default = "0.17.0"
}

variable "REVISION" {
  default = "1"
}

variable "VERSION" {
  default = "${UPSTREAM_VERSION}-r${REVISION}"
}

variable "SOURCE" {
  default = "https://github.com/flux-iac/tofu-controller"
}

group "default" {
  targets = ["image-local"]
}

target "image" {
  inherits = ["docker-metadata-action"]
  args = {
    VERSION          = "${VERSION}"
    UPSTREAM_VERSION = "${UPSTREAM_VERSION}"
  }
  labels = {
    "org.opencontainers.image.source" = "https://github.com/RonaldPhilipsen/containers"
    "org.opencontainers.image.description" = "tofu-controller runner with bash, jq and crane"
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
