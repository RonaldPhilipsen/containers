# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# jellyfin-desktop: the Jellyfin Desktop client (Qt 6, QtWebEngine, libmpv)
# as a Wayland client for a kiosk compositor such as weston kiosk-shell.
#
# Upstream ships Linux builds only as an AppImage and a Flatpak. This image
# builds the release tag from source on Debian trixie, so Qt, mpv and the
# VA-API drivers come from Debian and match each other.
#
# The final image is FROM scratch: no shell, no package manager, no
# coreutils. A Debian stage installs the runtime packages, a prune stage
# deletes the files of every package outside their dependency closure and of
# the tools in DROP below, and the build fails if a library is missing. A
# small static Go launcher replaces a shell entrypoint. It is the module
# git.rphilipsen.nl/ronald245/kiosk-launcher, which the build installs at
# the version LAUNCHER_VERSION. The grayjay-desktop image uses the same
# launcher.
#
# The pod must provide:
#   WAYLAND_DISPLAY and XDG_RUNTIME_DIR : the compositor socket
#   /config                             : persistent settings (HOME)
#   /cache                              : cache (XDG_CACHE_HOME)
#   /dev/dri                            : render node for VA-API and GL
#   /dev/snd                            : sound card for mpv (ALSA)
#   /dev/shm                            : a memory emptyDir, QtWebEngine
#                                         needs more than the 64 MiB default
#
# Optional environment for the launcher, applied to the default profile at
# every start:
#   JELLYFIN_SERVER_URL=<url>  : the server the client connects to
#   JELLYFIN_AUDIO=hdmi        : find the HDMI output with a sink connected
#                                (/sys/class/input, /dev/snd), make it the
#                                ALSA default in $HOME/.asoundrc, and set
#                                the audio device to auto and the PCM
#                                channels and passthrough codecs from the
#                                sink's ELD
#   OTEL_EXPORTER_OTLP_ENDPOINT: an OTLP/HTTP collector, for example
#                                http://collector:4318. The launcher then
#                                sends metrics and start traces. The other
#                                OTEL_* variables work as in every OTel SDK
#   JELLYFIN_AUDIO_SINK=<names>: sink names to prefer, separated by commas
#                                (case ignored, part of the name is enough),
#                                for an amplifier on a separate HDMI port.
#                                If none is connected, the first sink wins
FROM docker.io/library/debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS build
ARG UPSTREAM_VERSION
ENV DEBIAN_FRONTEND=noninteractive
# Build-Depends from the upstream debian/control, plus ninja and git.
RUN \
    apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates git cmake ninja-build g++ pkg-config \
        libharfbuzz-dev libfreetype6-dev libfontconfig1-dev \
        libx11-dev libxrandr-dev libvdpau-dev libva-dev \
        mesa-common-dev libegl1-mesa-dev libgl1-mesa-dev \
        libasound2-dev libpulse-dev libuchardet-dev zlib1g-dev \
        libfribidi-dev libgnutls28-dev libsdl2-dev libcec-dev libmpv-dev \
        qt6-base-dev qt6-base-private-dev qt6-declarative-dev \
        qt6-webengine-dev qt6-wayland-dev \
    && rm -rf /var/lib/apt/lists/*
# The tag has a v prefix. UPSTREAM_VERSION may or may not have one.
RUN git clone --depth 1 --recurse-submodules --shallow-submodules \
        --branch "v${UPSTREAM_VERSION#v}" https://github.com/jellyfin/jellyfin-desktop.git /src
WORKDIR /src
# Ninja starts one compile job for each CPU of the node, also when the build
# has a lower CPU limit. In CI that was 34 jobs, which did not fit in the
# 8 GiB of the job pod: the build stalled at the memory limit and failed.
ARG BUILD_JOBS=4
# MpvQt comes from the bundled submodule, as in upstream dev/linux/build.sh.
RUN \
    cmake -B build -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DUSE_STATIC_MPVQT=ON \
        -DCHECK_FOR_UPDATES=OFF \
    && cmake --build build --parallel "${BUILD_JOBS}" \
    && DESTDIR=/out cmake --install build
# Record the Debian packages that own the shared libraries the binary links.
# The runtime stage installs exactly these, so no -dev package leaks in.
RUN \
    ldd /out/usr/bin/jellyfin-desktop \
        | awk '/=> \// { print $3 }' \
        | xargs -r realpath \
        | xargs -r dpkg -S 2>/dev/null \
        | cut -d: -f1 | sort -u > /out/packages.txt \
    && cat /out/packages.txt


FROM docker.io/library/golang:1.27@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS launcher
ARG VERSION=devel
# renovate: datasource=go depName=git.rphilipsen.nl/ronald245/kiosk-launcher
ARG LAUNCHER_VERSION=v1.1.0
RUN CGO_ENABLED=0 GOBIN=/out go install -trimpath -ldflags="-s -w -X main.version=${VERSION}" \
    "git.rphilipsen.nl/ronald245/kiosk-launcher@${LAUNCHER_VERSION}"

FROM docker.io/library/debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS runtime
ENV DEBIAN_FRONTEND=noninteractive
COPY --from=build /out/packages.txt /tmp/packages.txt
# ROOTS: the linked libraries (packages.txt), the QML modules the UI imports
# (upstream debian/control Depends), the Qt Wayland platform plugin, Mesa for
# GL, VA-API drivers for Intel and AMD, fonts, time zones, the D-Bus session
# daemon with nss_wrapper, and CA certificates.
# DROP: tools in the dependency closure that the client never runs.
# fontconfig is installed only to build the font cache here.
# The result: /keep.txt is the closure of ROOTS, /drop.txt is every other
# installed package plus DROP. base-files stays: it owns /bin, /lib, /lib64.
RUN \
    ROOTS="qml6-module-qtwebengine qml6-module-qtwebchannel \
        qml6-module-qtquick-controls qml6-module-qtquick-window \
        qml6-module-qtqml-workerscript qml6-module-qtquick-templates \
        qml6-module-qt-labs-platform qt6-wayland libgl1-mesa-dri libegl1 \
        intel-media-va-driver mesa-va-drivers fonts-noto-core tzdata \
        dbus-daemon dbus-session-bus-common libnss-wrapper ca-certificates \
        base-files" \
    && DROP="dbus-bin debconf fontconfig openssl sysvinit-utils" \
    && apt-get update \
    && xargs -a /tmp/packages.txt apt-get install -y --no-install-recommends \
    && apt-get install -y --no-install-recommends $ROOTS fontconfig \
    && apt-cache depends --recurse --no-recommends --no-suggests \
        --no-conflicts --no-breaks --no-replaces --no-enhances \
        $ROOTS $(cat /tmp/packages.txt) \
        | grep -E '^[a-z0-9]' | sort -u > /tmp/closure \
    && dpkg-query -W -f '${Package}\n' | sort -u > /tmp/installed \
    && printf '%s\n' $DROP | sort -u > /tmp/deny \
    && comm -12 /tmp/installed /tmp/closure | comm -23 - /tmp/deny > /keep.txt \
    && comm -23 /tmp/installed /keep.txt > /drop.txt \
    && fc-cache -f \
    && rm -rf /var/lib/apt/lists/* /tmp/* \
    && mkdir -m 0777 /config /cache \
    && echo "keep: $(wc -l < /keep.txt) packages, drop: $(tr '\n' ' ' < /drop.txt)"
COPY --from=build /out/usr/ /usr/

FROM docker.io/library/debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS rootfs
COPY --from=runtime / /rootfs/
# Delete the files and links of every dropped package. Directories stay, so
# shared directories and the merged-usr links are safe. The C.UTF-8 locale
# in /usr/lib/locale stays, although libc-bin owns it. Then delete the
# package databases and the documentation.
RUN \
    set -eu; \
    cd /rootfs; \
    while read -r pkg; do \
        for list in "var/lib/dpkg/info/$pkg.list" "var/lib/dpkg/info/$pkg:amd64.list"; do \
            [ -f "$list" ] || continue; \
            while IFS= read -r path; do \
                case "$path" in /usr/lib/locale/*) continue ;; esac; \
                if [ -d "/rootfs$path" ]; then continue; fi; \
                if [ -e "/rootfs$path" ] || [ -L "/rootfs$path" ]; then rm -f "/rootfs$path"; fi; \
            done < "$list"; \
        done; \
    done < drop.txt; \
    rm -rf keep.txt drop.txt var/lib/dpkg var/lib/apt var/cache/apt \
        var/cache/debconf var/log/* etc/apt \
        usr/share/doc usr/share/man usr/share/info usr/share/lintian
# Fail the build if a shell or a package tool is left, or if a binary, Qt
# plugin, QML module or driver has a missing library. ld.so --list from the
# tree itself needs no ldd and no shell.
RUN \
    set -eu; \
    for f in bin/sh bin/bash bin/dash usr/bin/env usr/bin/ls usr/bin/apt usr/bin/dpkg; do \
        if [ -e "/rootfs/$f" ]; then echo "unexpected /$f in the image" >&2; exit 1; fi; \
    done; \
    test -d /rootfs/usr/lib/locale/C.utf8; \
    cd /rootfs; \
    find usr/bin/jellyfin-desktop usr/bin/dbus-daemon usr/lib/qt6/libexec \
        usr/lib/x86_64-linux-gnu/dri usr/lib/x86_64-linux-gnu/qt6/plugins \
        usr/lib/x86_64-linux-gnu/qt6/qml usr/lib/x86_64-linux-gnu/libnss_wrapper.so \
        -type f \( -name '*.so' -o -perm -u+x \) > /tmp/elf; \
    missing=$(while read -r f; do \
        chroot /rootfs /usr/lib64/ld-linux-x86-64.so.2 --list "/$f" 2>&1 \
            | grep 'not found' | sed "s|^|/$f: |" || true; \
    done < /tmp/elf); \
    if [ -n "$missing" ]; then echo "$missing" >&2; exit 1; fi; \
    echo "checked $(wc -l < /tmp/elf) files"

FROM scratch
COPY --from=rootfs /rootfs/ /
COPY --from=launcher /out/kiosk-launcher /usr/local/bin/launcher

# The Chromium sandbox needs user namespaces, which a pod does not get.
ENV \
    PATH=/usr/local/bin:/usr/bin \
    LANG=C.UTF-8 \
    HOME=/config \
    XDG_CACHE_HOME=/cache \
    QT_QPA_PLATFORM=wayland \
    QTWEBENGINE_DISABLE_SANDBOX=1

# Non-root by default. Set the pod's user to the compositor's user, so that
# the client can open the Wayland socket.
USER 65532:65532

ENTRYPOINT ["/usr/local/bin/launcher", "/usr/bin/jellyfin-desktop"]
CMD ["--tv", "--fullscreen"]

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="jellyfin-desktop" \
    org.opencontainers.image.description="Jellyfin Desktop client for a Wayland kiosk compositor" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.version="${VERSION}"
