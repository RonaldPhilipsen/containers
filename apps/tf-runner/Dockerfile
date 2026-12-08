# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# tf-runner: the runner of tofu-controller with a newer OpenTofu and the tools that
# the deploy scripts in home-ops need (bash, jq, and crane to read files from
# container images). The base image already has ssh.
ARG UPSTREAM_VERSION
FROM ghcr.io/opentofu/opentofu:1.13.11-minimal@sha256:e7cb7de7e0da44750e7023987ce7a9792c32965a538d21427dce33015fdb607e AS tofu

# The -base variant has no OpenTofu
FROM ghcr.io/flux-iac/tf-runner:v${UPSTREAM_VERSION}-base

USER root

RUN apk add --no-cache bash crane jq

COPY --from=tofu /usr/local/bin/tofu /usr/local/bin/tofu

USER 65532:65532

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="tf-runner" \
    org.opencontainers.image.description="tofu-controller runner with bash, jq and crane" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.version="${VERSION}"
