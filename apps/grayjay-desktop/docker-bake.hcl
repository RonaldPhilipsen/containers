target "docker-metadata-action" {}

variable "APP" {
  default = "grayjay-desktop"
}

// Upstream app: UPSTREAM_VERSION is the Grayjay Desktop version, a whole
// number. The newest one is in
// https://updater.grayjay.app/Apps/Grayjay.Desktop/VersionLast.json. Renovate
// has no datasource for it, so change UPSTREAM_VERSION and UPSTREAM_SHA256
// (the sha256 of the Linux x64 zip of that version) by hand.
// CI refuses to push a tag that already exists in GHCR, so a change to the
// image without a new Grayjay version needs a new BUILD. VERSION, the image
// tag, is UPSTREAM_VERSION.BUILD.
variable "UPSTREAM_VERSION" {
  default = "29"
}

variable "UPSTREAM_SHA256" {
  default = "a18c23ed5ead21876184cf9760ba306c8bf48f58b8ea47de084a6bd591f2cc5e"
}

variable "BUILD" {
  default = "1"
}

variable "VERSION" {
  default = "${UPSTREAM_VERSION}.${BUILD}"
}

variable "SOURCE" {
  default = "https://github.com/futo-org/Grayjay.Desktop"
}

group "default" {
  targets = ["image-local"]
}

target "image" {
  inherits = ["docker-metadata-action"]
  args = {
    VERSION          = "${VERSION}"
    UPSTREAM_VERSION = "${UPSTREAM_VERSION}"
    UPSTREAM_SHA256  = "${UPSTREAM_SHA256}"
  }
  labels = {
    "org.opencontainers.image.source" = "https://github.com/RonaldPhilipsen/containers"
    "org.opencontainers.image.description" = "Grayjay Desktop for a Wayland kiosk compositor"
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
