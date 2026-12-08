target "docker-metadata-action" {}

variable "APP" {
  default = "actions-runner"
}

// UPSTREAM_VERSION is the tag of the base image, and also the tag of this
// image. CI refuses to push a tag that already exists in GHCR, so a change to
// the packages is released with the next upstream version.
variable "UPSTREAM_VERSION" {
  // renovate: datasource=docker depName=ghcr.io/home-operations/actions-runner
  default = "2.338.2"
}

variable "VERSION" {
  default = "${UPSTREAM_VERSION}"
}

variable "SOURCE" {
  default = "https://github.com/home-operations/containers"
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
    "org.opencontainers.image.description" = "home-operations actions-runner with envsubst"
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
