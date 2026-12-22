# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# grayjay-desktop: Grayjay Desktop (FUTO) as a Wayland client for a kiosk
# compositor such as weston kiosk-shell.
#
# The image holds the official Linux build, unchanged except for two files
# that are left out:
#   Portable            : with this file Grayjay writes its data next to the
#                         binary. Without it the data goes to $HOME/Grayjay,
#                         so the root filesystem can be read-only.
#   UpdaterConfig.json  : without it Grayjay does not offer to update itself.
#                         A new version is a new image.
#
# The final image is FROM scratch: no shell, no package manager, no
# coreutils. A Debian stage installs the runtime packages, a prune stage
# deletes the files of every package outside their dependency closure and of
# the tools in DROP below, and the build fails if a library is missing.
#
# The entrypoint is the kiosk launcher, a small static Go program that the
# jellyfin-desktop image uses too. It is the module
# git.rphilipsen.nl/ronald245/kiosk-launcher, which the build installs at
# the version LAUNCHER_VERSION. The launcher runs Grayjay as its child.
# Before every start it waits for a
# connected display and for the compositor socket. When the compositor
# stops (weston restarts on HDMI hotplug), Grayjay exits with code 0, and
# the launcher starts it again (KIOSK_RESTART=always). Grayjay catches
# SIGTERM and keeps running, so the launcher kills it 3 seconds after a
# stop signal (KIOSK_STOP_TIMEOUT).
#
# The pod must provide:
#   WAYLAND_DISPLAY and XDG_RUNTIME_DIR : the compositor socket
#   /config                             : persistent data (HOME)
#   /tmp                                : writable
#   /dev/dri                            : render node for GL and VA-API
#   /dev/snd                            : sound card (ALSA)
#   /dev/shm                            : a memory emptyDir, Chromium needs
#                                         more than the 64 MiB default
#
# Optional environment for the launcher:
#   KIOSK_AUDIO=hdmi           : find the HDMI output with a sink connected
#                                (/sys/class/input, /dev/snd) and make it
#                                the ALSA default in $HOME/.asoundrc
#   KIOSK_AUDIO_SINK=<names>   : sink names to prefer, separated by commas,
#                                for an amplifier on a separate HDMI port
#   OTEL_EXPORTER_OTLP_ENDPOINT: an OTLP/HTTP collector for the metrics and
#                                traces of the launcher
#
# Plugins (sources):
#   GRAYJAY_PLUGINS=<addresses> : addresses of plugin configurations,
#                                 separated by spaces or line ends, for
#                                 example
#                                 https://plugins.grayjay.app/Nebula/NebulaConfig.json.
#                                 After every start of Grayjay, the program
#                                 grayjay-plugins asks Grayjay to install
#                                 and enable the ones that are missing,
#                                 through the DevTools port of its Chromium.
#                                 Grayjay checks and stores them as for its
#                                 "Install from URL" button. An installed
#                                 plugin keeps its login and its settings.
#
# Grayjay Desktop is under the FUTO Source First License 1.1 (non-commercial
# use). The license text is in /usr/share/licenses/grayjay-desktop.
FROM docker.io/library/debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS fetch
ARG UPSTREAM_VERSION
# sha256 of Grayjay.Desktop-linux-x64-v<UPSTREAM_VERSION>.zip. Change it
# together with UPSTREAM_VERSION in docker-bake.hcl.
ARG UPSTREAM_SHA256
ENV DEBIAN_FRONTEND=noninteractive
RUN \
    apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl unzip \
    && rm -rf /var/lib/apt/lists/*
RUN \
    curl -fsSL -o /tmp/grayjay.zip \
        "https://updater.grayjay.app/Apps/Grayjay.Desktop/${UPSTREAM_VERSION}/Grayjay.Desktop-linux-x64-v${UPSTREAM_VERSION}.zip" \
    && echo "${UPSTREAM_SHA256}  /tmp/grayjay.zip" | sha256sum -c - \
    && unzip -q /tmp/grayjay.zip -d /tmp/x \
    && mv "/tmp/x/Grayjay.Desktop-linux-x64-v${UPSTREAM_VERSION}" /opt/grayjay \
    && cd /opt/grayjay \
    && rm -r Portable UpdaterConfig.json x86 x64 ./*.pdb \
    && chmod 0755 Grayjay ffmpeg FUTO.Updater.Client cef/justcefnative \
    && chmod -R go-w . \
    && rm -rf /tmp/grayjay.zip /tmp/x
# The Linux build has no license file. The text comes from a fixed commit of
# the source repository.
ADD --checksum=sha256:4d8522558ced82190b4b7e2d86d0955e4dc910d0fbb8eb2f01eed7cacd4f94ef \
    https://raw.githubusercontent.com/futo-org/Grayjay.Desktop/7a679c1a26c2ed0adbc3a4bc28bfaaf70707533f/LICENSE.md \
    /licenses/LICENSE.md

FROM docker.io/library/golang:1.27@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS launcher
ARG VERSION=devel
# renovate: datasource=go depName=git.rphilipsen.nl/ronald245/kiosk-launcher
ARG LAUNCHER_VERSION=v1.1.0
RUN CGO_ENABLED=0 GOBIN=/out go install -trimpath -ldflags="-s -w -X main.version=${VERSION}" \
    "git.rphilipsen.nl/ronald245/kiosk-launcher@${LAUNCHER_VERSION}"

# grayjay-plugins: installs the plugins of GRAYJAY_PLUGINS in the running
# Grayjay. The launcher runs it after every start of Grayjay.
FROM docker.io/library/golang:1.27@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS plugins
WORKDIR /src
COPY plugins/go.mod plugins/go.sum ./
RUN go mod download && go mod verify
COPY plugins/ ./
RUN go test ./...
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/grayjay-plugins .

FROM docker.io/library/debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS runtime
ENV DEBIAN_FRONTEND=noninteractive
# ROOTS: the libraries that Grayjay (.NET) and its Chromium (CEF) link or
# load: GTK 3 and NSS, GL, EGL and GBM with the Mesa drivers, VA-API drivers
# for Intel and AMD, ALSA, ICU and OpenSSL for .NET, libsecret, the Wayland
# and X11 client libraries, fonts, time zones and CA certificates.
# DROP: tools in the dependency closure that Grayjay never runs.
# fontconfig is installed only to build the font cache here.
# The result: /keep.txt is the closure of ROOTS, /drop.txt is every other
# installed package plus DROP. base-files stays: it owns /bin, /lib, /lib64.
RUN \
    ROOTS="ca-certificates tzdata \
        libgtk-3-0t64 libnss3 libatk-bridge2.0-0t64 libcups2t64 \
        libpango-1.0-0 libcairo2 libxkbcommon0 \
        libgl1 libegl1 libgbm1 libdrm2 libgl1-mesa-dri \
        intel-media-va-driver mesa-va-drivers \
        libwayland-client0 libwayland-egl1 libwayland-cursor0 \
        libx11-6 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 \
        libasound2t64 libsecret-1-0 libicu76 libssl3t64 \
        fonts-noto-core fonts-noto-color-emoji base-files" \
    && DROP="debconf fontconfig openssl sysvinit-utils" \
    && apt-get update \
    && apt-get install -y --no-install-recommends $ROOTS fontconfig \
    && apt-cache depends --recurse --no-recommends --no-suggests \
        --no-conflicts --no-breaks --no-replaces --no-enhances $ROOTS \
        | grep -E '^[a-z0-9]' | sort -u > /tmp/closure \
    && dpkg-query -W -f '${Package}\n' | sort -u > /tmp/installed \
    && printf '%s\n' $DROP | sort -u > /tmp/deny \
    && comm -12 /tmp/installed /tmp/closure | comm -23 - /tmp/deny > /keep.txt \
    && comm -23 /tmp/installed /keep.txt > /drop.txt \
    && fc-cache -f \
    && rm -rf /var/lib/apt/lists/* /tmp/* \
    && mkdir -m 0777 /config \
    && echo "keep: $(wc -l < /keep.txt) packages, drop: $(tr '\n' ' ' < /drop.txt)"
COPY --from=fetch /opt/grayjay /opt/grayjay
COPY --from=fetch /licenses/LICENSE.md /usr/share/licenses/grayjay-desktop/LICENSE.md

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
# Fail the build if a shell or a package tool is left, if one of the two
# left-out files is back, or if a binary, a library or a driver has a
# missing library. ld.so --list from the tree itself needs no ldd and no
# shell.
RUN \
    set -eu; \
    cd /rootfs; \
    for f in bin/sh bin/bash bin/dash usr/bin/env usr/bin/ls usr/bin/apt usr/bin/dpkg \
        opt/grayjay/Portable opt/grayjay/UpdaterConfig.json; do \
        if [ -e "$f" ]; then echo "unexpected /$f in the image" >&2; exit 1; fi; \
    done; \
    test -d usr/lib/locale/C.utf8; \
    test -s usr/share/licenses/grayjay-desktop/LICENSE.md; \
    test -x opt/grayjay/Grayjay; \
    test -x opt/grayjay/cef/justcefnative; \
    find opt/grayjay -maxdepth 1 -type f \( -name '*.so' -o -perm -u+x \) > /tmp/elf; \
    echo opt/grayjay/cef/justcefnative >> /tmp/elf; \
    echo opt/grayjay/cef/libcef.so >> /tmp/elf; \
    find usr/lib/x86_64-linux-gnu/dri usr/lib/x86_64-linux-gnu/gtk-3.0 \
        usr/lib/x86_64-linux-gnu/gdk-pixbuf-2.0 -type f -name '*.so' >> /tmp/elf; \
    missing=$(while read -r f; do \
        chroot /rootfs /usr/lib64/ld-linux-x86-64.so.2 --list "/$f" 2>&1 \
            | grep 'not found' | sed "s|^|/$f: |" || true; \
    done < /tmp/elf); \
    if [ -n "$missing" ]; then echo "$missing" >&2; exit 1; fi; \
    echo "checked $(wc -l < /tmp/elf) files"

FROM scratch
COPY --from=rootfs /rootfs/ /
COPY --from=launcher /out/kiosk-launcher /usr/local/bin/launcher
COPY --from=plugins /out/grayjay-plugins /usr/local/bin/grayjay-plugins

# XDG_SESSION_TYPE makes the Chromium of Grayjay choose Wayland. Without
# it Chromium wants an X server and exits. The Chromium sandbox needs user
# namespaces, which a pod does not get. KIOSK_RESTART and
# KIOSK_STOP_TIMEOUT are for the launcher: Grayjay exits with code 0 when
# it loses its display, and it does not stop on SIGTERM. A Grayjay that the
# launcher killed leaves the lock of its Chromium profile, and the next
# Grayjay does not start with it, so the launcher deletes it (KIOSK_CLEAN).
# KIOSK_POST_START runs grayjay-plugins after every start of Grayjay.
ENV \
    PATH=/usr/local/bin:/usr/bin \
    LANG=C.UTF-8 \
    HOME=/config \
    XDG_SESSION_TYPE=wayland \
    GRAYJAY_NO_SANDBOX=1 \
    KIOSK_RESTART=always \
    KIOSK_STOP_TIMEOUT=3s \
    KIOSK_CLEAN=/config/Grayjay/cef_cache/Singleton* \
    KIOSK_POST_START=/usr/local/bin/grayjay-plugins \
    OTEL_SERVICE_NAME=grayjay-desktop

# Non-root by default. Set the pod's user to the compositor's user, so that
# Grayjay can open the Wayland socket.
USER 65532:65532
WORKDIR /opt/grayjay

# The DevTools port is for grayjay-plugins. Chromium opens it on the
# loopback address only, so it is reachable from the containers of the pod
# and from nowhere else. Whoever reaches it controls the browser of
# Grayjay: do not run this image with the network of the host.
ENTRYPOINT ["/usr/local/bin/launcher", "/opt/grayjay/Grayjay"]
CMD ["--fullscreen", "--remote-debugging-port=9222"]

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="grayjay-desktop" \
    org.opencontainers.image.description="Grayjay Desktop for a Wayland kiosk compositor" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.licenses="LicenseRef-FUTO-Source-First-1.1" \
    org.opencontainers.image.version="${VERSION}"
