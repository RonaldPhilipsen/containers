target "docker-metadata-action" {}

variable "APP" {
  default = "runner-k8s-plugin"
}

// UPSTREAM_VERSION is the upstream tag, and UPSTREAM_COMMIT is the commit of that
// tag whose source was reviewed. Renovate changes only UPSTREAM_VERSION. The build
// then fails until somebody reviews the new source and updates UPSTREAM_COMMIT.
variable "UPSTREAM_VERSION" {
  // renovate: datasource=git-tags depName=https://git.erwanleboucher.dev/eleboucher/runner-k8s-plugin
  default = "v13.3.1"
}

variable "UPSTREAM_COMMIT" {
  default = "3dde7e7c31b40c31dda65f01eaecf964e9fcdc16"
}

// CI refuses to push a tag that already exists in GHCR, so a change without a new
// upstream release, such as a new base image, needs a new BUILD. VERSION, the
// image tag, is major.minor.patch.build. Never reset BUILD, because Renovate
// in home-ops orders the tags by it.
variable "BUILD" {
  default = "2"
}

variable "VERSION" {
  default = "${trimprefix(UPSTREAM_VERSION, "v")}.${BUILD}"
}

variable "SOURCE" {
  default = "https://git.erwanleboucher.dev/eleboucher/runner-k8s-plugin"
}

group "default" {
  targets = ["image-local"]
}

target "image" {
  inherits = ["docker-metadata-action"]
  args = {
    VERSION          = "${VERSION}"
    UPSTREAM_VERSION = "${UPSTREAM_VERSION}"
    UPSTREAM_COMMIT  = "${UPSTREAM_COMMIT}"
  }
  labels = {
    "org.opencontainers.image.source" = "https://github.com/RonaldPhilipsen/containers"
    "org.opencontainers.image.description" = "Forgejo runner plugin that runs jobs as Kubernetes pods (modified, see /licenses/patches)"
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
