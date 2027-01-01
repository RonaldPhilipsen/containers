# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
#
# vps-edge: the Fedora bootc system of a public VPS. This is a complete
# operating system with a kernel, not an application container.
#
# The image is public, so it holds no secret. SSH accepts one key for the
# user admin. The firewall drops everything that rootfs/etc/nftables does
# not allow. systemd starts one container with Towonel and Caddy, from the
# Quadlet file in rootfs/usr/share/containers/systemd.
FROM quay.io/fedora/fedora-bootc:45@sha256:84d3b4c6a7420f123f4c233fd468dc66fc9a9f0def243b7ea37c711b8e48dc82

# Remove the services that listen on the network, and the tools that a VPS
# does not need. dnf refuses to remove a protected package, and the test
# makes sure that bootc, podman, NetworkManager and the kernel are present.
# The metadata of dnf goes too, because /var is not part of an update.
RUN \
    dnf -y remove \
        avahi \
        fwupd \
        nfs-utils \
        passim \
        'qemu-user-static*' \
        rpcbind \
        samba-common \
        sssd-common \
        toolbox \
        udisks2 \
    && dnf -y install --setopt=install_weak_deps=False \
        greenboot \
        node-exporter \
        wireguard-tools \
    && dnf clean all \
    && rm -rf /run/dnf /var/cache/ldconfig/aux-cache /var/cache/libdnf5 /var/lib/dnf /var/log/dnf5.log*

# The collector for logs, metrics and traces (otelcol.service). It is not a
# container, because its image has no journalctl to read the journal.
COPY --from=docker.io/otel/opentelemetry-collector-contrib:0.167.0@sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0 /otelcol-contrib /usr/bin/otelcol-contrib

COPY rootfs/ /

# The name of this image in the registry, and the public key of its
# signature (a file in this folder). A VM test can set its own values.
ARG IMAGE_REF=ghcr.io/ronaldphilipsen/vps-edge
ARG COSIGN_PUB=cosign.pub
COPY ${COSIGN_PUB} /usr/share/vps-edge/cosign.pub

# Write the name into the signature rules. Stop if a value is empty or wrong,
# because an image with wrong rules cannot update itself. The name must start
# with a registry. A private key in this public image must never happen, and
# openssl accepts one as a public key.
# policy.json also accepts containers-storage, which is storage on the same
# machine that only root can write. "bootc install" reads the images from it.
RUN \
    printf '%s' "${IMAGE_REF}" | grep -Ezqx '([a-z0-9.-]+:[0-9]+|[a-z0-9-]+\.[a-z0-9.-]+|localhost)(/[a-z0-9._-]+)+' \
    && sed -i "s|@IMAGE_REF@|${IMAGE_REF}|" /etc/containers/policy.json /etc/containers/registries.d/vps-edge.yaml \
    && jq -e --arg ref "${IMAGE_REF}" '.transports.docker[$ref][0].type == "sigstoreSigned"' /etc/containers/policy.json \
    && ! grep -r '@IMAGE_REF@' /etc/containers \
    && grep -Fxq -e '-----BEGIN PUBLIC KEY-----' /usr/share/vps-edge/cosign.pub \
    && ! grep -Fq 'PRIVATE KEY' /usr/share/vps-edge/cosign.pub \
    && openssl pkey -pubin -in /usr/share/vps-edge/cosign.pub -noout

# Remove the tag from the Towonel image, so that only name@digest is left. The
# file in Git keeps the tag for Renovate. After an update, bootc 1.17 deletes
# each image whose name in the Quadlet is not equal to the name in the storage,
# and the storage has no tag. The server must then download Towonel at the next
# boot, and a problem with the network makes a good update fail.
RUN \
    quadlet=/usr/share/containers/systemd/towonel.container \
    && sed -Ei 's|^(Image=[^@]+):[^:@/]+@|\1@|' "${quadlet}" \
    && grep '^Image=' "${quadlet}" \
    && [ "$(grep -c '^Image=' "${quadlet}")" = 1 ] \
    && grep -Eq '^Image=[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+@sha256:[0-9a-f]{64}$' "${quadlet}"

# If the boot counter ends and there is only one image, GRUB starts its second
# menu entry. In UEFI mode that would be the firmware settings, which wait for a
# person. Without this entry, GRUB starts the image again.
RUN rm /usr/lib/bootupd/grub2-static/configs.d/30_uefi-firmware.cfg

# Git does not keep the exact file modes, so set those that matter.
RUN \
    chmod 0750 /etc/sudoers.d \
    && chmod 0755 /usr/libexec/vps-update /usr/libexec/vps-reject-image /usr/libexec/vps-grubenv /usr/libexec/vps-check-install /usr/libexec/otelcol-repair /usr/libexec/vps-home-key /usr/libexec/vps-metrics \
    && chmod 0440 /etc/sudoers.d/vps-edge \
    && chmod 0644 /usr/share/vps-edge/authorized_keys /usr/share/vps-edge/cosign.pub \
    && chmod 0600 /etc/NetworkManager/system-connections/vps-edge.nmconnection \
    && chmod 0700 /etc/wireguard \
    && chmod 0600 /etc/wireguard/wg-home.conf \
    && systemd-sysusers vps-edge.conf \
    && systemctl enable nftables.service sshd.service chronyd.service greenboot-healthcheck.service prometheus-node-exporter.service otelcol.service bootc-fetch-apply-updates.timer vps-home-key.service vps-metrics.timer wg-quick@wg-home.service \
    && systemctl mask rpm-ostree-countme.timer

# OCI image labels. Keep this block last so that changed values only rebuild this step.
ARG VERSION=devel
LABEL \
    org.opencontainers.image.title="vps-edge" \
    org.opencontainers.image.description="Fedora bootc system image for a public VPS" \
    org.opencontainers.image.url="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.source="https://github.com/RonaldPhilipsen/containers" \
    org.opencontainers.image.version="${VERSION}"
