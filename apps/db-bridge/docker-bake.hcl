target "docker-metadata-action" {}

variable "APP" {
  default = "db-bridge"
}

// First-party app: VERSION is the image version. Renovate raises the patch number
// with its updates. Raise it by hand for other changes.
// CI refuses to push a tag that already exists in GHCR.
variable "VERSION" {
  default = "1.4.3"
}

variable "SOURCE" {
  default = "https://github.com/RonaldPhilipsen/containers/tree/main/apps/db-bridge"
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
    "org.opencontainers.image.description" = "Sidecar that connects an application to Postgres over mTLS with a SPIFFE identity"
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
