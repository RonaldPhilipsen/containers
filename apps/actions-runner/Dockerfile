# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# actions-runner: GitHub's runner image plus tools that GitHub-hosted runners have
# and that actions expect. The runner pods cannot become root, so a workflow cannot
# install system packages itself.
#
# Based on apps/actions-runner in https://github.com/home-operations/containers
# (Apache-2.0). Changes: gettext-base (envsubst, for sigstore/cosign-installer), yq
# from its own image with a pinned digest, no Homebrew and gcc, amd64 only.
ARG RUNNER_VERSION
FROM docker.io/mikefarah/yq:4.54.3@sha256:7834187596ad56fd5a81436114e0b0b9dd54c91bb43946d1f7145b2be5f9c3d2 AS yq

FROM ghcr.io/actions/actions-runner:${RUNNER_VERSION}

USER root

RUN \
    install -d -m 755 /etc/apt/keyrings \
    && curl -fsSL -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
        https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
    && apt-get -qq update \
    && apt-get -qq install -y --no-install-recommends --no-install-suggests \
        ca-certificates \
        gettext-base \
        gh \
        jo \
        libatomic1 \
        moreutils \
        wget \
        zstd \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

COPY --from=yq /usr/bin/yq /usr/local/bin/yq

USER runner

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="actions-runner" \
    org.opencontainers.image.description="GitHub Actions runner with common tools" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.version="${VERSION}"
