target "docker-metadata-action" {}

variable "APP" {
  default = "vps-edge"
}

// First-party app: VERSION is the image version, <Fedora release>.<build>. In CI,
// the build is the number of the workflow run (release.env).
variable "VERSION" {
  default = "45.0"
}

variable "SOURCE" {
  default = "https://github.com/RonaldPhilipsen/containers/tree/main/apps/vps-edge"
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
    "org.opencontainers.image.description" = "Fedora bootc system image for a public VPS"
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
