# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# runner-k8s-plugin: the backend plugin that runs the jobs of a Forgejo runner as
# Kubernetes pods (https://git.erwanleboucher.dev/eleboucher/runner-k8s-plugin).
# Every secret of a job passes through it, so this image is built from a commit that
# was reviewed, and not from a tag, which upstream can move. docker-bake.hcl sets both.
# The source is modified: the build applies the files in patches/.
FROM docker.io/library/golang:1.27@sha256:69a66737734b5ce5a8fd0d5f4a6f2cfa052d4c5771d9617947b0603680551deb AS build
ARG UPSTREAM_VERSION
ARG UPSTREAM_COMMIT
WORKDIR /src
RUN set -eu; \
    git init -q .; \
    git fetch -q --depth 1 https://git.erwanleboucher.dev/eleboucher/runner-k8s-plugin.git "refs/tags/${UPSTREAM_VERSION}"; \
    COMMIT=$(git rev-parse 'FETCH_HEAD^{commit}'); \
    if [ "$COMMIT" != "$UPSTREAM_COMMIT" ]; then \
        echo "${UPSTREAM_VERSION} is commit ${COMMIT}, but UPSTREAM_COMMIT is ${UPSTREAM_COMMIT}." >&2; \
        echo "Review the changes between the two commits, then update UPSTREAM_COMMIT." >&2; \
        exit 1; \
    fi; \
    git checkout -q --detach "$UPSTREAM_COMMIT"
# "git apply" does not accept a difference in the context, so the build fails if
# upstream changed this code. Then update the patch, or remove it if upstream fixed
# the problem.
COPY patches /patches
RUN git apply --verbose --whitespace=nowarn /patches/*.patch
RUN go mod download && go mod verify
RUN go test ./...
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w -X main.version=${UPSTREAM_VERSION}" -o /out/forgejo-runner-k8s .

FROM gcr.io/distroless/static:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /out/forgejo-runner-k8s /usr/local/bin/forgejo-runner-k8s
COPY --from=build /src/LICENSE /licenses/LICENSE
# The GPL requires a notice that the program is modified, and the changed source
COPY patches /licenses/patches

# The same user as the upstream image and the runner, which share the socket
USER 1000:1000

# No default arguments: those of the upstream image open a TCP port without
# authentication. The Helm chart passes "--listen unix://<path>".
ENTRYPOINT ["/usr/local/bin/forgejo-runner-k8s"]

# OCI image labels. Keep this block last so that changed values only rebuild this step.
# "url" is the upstream source code, at the commit that this image contains. The
# changes to it are in /licenses/patches.
ARG UPSTREAM_COMMIT
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="runner-k8s-plugin" \
    org.opencontainers.image.description="Forgejo runner plugin that runs jobs as Kubernetes pods (modified, see /licenses/patches)" \
    org.opencontainers.image.licenses="GPL-3.0-or-later" \
    org.opencontainers.image.url="https://git.erwanleboucher.dev/eleboucher/runner-k8s-plugin/src/commit/${UPSTREAM_COMMIT}" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.version="${VERSION}"
