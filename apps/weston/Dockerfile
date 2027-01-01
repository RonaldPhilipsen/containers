# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
#
# weston and seatd for a kiosk pod: weston is the compositor (kiosk shell on
# the DRM backend), and seatd is the seat manager that opens the DRM card
# and the input devices for it. The versions are those of Debian trixie.
#
# The final image is FROM scratch: no shell, no package manager, no
# coreutils. rootfs.sh copies the two programs, the weston modules that a
# kiosk uses, the Mesa drivers, and only the libraries that these load. The
# build fails if a library is missing.
#
# The entrypoint is the kiosk launcher, the module
# git.rphilipsen.nl/ronald245/kiosk-launcher, with weston as its child.
# Weston learns about HDMI hotplug from udev events, and a container does
# not get those. With KIOSK_WATCH=display, the launcher reads the state and
# the EDID of every connector every 2 seconds and starts weston again when
# they change. The clients then lose their display, and their own launcher
# starts them again.
#
# weston (the default entrypoint), as uid 100 and gid 103:
#   args                : for example --backend=drm --shell=kiosk
#                         --socket=wayland-1 --continue-without-input
#                         --idle-time=0 --config=/etc/weston/weston.ini
#   XDG_RUNTIME_DIR     : a writable directory for the Wayland socket
#                         (default /tmp/run)
#   SEATD_SOCK          : the socket of seatd (default /run/seatd.sock)
#   /dev/dri            : the render node, for Mesa
#   /run/udev           : the udev database, for libinput
#
# seatd, as root with CAP_SYS_TTY_CONFIG only:
#   command             : /usr/sbin/seatd -g app -l info
#   /run                : a volume that weston mounts too
#   The group app is gid 103.
FROM docker.io/library/golang:1.27@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS launcher
ARG VERSION=devel
# renovate: datasource=go depName=git.rphilipsen.nl/ronald245/kiosk-launcher
ARG LAUNCHER_VERSION=v1.1.0
RUN CGO_ENABLED=0 GOBIN=/out go install -trimpath -ldflags="-s -w -X main.version=${VERSION}" \
    "git.rphilipsen.nl/ronald245/kiosk-launcher@${LAUNCHER_VERSION}"

FROM docker.io/library/debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS rootfs
ARG UPSTREAM_VERSION
ENV DEBIAN_FRONTEND=noninteractive
# The build fails if Debian has another weston version than
# UPSTREAM_VERSION in docker-bake.hcl, so that the tag stays true.
RUN \
    apt-get update \
    && apt-get install -y --no-install-recommends weston seatd libgl1-mesa-dri \
    && rm -rf /var/lib/apt/lists/* \
    && installed=$(dpkg-query -W -f '${Version}' weston) \
    && case "$installed" in \
        "${UPSTREAM_VERSION}"-*) ;; \
        *) echo "weston is $installed, UPSTREAM_VERSION is ${UPSTREAM_VERSION}" >&2; exit 1 ;; \
    esac
COPY rootfs.sh /usr/local/bin/rootfs.sh
RUN /usr/local/bin/rootfs.sh
# Fail the build if a shell or a package tool is in the image, or if a
# program, a module or a library has a missing library. ld.so --list from
# the tree itself needs no ldd and no shell.
RUN \
    set -eu; \
    cd /rootfs; \
    for f in bin/sh bin/bash bin/dash usr/bin/env usr/bin/ls usr/bin/apt usr/bin/dpkg; do \
        if [ -e "$f" ]; then echo "unexpected /$f in the image" >&2; exit 1; fi; \
    done; \
    test -x usr/bin/weston; \
    test -x usr/sbin/seatd; \
    test -d usr/lib/locale/C.utf8; \
    test -s usr/share/licenses/weston/copyright; \
    test -s usr/share/licenses/seatd/copyright; \
    find usr -type f \( -name '*.so*' -o -perm -u+x \) > /tmp/elf; \
    missing=$(while read -r f; do \
        chroot /rootfs /usr/lib64/ld-linux-x86-64.so.2 --list "/$f" 2>&1 \
            | grep 'not found' | sed "s|^|/$f: |" || true; \
    done < /tmp/elf); \
    if [ -n "$missing" ]; then echo "$missing" >&2; exit 1; fi; \
    echo "checked $(wc -l < /tmp/elf) files"

FROM scratch
COPY --from=rootfs /rootfs/ /
COPY --from=launcher /out/kiosk-launcher /usr/local/bin/launcher

# LIBSEAT_BACKEND makes weston use seatd and nothing else. KIOSK_WATCH is
# for the launcher: it starts weston again when the displays change. Mesa
# keeps its shader cache in XDG_CACHE_HOME.
ENV \
    PATH=/usr/local/bin:/usr/bin:/usr/sbin \
    LANG=C.UTF-8 \
    XDG_RUNTIME_DIR=/tmp/run \
    XDG_CACHE_HOME=/tmp/cache \
    LIBSEAT_BACKEND=seatd \
    SEATD_SOCK=/run/seatd.sock \
    KIOSK_WATCH=display \
    OTEL_SERVICE_NAME=weston

USER 100:103

ENTRYPOINT ["/usr/local/bin/launcher", "/usr/bin/weston"]
CMD ["--backend=drm", "--shell=kiosk"]

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="weston" \
    org.opencontainers.image.description="Weston compositor and seatd for a Wayland kiosk pod" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.licenses="MIT" \
    org.opencontainers.image.version="${VERSION}"
