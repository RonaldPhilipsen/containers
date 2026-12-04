target "docker-metadata-action" {}

variable "APP" {
  default = "jellyfin-desktop"
}

// Upstream app: VERSION is the jellyfin-desktop release, without the v prefix.
// CI refuses to push a tag that already exists in GHCR.
variable "VERSION" {
  // renovate: datasource=github-releases depName=jellyfin/jellyfin-desktop
  default = "2.1.0-pre2"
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
    VERSION = "${VERSION}"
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
