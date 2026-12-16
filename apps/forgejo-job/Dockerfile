# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# forgejo-job: the image that the jobs of the Forgejo runners in home-ops run in.
# The job pods are not root and have no capabilities, so a workflow cannot install
# system packages. Everything that a workflow expects from the system must be here.
# Workflows install versioned tools (Go, Rust, Helm, cosign) with their own actions.
FROM docker.io/library/docker:29.10.2-cli@sha256:cc8dfc3346c62e18fef4a763004e6a4a09edbe23c2796b5a531bc416fea27439 AS docker

FROM docker.io/mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b AS yq

# JavaScript actions run with the Node.js of the job image
FROM docker.io/library/node:24.24.0-trixie-slim@sha256:dba4ec110a0d6a2f5c030319586a231e634325e344b80577e25f9cbf303aa6f7 AS node

FROM docker.io/library/ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

ENV LANG=C.UTF-8

RUN \
    export DEBIAN_FRONTEND=noninteractive \
    && apt-get -qq update \
    && apt-get -qq install -y --no-install-recommends --no-install-suggests \
        ca-certificates \
        curl \
    && install -d -m 755 /etc/apt/keyrings \
    && curl -fsSL -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
        https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
    && apt-get -qq update \
    && apt-get -qq install -y --no-install-recommends --no-install-suggests \
        build-essential \
        clang \
        cmake \
        file \
        gettext-base \
        gh \
        git \
        git-lfs \
        gnupg \
        jo \
        jq \
        libatomic1 \
        libssl-dev \
        lld \
        mold \
        moreutils \
        ninja-build \
        openssh-client \
        pkg-config \
        procps \
        python3 \
        python3-pip \
        python3-venv \
        rsync \
        shellcheck \
        unzip \
        wget \
        xz-utils \
        zip \
        zstd \
    && git lfs install --system --skip-repo \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

COPY --from=docker /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker /usr/local/libexec/docker/cli-plugins/ /usr/local/libexec/docker/cli-plugins/
COPY --from=yq /usr/bin/yq /usr/local/bin/yq
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules/ /usr/local/lib/node_modules/
RUN \
    ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx

# The Ubuntu image has this user with uid and gid 1000
USER ubuntu
WORKDIR /home/ubuntu

CMD ["/bin/bash"]

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="forgejo-job" \
    org.opencontainers.image.description="Job image for Forgejo Actions runners" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.version="${VERSION}"
