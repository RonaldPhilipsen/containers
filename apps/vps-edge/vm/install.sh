#!/usr/bin/env bash
# Runs in the installer VM, see run.sh. It installs the system image on the
# second disk. 10.0.2.2 is the container around the VM, with a registry.
set -euo pipefail

value() { sed -n "s/.*\bvm\.$1=\([^ ]*\).*/\1/p" /proc/cmdline; }
target=$(value target)
kargs=$(value kargs)

nm-online -q -t 60
skopeo --insecure-policy copy -q --src-tls-verify=false --preserve-digests \
    docker://10.0.2.2:5055/system:install containers-storage:localhost/system:install
# The Towonel image comes from the same registry. It has a digest, so it must
# be the correct one.
cat >/tmp/registries.conf <<'CONF'
[[registry]]
location = "git.ow-ops.eu"
[[registry.mirror]]
location = "10.0.2.2:5055"
insecure = true
CONF

options=()
for karg in $kargs; do options+=(--karg "$karg"); done
# --generic-image installs GRUB for BIOS and for UEFI. Without
# --bound-images pull, bootc copies the Towonel image from the storage of the
# installer. That fails for an image with a digest: "Copying this image would
# require changing layer representation".
podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
    --network=host -v /dev:/dev -v /var/lib/containers:/var/lib/containers \
    -v /tmp/registries.conf:/etc/containers/registries.conf.d/vm-test.conf:ro \
    localhost/system:install \
    bootc install to-disk --generic-image --filesystem xfs --bound-images pull \
    --target-imgref "$target" --enforce-container-sigpolicy \
    "${options[@]}" /dev/vdb
sync
echo
echo VM-INSTALL-OK
