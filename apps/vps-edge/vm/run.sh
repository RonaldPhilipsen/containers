#!/usr/bin/env bash
# Build disks of the vps-edge image and run them in QEMU. This needs only
# rootless Podman and /dev/kvm. No command needs root.
#
#   run.sh build                       build the test images, sign them and
#                                      install the first one on a disk
#   run.sh disk <image> <file.qcow2>   install an image from a registry on a
#                                      disk for the VPS. This checks the
#                                      signature with cosign.pub. The VPS then
#                                      follows the tag stable of that image.
#   run.sh start <name> <bios|uefi>    start a VM from the test disk
#   run.sh ssh <name> [command...]     run a command as admin in the VM
#   run.sh stop <name>                 stop the VM and delete its disk
#   run.sh clean                       delete all VMs, images and files of
#                                      this program
#
# VPS_EDGE_VM_PREFIX and VPS_EDGE_VM_DIR give other names to the containers,
# the images and the folder, so that two tests can run at the same time.
#
# Each VM runs in its own container without a network, so nothing in a VM can
# reach the internet or the workstation. The container also has the registry,
# which holds the signed and the bad images.
#
# The test images are the real image with these changes:
#   - IMAGE_REF and COSIGN_PUB have test values (build arguments)
#   - authorized_keys has a test key
#   - sshd lets the test forward two ports to the VM. The other rules of sshd
#     are the same.
#   - Podman accepts the local registry without TLS, also as a mirror of the
#     registry of Towonel
#   - ACME_DIRECTORY is an address where nothing listens
#   - the firewall accepts SSH from QEMU, because the test has no tunnel
# Many scripts below run in a container or a VM, not here.
# shellcheck disable=SC2016
set -euo pipefail

VM_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
APP_DIR=$(dirname "$VM_DIR")
# This folder needs about 30 GB. Git ignores it.
WORK=${VPS_EDGE_VM_DIR:-$APP_DIR/../../.cache/vps-edge-vm}
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)

prefix=${VPS_EDGE_VM_PREFIX:-vps-edge-vm}
# Only committed files are in the test images. This can be another commit.
revision=${VPS_EDGE_REV:-HEAD}
runner=localhost/$prefix-runner
registry=127.0.0.1:5055
ref=$registry/vps-edge
towonel=towonel/towonel-hub-caddy
# The size of the disk image. The VPS makes the last partition larger at the
# first boot.
image_size=10G
disk_size=${VPS_EDGE_DISK_SIZE:-64G}

say() { echo "[$(date +%T)] $*" >&2; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# in_runner [podman options --] <command...>: run one command in a new
# container that has no network.
in_runner() {
    local options=(--network "${NETWORK:-none}")
    if [[ " $* " == *" -- "* ]]; then
        while [ "$1" != -- ]; do options+=("$1"); shift; done
        shift
    fi
    podman run --rm -i --security-opt label=disable --device /dev/kvm \
        -v "$WORK:/work" -v "$VM_DIR:/vm:ro" "${options[@]}" "$runner" "$@"
}

# The digests are important: this container checks the signature of the disk
# for the real server.
build_runner() {
    say "building the container with QEMU"
    podman build -q -t "$runner" - >/dev/null <<'DOCKERFILE'
FROM quay.io/fedora/fedora:45@sha256:41860454cf28c8c6a5b4196c2c828efecd5dec39ece2969a295dbb700d11895c
RUN dnf -y install --setopt=install_weak_deps=False qemu-system-x86-core qemu-img \
        qemu-device-display-virtio-vga edk2-ovmf openssh-clients sshpass skopeo e2fsprogs \
        jq openssl chrony dnsmasq curl iproute socat \
    && dnf clean all
COPY --from=ghcr.io/sigstore/cosign/cosign:v3.1.7@sha256:14c59b6bf8c81a92558aef3628978860e0ca4997797cff8d1bb363d61266134d /ko-app/cosign /usr/bin/cosign
COPY --from=docker.io/library/registry:3@sha256:b16f50434f3fc0f545c4b340b166b0d80f229c027859729bff1407396d006586 /bin/registry /usr/bin/registry
COPY --from=docker.io/otel/opentelemetry-collector-contrib:0.167.0@sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0 /otelcol-contrib /usr/bin/otelcol-contrib
DOCKERFILE
}

make_keys() {
    [ ! -e "$WORK/keys/done" ] || return 0
    say "making the test keys"
    mkdir -p "$WORK/keys"
    in_runner bash -euo pipefail -c '
        cd /work/keys
        export COSIGN_PASSWORD=
        for name in good wrong; do
            cosign generate-key-pair --output-key-prefix "$name" >/dev/null 2>&1
        done
        ssh-keygen -q -t ed25519 -N "" -C "" -f ssh
        touch done'
}

# to_oci <image> <tag>: copy an image of Podman to the folder oci
to_oci() { podman push -q "$1" "oci:$WORK/oci:$2"; }

# test_image <tag>: add the lines from stdin to the first test image
test_image() {
    say "building the test image $1"
    { echo "FROM localhost/$prefix:base"
      echo "RUN echo $1 >/usr/share/vps-edge/vm-test"
      cat; } | podman build -q -t "localhost/$prefix:$1" - >/dev/null
    to_oci "localhost/$prefix:$1" "$1"
}

build_images() {
    local context=$WORK/context image digest
    say "building the image with the test key"
    rm -rf "$context" "$WORK/oci"
    mkdir -p "$context"
    git -C "$APP_DIR" archive "$revision" . | tar -x -C "$context"
    cp "$WORK/keys/good.pub" "$context/test.pub"
    podman build -q --build-arg "IMAGE_REF=$ref" --build-arg COSIGN_PUB=test.pub \
        --build-arg VERSION=vm-test -t "localhost/$prefix:real" "$context" >/dev/null

    mkdir -p "$context/test"
    cp "$WORK/keys/ssh.pub" "$context/test/authorized_keys"
    cat >"$context/test/registries.conf" <<CONF
[[registry]]
location = "$registry"
insecure = true
[[registry]]
location = "git.ow-ops.eu"
[[registry.mirror]]
location = "$registry"
insecure = true
CONF
    # sshd uses the first value that it reads, so this file comes before
    # 10-vps-edge.conf. The ports are those of the tunnel in "start".
    cat >"$context/test/sshd.conf" <<'CONF'
AllowTcpForwarding remote
PermitListen 127.0.0.1:5055 127.0.0.1:4319
CONF
    podman build -q -t "localhost/$prefix:base" -f - "$context/test" >/dev/null <<DOCKERFILE
FROM localhost/$prefix:real
COPY authorized_keys /usr/share/vps-edge/authorized_keys
COPY registries.conf /etc/containers/registries.conf.d/vm-test.conf
COPY sshd.conf /etc/ssh/sshd_config.d/05-vm-test.conf
RUN chmod 0644 /usr/share/vps-edge/authorized_keys /etc/ssh/sshd_config.d/05-vm-test.conf \
    && install -d -m 0750 -g otelcol /etc/vps-edge \
    && echo ACME_DIRECTORY=https://127.0.0.1:14000/dir >/etc/vps-edge/towonel.env \
    && chmod 0600 /etc/vps-edge/towonel.env
RUN sed -i 's/^\( *\)tcp dport 443 accept$/&\n\1ip saddr { 10.0.2.2, 159.195.20.2 } tcp dport 22 accept/' /etc/nftables/vps-edge.nft \
    && grep -Fq 'ip saddr { 10.0.2.2, 159.195.20.2 } tcp dport 22 accept' /etc/nftables/vps-edge.nft
DOCKERFILE

    # A second Towonel image, to see that an update also brings a new one
    image=$(sed -n 's/^Image=//p' "$context/rootfs/usr/share/containers/systemd/towonel.container")
    podman pull -q "$image" >/dev/null
    NETWORK=pasta in_runner skopeo copy -q --preserve-digests \
        "docker://${image%%:*}@${image##*@}" oci:/work/oci:towonel-1
    podman build -q -t "localhost/$prefix:towonel-2" - >/dev/null <<DOCKERFILE
FROM $image
LABEL vm-test=2
DOCKERFILE
    to_oci "localhost/$prefix:towonel-2" towonel-2
    digest=$(in_runner skopeo inspect --format '{{.Digest}}' oci:/work/oci:towonel-2)

    test_image v1 </dev/null
    test_image v2 <<DOCKERFILE
RUN sed -i 's|^\(Image=[^@]*@\).*|\1$digest|' /usr/share/containers/systemd/towonel.container
DOCKERFILE
    local tag
    for tag in v3 v4 v5 v6 unsigned wrongkey; do test_image "$tag" </dev/null; done
    # Its Towonel image is new too, so a rollback needs the old one again
    test_image broken <<DOCKERFILE
RUN sed -i 's|^\(Image=[^@]*@\).*|\1$digest|' /usr/share/containers/systemd/towonel.container
RUN echo 'this is not a Caddyfile {' >>/usr/share/vps-edge/Caddyfile
DOCKERFILE
}

# The commands that start the registry in a container
registry_config='
version: 0.1
storage: {filesystem: {rootdirectory: /work/ROOT}, delete: {enabled: true}}
http: {addr: 127.0.0.1:5055}
log: {level: error, accesslog: {disabled: true}}'

build_registry() {
    say "filling and signing the registry"
    rm -rf "$WORK/registry"
    in_runner --env "CONFIG=${registry_config/ROOT/registry}" -- bash -euo pipefail -c '
        echo "$CONFIG" >/tmp/registry.yml
        registry serve /tmp/registry.yml >/dev/null 2>&1 &
        until curl -fs http://127.0.0.1:5055/v2/ >/dev/null; do sleep 0.2; done
        copy() { skopeo copy -q --preserve-digests --dest-tls-verify=false "oci:/work/oci:$1" "docker://127.0.0.1:5055/$2"; }
        copy towonel-1 "$2:1"
        copy towonel-2 "$2:2"
        export COSIGN_PASSWORD=
        for tag in v1 v2 v3 v4 v5 v6 broken unsigned wrongkey; do
            copy "$tag" "vps-edge:$tag-amd64"
            digest=$(bash /vm/index.sh "$tag")
            key=good
            case "$tag" in unsigned) continue ;; wrongkey) key=wrong ;; esac
            # The same options as in .forgejo/workflows/app-builder.yaml
            cosign sign --yes --key "/work/keys/$key.key" --recursive --new-bundle-format=false \
                --use-signing-config=false --tlog-upload=false --allow-insecure-registry \
                "127.0.0.1:5055/vps-edge@$digest" >/dev/null 2>/tmp/log || { cat /tmp/log; exit 1; }
        done' - "$ref" "$towonel"
}

# The installer is a VM that starts the files of the system image itself, and
# runs "bootc install to-disk" in it. So bootc, Podman and the kernel have the
# versions of the image, and the workstation needs no root.
build_installer() {
    say "building the installer"
    podman build -q -t "localhost/$prefix:installer" -f - "$VM_DIR" >/dev/null <<DOCKERFILE
FROM ${1:-localhost/$prefix:v1}
COPY install.sh /usr/libexec/vm-install
COPY install.service /usr/lib/systemd/system/vm-install.service
RUN chmod 0755 /usr/libexec/vm-install && rm -f /etc/fstab && touch /etc/fstab
DOCKERFILE
    in_runner --mount "type=image,source=localhost/$prefix:installer,destination=/image" -- bash -euc '
        rm -f /work/installer.ext4
        truncate -s 24G /work/installer.ext4
        mkfs.ext4 -q -d /image /work/installer.ext4
        cp /image/usr/lib/modules/*/vmlinuz /image/usr/lib/modules/*/initramfs.img /work/'
}

# install_disk <OCI tag> <OCI tag of Towonel> <name for updates> <file> [kernel
# arguments]
install_disk() {
    say "installing the image $1 on a disk"
    in_runner --env "CONFIG=${registry_config/ROOT/install-registry}" \
        --env "KARGS=${5:-}" --env "IMAGE_SIZE=$image_size" --env "OCI=${OCI:-oci}" -- bash -euo pipefail -s "$@" <<'SCRIPT'
rm -rf /work/install-registry /work/target.raw "/work/$4"
echo "$CONFIG" >/tmp/registry.yml
registry serve /tmp/registry.yml >/dev/null 2>&1 &
until curl -fs http://127.0.0.1:5055/v2/ >/dev/null; do sleep 0.2; done
copy() { skopeo copy -q --preserve-digests --dest-tls-verify=false "oci:/work/$OCI:$1" "docker://127.0.0.1:5055/$2:install"; }
copy "$1" system
copy "$2" towonel/towonel-hub-caddy
truncate -s "$IMAGE_SIZE" /work/target.raw
qemu-img create -q -f qcow2 -b /work/installer.ext4 -F raw /tmp/installer.qcow2
timeout 1800 qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 2 -m 4096 \
    -display none -serial stdio -no-reboot \
    -drive file=/tmp/installer.qcow2,if=virtio,format=qcow2,cache=unsafe \
    -drive file=/work/target.raw,if=virtio,format=raw,cache=unsafe,discard=unmap \
    -nic user,model=virtio-net-pci \
    -kernel /work/vmlinuz -initrd /work/initramfs.img \
    -append "root=/dev/vda rw console=ttyS0 enforcing=0 audit=0 quiet systemd.show_status=0 systemd.unit=vm-install.service vm.target=$3 vm.kargs=$KARGS" \
    </dev/null >/work/install.log
if ! grep -q 'VM-INSTALL-OK' /work/install.log; then
    grep "vm-install\[" /work/install.log | tail -n 30 >&2
    echo "the installation failed, see install.log" >&2
    exit 1
fi
qemu-img convert -c -O qcow2 /work/target.raw "/work/$4"
rm -rf /work/target.raw /work/install-registry
SCRIPT
    say "the disk $4 has $(du -h "$WORK/$4" | cut -f1)"
}

build() {
    build_runner
    make_keys
    build_images
    build_registry
    build_installer
    install_disk v1 towonel-1 "$ref:stable" base.qcow2 console=ttyS0
}

# disk <image> <file.qcow2>: the disk of the VPS. It has the image of the
# registry without a change. For updates, the VPS always follows the tag stable
# of the same name, also if the disk has the image of another tag: the tag of a
# version never changes, so a server that follows it gets no updates.
disk() {
    local image=$1 file name towonel_image
    file=$(realpath "$2")
    name=${image%:*}
    [[ "$image" == */*:* && "$image" != *@* ]] || fail "use the name of an image with its tag and no digest"
    build_runner
    rm -rf "$WORK/oci-release"
    say "downloading $image and checking its signature"
    # The same rules as in the image, but with the key of this repository
    NETWORK=pasta in_runner -v "$APP_DIR/cosign.pub:/cosign.pub:ro" -- bash -euo pipefail -s "$name" "$image" <<'SCRIPT'
jq -n --arg name "$1" '{default: [{type: "reject"}], transports: {docker: {($name): [
    {type: "sigstoreSigned", keyPath: "/cosign.pub", signedIdentity: {type: "matchRepository"}}]}}}' >/tmp/policy.json
printf 'docker:\n  "%s":\n    use-sigstore-attachments: true\n' "$1" >/etc/containers/registries.d/vps-edge.yaml
# The signatures stay in the registry. An OCI folder cannot have them.
skopeo --policy /tmp/policy.json copy -q --all --preserve-digests --remove-signatures "docker://$2" oci:/work/oci-release:system
SCRIPT
    podman pull -q "oci:$WORK/oci-release:system" | xargs -I{} podman tag {} "localhost/$prefix:release"
    towonel_image=$(podman run --rm "localhost/$prefix:release" \
        sed -n 's/^Image=//p' /usr/share/containers/systemd/towonel.container)
    say "downloading $towonel_image"
    NETWORK=pasta in_runner skopeo copy -q --preserve-digests \
        "docker://${towonel_image%%[:@]*}@${towonel_image##*@}" oci:/work/oci-release:towonel
    build_installer "localhost/$prefix:release"
    OCI=oci-release install_disk system towonel "$name:stable" release.qcow2
    mv "$WORK/release.qcow2" "$file"
    say "$file is ready. Its system image is $(in_runner skopeo inspect --raw oci:/work/oci-release:system | sha256sum | cut -d' ' -f1). It follows $name:stable"
}

# in_vm_container <VM> <command...>: run a command next to the VM
in_vm_container() {
    local name=$1
    shift
    podman exec -i "$prefix-$name" "$@"
}

# monitor <VM> <command...>: send a command to the monitor of QEMU
monitor() {
    local name=$1
    shift
    in_vm_container "$name" socat - UNIX-CONNECT:/tmp/monitor <<<"$*" >/dev/null
}

# start <VM> <bios|uefi>. Variables:
#   VM_BASE=<file>     the disk to start from (default: the test disk)
#   VM_LINK=off        start without a network cable
#   VM_NET=static      use the MAC address and the network of the VPS
#   VM_NET=time        no restriction in QEMU. The container around the VM
#                      has no network, but it answers DNS and NTP.
#   VM_DRIVE=<options> more options for the disk, for example a speed limit
start() {
    local name=$1 firmware=$2 container="$prefix-$1" link=on mac=52:54:00:12:34:56
    local network="user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:2222-:22,hostfwd=tcp:127.0.0.1:4443-:443"
    local machine=(-machine "pc,accel=kvm")
    case "$firmware" in
        bios) ;;
        uefi)
            machine=(-machine "q35,accel=kvm"
                -drive "if=pflash,format=raw,readonly=on,file=/usr/share/edk2/ovmf/OVMF_CODE.fd"
                -drive "if=pflash,format=raw,file=/work/vm/$name/vars.fd") ;;
        *) fail "the firmware is bios or uefi" ;;
    esac
    case "${VM_NET:-}" in
        static)
            # The gateway 159.195.20.1 does not exist, and nothing answers
            mac=4a:67:6a:8b:e7:ba
            network="user,id=net0,restrict=on,net=159.195.20.0/22,host=159.195.20.2,dns=159.195.20.3,dhcpstart=159.195.21.1"
            network+=",hostfwd=tcp:127.0.0.1:2222-159.195.20.131:22,hostfwd=tcp:127.0.0.1:4443-159.195.20.131:443" ;;
        time) network=${network/restrict=on,/} ;;
    esac
    [ "${VM_LINK:-on}" = on ] || link=off

    [ -e "$WORK/${VM_BASE:=base.qcow2}" ] || fail "no disk $VM_BASE, first use: run.sh build"
    podman container exists "$container" && fail "the VM $name exists already"
    mkdir -p "$WORK/vm/$name"
    rm -rf "${WORK:?}/vm/$name/"*
    cp -r --reflink=auto "$WORK/registry" "$WORK/vm/$name/registry"
    podman run -d --name "$container" --network none --security-opt label=disable \
        --device /dev/kvm --init --memory 6g --env "CONFIG=${registry_config/ROOT/vm/$name/registry}" \
        -v "$WORK:/work" "$runner" sleep infinity >/dev/null
    in_vm_container "$name" bash -euo pipefail -s -- "$name" "$VM_BASE" "$disk_size" "$link" \
        "$network" "$mac" "${VM_DRIVE:-}" "${machine[@]}" <<'SCRIPT'
name=$1 base=$2 size=$3 link=$4 network=$5 mac=$6 drive=$7
shift 7
cd "/work/vm/$name"
echo nameserver 127.0.0.1 >/etc/resolv.conf
echo "$CONFIG" >/tmp/registry.yml
nohup registry serve /tmp/registry.yml >registry.log 2>&1 &
cp /usr/share/edk2/ovmf/OVMF_VARS.fd vars.fd
qemu-img create -q -f qcow2 -b "/work/$base" -F qcow2 disk.qcow2 "$size"
qemu-system-x86_64 "$@" -name "$name" -cpu host -smp 2 -m 4096 -display none -vga std \
    -drive "file=disk.qcow2,if=virtio,format=qcow2,discard=unmap${drive:+,$drive}" \
    -netdev "$network" -device "virtio-net-pci,netdev=net0,mac=$mac,id=nic0" \
    -serial file:serial.log -monitor unix:/tmp/monitor,server=on,wait=off -S -daemonize
cp /work/keys/ssh /tmp/key
chmod 0600 /tmp/key
cat >/tmp/ssh.conf <<'CONF'
Host vm
    HostName 127.0.0.1
    Port 2222
    User admin
    IdentityFile /tmp/key
    IdentitiesOnly yes
    StrictHostKeyChecking no
    UserKnownHostsFile /tmp/known_hosts
    LogLevel ERROR
    ConnectTimeout 5
    ServerAliveInterval 5
    ServerAliveCountMax 3
CONF
# The tunnel shows the registry (5055) and the receiver of the telemetry
# (4319) of this container on 127.0.0.1 in the VM. So the system image needs
# no program for it, and the VM needs no way out.
nohup bash -c 'while true; do
    ssh -F /tmp/ssh.conf -N -o ExitOnForwardFailure=yes \
        -R 127.0.0.1:5055:127.0.0.1:5055 -R 127.0.0.1:4319:127.0.0.1:4319 vm
    sleep 1
done' >/dev/null 2>&1 &
SCRIPT
    monitor "$name" "set_link nic0 $link"
    monitor "$name" cont
    say "$name: the VM starts ($firmware, network ${VM_NET:-restricted}, link $link)"
}

# vm_ssh <VM> [command...]
vm_ssh() {
    local name=$1
    shift
    in_vm_container "$name" ssh -F /tmp/ssh.conf vm "$@"
}

stop() {
    podman rm -f -t 0 "$prefix-$1" >/dev/null 2>&1 || true
    rm -rf "${WORK:?}/vm/$1"
}

clean() {
    local container
    for container in $(podman ps -a --format '{{.Names}}' --filter "name=^$prefix-"); do
        podman rm -f -t 0 "$container" >/dev/null
    done
    podman images --format '{{.Repository}}:{{.Tag}}' \
        | grep -E "^localhost/$prefix(-runner)?:" | xargs -r podman rmi -f >/dev/null
    podman unshare rm -rf "$WORK"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    command=${1:-}
    shift || true
    case "$command" in
        build | build_* | install_disk | disk | start | stop | monitor | clean) "$command" "$@" ;;
        ssh) vm_ssh "$@" ;;
        *) sed -n '2,/^set /{/^set /d;s/^# \{0,1\}//;p}' "$0" >&2; exit 2 ;;
    esac
    exit
fi
