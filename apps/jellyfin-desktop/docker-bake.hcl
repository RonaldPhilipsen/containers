target "docker-metadata-action" {}

variable "APP" {
  default = "jellyfin-desktop"
}

// Upstream app: UPSTREAM_VERSION is the jellyfin-desktop release, without
// the v prefix. CI refuses to push a tag that already exists in GHCR, so a
// change to the image without a new release (the launcher, the packages)
// needs a new REVISION. VERSION, the image tag, is both together. Never
// reset REVISION, also not for a new upstream release: Renovate in
// home-ops orders the tags by REVISION first.
variable "UPSTREAM_VERSION" {
  // renovate: datasource=github-releases depName=jellyfin/jellyfin-desktop
  default = "2.1.0-pre2"
}

variable "REVISION" {
  default = "4"
}

variable "VERSION" {
  default = "${UPSTREAM_VERSION}-r${REVISION}"
}

variable "SOURCE" {
  default = "https://github.com/jellyfin/jellyfin-desktop"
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
    "org.opencontainers.image.description" = "Jellyfin Desktop client for a Wayland kiosk compositor"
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
