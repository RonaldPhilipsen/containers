target "docker-metadata-action" {}

variable "APP" {
  default = "weston"
}

// UPSTREAM_VERSION is the weston version of Debian trixie, without the
// Debian revision. The build fails if Debian has another version, so
// change it here when Debian changes it. CI refuses to push a tag that
// already exists in GHCR, so a change to the image without a new weston
// version (the launcher, the packages) needs a new BUILD. VERSION, the
// image tag, is UPSTREAM_VERSION.BUILD.
variable "UPSTREAM_VERSION" {
  default = "14.0.2"
}

variable "BUILD" {
  default = "2"
}

variable "VERSION" {
  default = "${UPSTREAM_VERSION}.${BUILD}"
}

variable "SOURCE" {
  default = "https://gitlab.freedesktop.org/wayland/weston"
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
    "org.opencontainers.image.description" = "Weston compositor and seatd for a Wayland kiosk pod"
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
