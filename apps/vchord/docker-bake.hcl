target "docker-metadata-action" {}

variable "APP" {
  default = "vchord"
}

// Upstream extension: UPSTREAM_VERSION is the pgsty/vchord release. The
// image holds the build for one PostgreSQL major on one Debian release, as
// CloudNativePG's own extension images do (pgvector:0.8.7-18-trixie).
// VERSION, the image tag, is UPSTREAM_VERSION.BUILD-PG_MAJOR-DEBIAN, so
// Renovate in home-ops keeps the suffix and only offers newer vchord
// releases for the same major. For a new PostgreSQL major, change PG_MAJOR:
// that releases a new tag next to the old one, which the CloudNativePG major
// upgrade still needs. Never reset BUILD.
variable "UPSTREAM_VERSION" {
  // renovate: datasource=github-releases depName=pgsty/vchord
  default = "1.5.0"
}

variable "PG_MAJOR" {
  default = "19"
}

variable "DEBIAN" {
  default = "trixie"
}

variable "BUILD" {
  default = "1"
}

variable "VERSION" {
  default = "${UPSTREAM_VERSION}.${BUILD}-${PG_MAJOR}-${DEBIAN}"
}

variable "SOURCE" {
  default = "https://github.com/pgsty/vchord"
}

group "default" {
  targets = ["image-local"]
}

target "image" {
  inherits = ["docker-metadata-action"]
  args = {
    VERSION          = "${VERSION}"
    UPSTREAM_VERSION = "${UPSTREAM_VERSION}"
    PG_MAJOR         = "${PG_MAJOR}"
    DEBIAN           = "${DEBIAN}"
  }
  labels = {
    "org.opencontainers.image.source" = "https://github.com/RonaldPhilipsen/containers"
    "org.opencontainers.image.description" = "VectorChord (pgsty fork) as a CloudNativePG image-volume extension"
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
