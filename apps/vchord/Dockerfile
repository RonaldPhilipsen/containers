# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# vchord: VectorChord from the pgsty fork (https://github.com/pgsty/vchord)
# as a CloudNativePG image-volume extension. The image follows the layout of
# CloudNativePG's own extension images: lib/ for the library, share/extension/
# for the control and SQL files, and licenses/. CloudNativePG mounts it at
# /extensions/<name> and adds those paths to dynamic_library_path and
# extension_control_path (PostgreSQL 18 or later).
#
# vchord needs pgvector: mount ghcr.io/cloudnative-pg/pgvector for the same
# PostgreSQL major and Debian release next to it.
FROM docker.io/library/debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS fetch
ARG UPSTREAM_VERSION
ARG PG_MAJOR
ARG TARGETARCH
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl binutils \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /work
# The release publishes a .sha256 file next to each package.
RUN set -eux; \
    DEB="postgresql-${PG_MAJOR}-vchord_${UPSTREAM_VERSION}-1_${TARGETARCH}.deb"; \
    URL="https://github.com/pgsty/vchord/releases/download/${UPSTREAM_VERSION}/${DEB}"; \
    curl -fsSLO "$URL"; \
    curl -fsSLO "$URL.sha256"; \
    sha256sum -c "$DEB.sha256"; \
    dpkg-deb -x "$DEB" root; \
    mkdir -p /out/lib /out/share/extension "/out/licenses/postgresql-${PG_MAJOR}-vchord"; \
    cp "root/usr/lib/postgresql/${PG_MAJOR}/lib/vchord.so" /out/lib/; \
    cp root/usr/share/postgresql/"${PG_MAJOR}"/extension/vchord* /out/share/extension/; \
    cp "root/usr/share/doc/postgresql-${PG_MAJOR}-vchord/copyright" "/out/licenses/postgresql-${PG_MAJOR}-vchord/"; \
    # The library must need nothing that the CloudNativePG minimal image lacks.
    NEEDED=$(readelf -d /out/lib/vchord.so | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | sort | tr '\n' ' '); \
    echo "NEEDED: $NEEDED"; \
    for lib in $NEEDED; do \
        case "$lib" in libc.so.6|libm.so.6|libgcc_s.so.1|ld-linux-*) ;; *) echo "unexpected dependency $lib" >&2; exit 1;; esac; \
    done; \
    test -f /out/share/extension/vchord.control

FROM scratch
COPY --from=fetch /out/ /

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="vchord" \
    org.opencontainers.image.description="VectorChord (pgsty fork) as a CloudNativePG image-volume extension" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.version="${VERSION}"
