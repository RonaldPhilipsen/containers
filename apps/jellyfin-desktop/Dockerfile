# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# jellyfin-desktop: the Jellyfin Desktop client (Qt 6, QtWebEngine, libmpv)
# as a Wayland client for a kiosk compositor such as weston kiosk-shell.
#
# Upstream ships Linux builds only as an AppImage and a Flatpak. This image
# builds the release tag from source on Debian trixie, so Qt, mpv and the
# VA-API drivers come from Debian and match each other.
#
# The pod must provide:
#   WAYLAND_DISPLAY and XDG_RUNTIME_DIR : the compositor socket
#   /config                             : persistent settings (HOME)
#   /cache                              : cache (XDG_CACHE_HOME)
#   /dev/dri                            : render node for VA-API and GL
#   /dev/snd                            : sound card for mpv (ALSA)
#   /dev/shm                            : a memory emptyDir, QtWebEngine
#                                         needs more than the 64 MiB default
FROM docker.io/library/debian:trixie-slim@sha256:a72b4433de1cf7d6bae0c4cee74d0547f58601a643b3375f070c51600d63b6b2 AS build
ARG VERSION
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
# The tag has a v prefix. VERSION may or may not have one.
RUN git clone --depth 1 --recurse-submodules --shallow-submodules \
        --branch "v${VERSION#v}" https://github.com/jellyfin/jellyfin-desktop.git /src
WORKDIR /src
# MpvQt comes from the bundled submodule, as in upstream dev/linux/build.sh.
RUN \
    cmake -B build -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DUSE_STATIC_MPVQT=ON \
        -DCHECK_FOR_UPDATES=OFF \
    && cmake --build build \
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

FROM docker.io/library/debian:trixie-slim@sha256:a72b4433de1cf7d6bae0c4cee74d0547f58601a643b3375f070c51600d63b6b2
ENV DEBIAN_FRONTEND=noninteractive
COPY --from=build /out/packages.txt /tmp/packages.txt
# Runtime: the linked libraries, the QML modules the UI imports (upstream
# debian/control Depends), the Qt Wayland platform plugin, Mesa for GL,
# VA-API drivers for Intel and AMD, fonts, and dbus for screensaver control.
RUN \
    apt-get update \
    && xargs -a /tmp/packages.txt apt-get install -y --no-install-recommends \
    && apt-get install -y --no-install-recommends \
        qml6-module-qtwebengine qml6-module-qtwebchannel \
        qml6-module-qtquick-controls qml6-module-qtquick-window \
        qml6-module-qtqml-workerscript qml6-module-qtquick-templates \
        qml6-module-qt-labs-platform \
        qt6-wayland libgl1-mesa-dri libegl1 \
        intel-media-va-driver mesa-va-drivers \
        fonts-noto-core dbus libnss-wrapper ca-certificates \
    && rm -rf /var/lib/apt/lists/* /tmp/packages.txt \
    && mkdir -m 0777 /config /cache
COPY --from=build /out/usr/ /usr/
COPY entrypoint.sh /usr/local/bin/entrypoint.sh

# The Chromium sandbox needs user namespaces, which a pod does not get.
ENV \
    LANG=C.UTF-8 \
    HOME=/config \
    XDG_CACHE_HOME=/cache \
    QT_QPA_PLATFORM=wayland \
    QTWEBENGINE_DISABLE_SANDBOX=1

# Non-root by default. Set the pod's user to the compositor's user, so that
# the client can open the Wayland socket.
USER 65532:65532

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["--tv", "--fullscreen"]

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="jellyfin-desktop" \
    org.opencontainers.image.description="Jellyfin Desktop client for a Wayland kiosk compositor" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.version="${VERSION}"
