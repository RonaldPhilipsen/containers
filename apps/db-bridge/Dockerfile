# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# db-bridge: SPIFFE-aware Postgres bridge sidecar.
#
# db-bridge (PID 1) runs spiffe-helper (fetches + rotates the pod's X.509 SVID from the SPIRE
# agent via the CSI-mounted Workload API socket) and the db-bridge binary
# (a small mTLS Postgres bridge: plain TCP on loopback, SVID client cert to
# CloudNativePG). One container so SVID rotation is absorbed in place — the
# bridge re-reads the SVID files on every new connection, no app-visible
# restart.
#
# The bridge config is identical for every app (same CNPG rw upstream; the
# SVID carries the identity), so nothing app-specific is mounted.
# DB_BRIDGE_UPSTREAM (host:port, default postgres-rw.database.svc:5432)
# selects the CNPG rw service; its host is the TLS server name.
# DB_BRIDGE_LISTEN (default 127.0.0.1:5432) is where the app connects.
# Volumes expected in the pod:
#   spiffe   : csi driver csi.spiffe.io -> /run/spiffe (agent socket)
#   svid     : emptyDir                 -> /spiffe    (svid.crt/svid.key/bundle.crt)
#   cnpg-ca  : secret (server CA)       -> /cnpg-ca   (ca.crt)
FROM docker.io/library/golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build
WORKDIR /src
COPY bridge/ ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/db-bridge .

# spiffe-helper is built from the upstream source, not taken from the release
# binary: the newest release still has a go-jose and a golang.org/x/net with
# known vulnerabilities. Use the release binary again when a release has go-jose
# 4.1.6 and golang.org/x/net 0.64.0, or later.
FROM docker.io/library/golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS spiffe-helper
# renovate: datasource=github-releases depName=spiffe/spiffe-helper
ARG SPIFFE_HELPER_VERSION=v0.12.4
# The commit of the tag SPIFFE_HELPER_VERSION. Update both together.
ARG SPIFFE_HELPER_COMMIT=e19992abf62ae180707d6af46ffe4e647b977a16
# renovate: datasource=go depName=github.com/go-jose/go-jose/v4
ARG GO_JOSE_VERSION=v4.1.9
# renovate: datasource=go depName=golang.org/x/net
ARG GO_NET_VERSION=v0.65.0
WORKDIR /src
RUN apk add --no-cache git
RUN set -eu; \
    git init -q .; \
    git fetch -q --depth 1 https://github.com/spiffe/spiffe-helper.git "refs/tags/${SPIFFE_HELPER_VERSION}"; \
    COMMIT=$(git rev-parse 'FETCH_HEAD^{commit}'); \
    if [ "$COMMIT" != "$SPIFFE_HELPER_COMMIT" ]; then \
        echo "${SPIFFE_HELPER_VERSION} is commit ${COMMIT}, but SPIFFE_HELPER_COMMIT is ${SPIFFE_HELPER_COMMIT}." >&2; \
        exit 1; \
    fi; \
    git checkout -q --detach "$SPIFFE_HELPER_COMMIT"
# The version flags are those of the upstream Makefile
RUN set -eu; \
    go get "github.com/go-jose/go-jose/v4@${GO_JOSE_VERSION}" "golang.org/x/net@${GO_NET_VERSION}"; \
    CGO_ENABLED=0 go build -trimpath \
        -ldflags="-s -w -X github.com/spiffe/spiffe-helper/pkg/version.gittag=${SPIFFE_HELPER_VERSION#v} -X github.com/spiffe/spiffe-helper/pkg/version.githash=${SPIFFE_HELPER_COMMIT}" \
        -o /out/spiffe-helper ./cmd/spiffe-helper

# Final image: no shell, no libc, no package manager. Both binaries are
# static Go builds, and db-bridge is PID 1 (it supervises spiffe-helper).
FROM scratch

COPY --from=spiffe-helper /out/spiffe-helper /usr/local/bin/spiffe-helper
COPY --from=build /out/db-bridge /usr/local/bin/db-bridge
COPY helper.conf /etc/spiffe-helper/helper.conf

# Explicit PATH: exec probes such as "db-bridge -health" resolve through it.
ENV PATH=/usr/local/bin

# Non-root by default; the pod's securityContext can override it.
USER 65532:65532

ENTRYPOINT ["/usr/local/bin/db-bridge"]

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="db-bridge" \
    org.opencontainers.image.description="Sidecar that connects an application to Postgres over mTLS with a SPIFFE identity" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.version="${VERSION}"
