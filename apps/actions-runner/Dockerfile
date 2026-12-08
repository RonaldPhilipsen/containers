# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# actions-runner: the home-operations runner for Actions Runner Controller, plus
# tools that GitHub-hosted runners have and that actions expect:
#   gettext-base : envsubst, for sigstore/cosign-installer
# The runner pods cannot become root, so a workflow cannot install these itself.
ARG UPSTREAM_VERSION
FROM ghcr.io/home-operations/actions-runner:${UPSTREAM_VERSION}

USER root
RUN \
    apt-get update \
    && apt-get install -y --no-install-recommends gettext-base \
    && rm -rf /var/lib/apt/lists/*
USER runner

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="actions-runner" \
    org.opencontainers.image.description="home-operations actions-runner with envsubst" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.version="${VERSION}"
