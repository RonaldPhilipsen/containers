#!/usr/bin/env bash
# Test in virtual machines that the server goes back to the old image by
# itself if a new image does not start. This does not run in CI.
#
#   test-boot-failure.sh build                        add the images of this
#                                                     test. First use: run.sh build
#   test-boot-failure.sh [bios|uefi|both] [case...]   run the cases, one after
#                                                     the other in one VM
#
# KEEP=1 keeps the VM after a failure. Then use: run.sh ssh <bios|uefi>-boot
# VPS_EDGE_VM_PREFIX and VPS_EDGE_VM_DIR give other names to the containers,
# the images and the folder, so that two tests can run at the same time.
# Many scripts below run in a container or a VM, not here, and some variables
# come from run.sh.
# shellcheck disable=SC1091,SC2016,SC2034,SC2154
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/run.sh"

# The bad images, see build_bad_images. All but the last one do not start. The
# image "check" is only for power_cut_new, because vps-update never installs an
# image again whose boot check failed.
bad_images=(init initramfs disk mount emergency nossh)
cases=(one_image "${bad_images[@]}" allow_again old_image_fails power_cut_new power_cut_old
    no_restart person_restarts systemd_crash good finalize)

# add_to_initramfs <file> <text>: print the lines of a Dockerfile. The kernel
# accepts a second archive after the first one, and its files win.
add_to_initramfs() {
    cat <<DOCKERFILE
RUN mkdir -p "/tmp/add/$(dirname "$1")" && cd /tmp/add && echo '$2' >'$1' \\
    && truncate -s %4 /usr/lib/modules/*/initramfs.img \\
    && find . | cpio -o -H newc >>"\$(echo /usr/lib/modules/*/initramfs.img)" \\
    && rm -r /tmp/add
DOCKERFILE
}

build_bad_images() {
    # The kernel stops, because its first program ends: "Attempted to kill init"
    test_image init <<'DOCKERFILE'
RUN printf '#!/bin/sh\nexit 1\n' >/usr/lib/systemd/systemd
DOCKERFILE
    # The kernel stops, because half an initramfs has no root: "Unable to mount
    # root fs"
    test_image initramfs <<'DOCKERFILE'
RUN truncate -s 50M /usr/lib/modules/*/initramfs.img
DOCKERFILE
    # The initramfs cannot find the disk, because no rule makes its name in
    # /dev/disk/by-uuid
    add_to_initramfs usr/lib/udev/rules.d/60-persistent-storage.rules '# empty' | test_image disk
    # The initramfs cannot mount the disk, because the driver of XFS is missing
    add_to_initramfs etc/modprobe.d/vm-test.conf 'install xfs /bin/false' | test_image mount
    # A mount that every start needs fails, so systemd starts emergency.target
    test_image emergency <<'DOCKERFILE'
RUN printf '[Unit]\nBefore=local-fs.target\n[Mount]\nWhat=none\nWhere=/var/vm-test\nType=vm-test\n[Install]\nRequiredBy=local-fs.target\n' \
        >/usr/lib/systemd/system/var-vm\\x2dtest.mount \
    && systemctl enable 'var-vm\x2dtest.mount'
DOCKERFILE
    # This image starts, but nobody can log in, so its boot check fails
    test_image nossh <<'DOCKERFILE'
RUN systemctl disable sshd.service
DOCKERFILE
    # This image starts, but its boot check fails without a wait
    test_image check <<'DOCKERFILE'
RUN printf '#!/bin/bash\nexit 1\n' >/usr/lib/greenboot/check/required.d/00-vm-test.sh
DOCKERFILE

    say "adding the images to the registry"
    in_runner --env "CONFIG=${registry_config/ROOT/registry}" -- bash -euo pipefail -c '
        echo "$CONFIG" >/tmp/registry.yml
        registry serve /tmp/registry.yml >/dev/null 2>&1 &
        until curl -fs http://127.0.0.1:5055/v2/ >/dev/null; do sleep 0.2; done
        export COSIGN_PASSWORD=
        for tag; do
            skopeo copy -q --preserve-digests --dest-tls-verify=false \
                "oci:/work/oci:$tag" "docker://127.0.0.1:5055/vps-edge:$tag-amd64"
            digest=$(bash /vm/index.sh "$tag")
            cosign sign --yes --key /work/keys/good.key --recursive --new-bundle-format=false \
                --use-signing-config=false --tlog-upload=false --allow-insecure-registry \
                "127.0.0.1:5055/vps-edge@$digest" >/dev/null 2>/tmp/log || { cat /tmp/log; exit 1; }
        done' - "${bad_images[@]}" check
}

# In each case, $vm is the name of the VM, and $boot the ID of its last boot.
vm=""
boot=""
ok() { echo "[$(date +%T)] $vm: ok: $*"; }
note() { echo "[$(date +%T)] $vm: $*"; }

# root: run the script from stdin as root in the VM
root() { vm_ssh "$vm" "sudo bash -euo pipefail -s $*"; }

# wait_boot <seconds>: wait until SSH answers in another boot
wait_boot() {
    local id end=$((SECONDS + $1))
    while [ "$SECONDS" -lt "$end" ]; do
        if id=$(vm_ssh "$vm" cat /proc/sys/kernel/random/boot_id 2>/dev/null) \
            && [ -n "$id" ] && [ "$id" != "$boot" ]; then
            boot=$id
            return
        fi
        sleep 1
    done
    echo "the last lines of the console:" >&2
    tail -c 2500 "$serial" >&2
    fail "$vm: no answer from SSH in $1 seconds"
}

# healthy <image>: this image runs, greenboot accepted this boot, and nothing in
# the variables of GRUB can start another image later.
healthy() {
    root "$1" <<'SCRIPT' || fail "$vm: the image $1 does not run without problems"
for ((i = 0; i < 150; i++)); do
    state=$(systemctl is-active greenboot-healthcheck.service) || true
    case "$state" in active) break ;; failed) systemctl status --no-pager greenboot-healthcheck.service; exit 1 ;; esac
    sleep 1
done
[ "$state" = active ] || { echo "greenboot is $state after 150 seconds"; exit 1; }
[ "$(cat /usr/share/vps-edge/vm-test)" = "$1" ] || { cat /usr/share/vps-edge/vm-test; exit 1; }
[ "$(systemctl is-active towonel.service)" = active ]
[ "$(grub2-editenv list)" = boot_success=1 ] || { grub2-editenv list; exit 1; }
failed=$(systemctl list-units --failed --plain --no-legend)
[ -z "$failed" ] || { echo "$failed"; exit 1; }
# bootc writes a wrong label on purpose, to see if it can write any label
denials=$(journalctl -b --no-pager -o cat | grep -E 'avc: +denied' \
    | grep -vE 'denied  \{ mac_admin \} .* comm="chcon"') || true
[ -z "$denials" ] || { echo "$denials"; exit 1; }
for ((i = 0; i < 30; i++)); do
    ! curl -fs http://127.0.0.1:5055/v2/ >/dev/null || exit 0
    sleep 1
done
echo "the VM cannot reach the registry"
exit 1
SCRIPT
}

digest_of() { in_vm_container "$vm" skopeo inspect --tls-verify=false --format '{{.Digest}}' "docker://$ref:$1-amd64"; }

# update_to <tag>: the tag stable becomes this image, and vps-update runs. A
# restart also ends the connection.
update_to() {
    in_vm_container "$vm" skopeo copy -q --preserve-digests --src-tls-verify=false \
        --dest-tls-verify=false "docker://$ref:$1" "docker://$ref:stable"
    note "update to the image $1"
    root <<'SCRIPT' >/dev/null 2>&1 || true
systemctl start bootc-fetch-apply-updates.service
SCRIPT
}

# starts <line of the console>: how often the kernel started after that line,
# for each path of a system
starts() {
    tail -n +"$1" "$serial" | tr -d '\r' \
        | sed -n 's/.*Kernel command line: .*ostree=\([^ ]*\).*/\1/p' | uniq -c
}
# three_starts <line>: 3 starts of the new image and 1 of the old one. Both can
# have the same path, so count all.
three_starts() { [ "$(starts "$1" | awk '{ sum += $1 } END { print sum }')" = 4 ]; }
console_line() { wc -l <"$serial"; }

# watch_service: write the time each time that port 443 starts or stops to
# answer. Without a certificate, Caddy answers with a TLS alert.
watch_service() {
    podman exec -d "$prefix-$vm" bash -c '
        old=""
        while sleep 0.5; do
            if timeout 3 openssl s_client -connect 127.0.0.1:4443 -servername hub.rphilipsen.nl \
                </dev/null 2>&1 | grep -qi alert; then new=up; else new=down; fi
            [ "$new" = "$old" ] || echo "$(date +%s) $new" >>/tmp/service.log
            old=$new
        done' >/dev/null
}
# time_down: the seconds without service at the last stop
time_down() {
    in_vm_container "$vm" awk '$2 == "down" { down = $1 } $2 == "up" { up = $1 } END { print up - down }' /tmp/service.log
}

# set_grubenv <variable=value...>: as after some boots that failed
set_grubenv() {
    root "$@" <<'SCRIPT'
stat /boot/grub2/grubenv >/dev/null
unshare --mount --propagation slave bash -euc 'mount -o remount,rw /boot; grub2-editenv - set "$@"' - "$@"
SCRIPT
}
restart() { vm_ssh "$vm" sudo systemctl reboot || true; }
hard_reset() { monitor "$vm" system_reset; }

# A server with one image, whose boot check failed until the counter ended. GRUB
# then uses its second entry. This must not be the firmware settings.
case_one_image() {
    set_grubenv boot_counter=0 boot_success=0
    restart
    wait_boot 180
    healthy v1
    ok "a server with only one image starts it again, also if the counter ended"
}

# bad_image <tag>
bad_image() {
    local line
    line=$(console_line)
    update_to "$1"
    wait_boot 1200
    healthy v1
    sleep 2
    ok "the server went back from the image $1 by itself, after $(time_down) seconds without service"
    note "starts of the kernel for each system:"
    starts "$line"
    three_starts "$line" || fail "$vm: not 3 starts of the image $1"

    # vps-update must not install it again
    root "$(digest_of "$1")" <<'SCRIPT' || fail "$vm: vps-update does not refuse the image $1"
systemctl start bootc-fetch-apply-updates.service
journalctl -b --no-pager -o cat -u bootc-fetch-apply-updates.service \
    | grep -F "vps-update: image $1 failed on this server before, so it is not installed"
grep -Fx 'vps_update_rejected 1' /var/lib/vps-edge/metrics/vps-update.prom
[ "$(bootc status --format json | jq -r .status.staged)" = null ]
[ "$(grub2-editenv list)" = boot_success=1 ]
SCRIPT
    ok "vps-update refuses the image $1"
    [ "$1" != nossh ] || root <<'SCRIPT' || fail "$vm: the journal does not say why the boot check failed"
journalctl --no-pager -o cat -u greenboot-healthcheck.service | grep -F 'The server is not ready after' \
    | grep -F 'sshd.service is inactive, port 22 on 127.0.0.1 is closed'
SCRIPT
}

# The commands of README.md that allow an image again. The image is still bad, so
# the server tries it again and goes back again.
case_allow_again() {
    local digest line
    bad_image mount
    digest=$(digest_of mount)
    line=$(console_line)
    root "$digest" <<'SCRIPT' || true
# An image that never started is not in the first list, which possibly does not exist
sed -i "/$1/d" /var/lib/vps-update/rejected /var/lib/vps-update/attempted || true
rpm-ostree cleanup --rollback
systemctl start bootc-fetch-apply-updates.service
SCRIPT
    wait_boot 600
    healthy v1
    three_starts "$line" || fail "$vm: vps-update did not try the image again"
    ok "vps-update tries an image again that a person allowed"
}

# The old image is the first entry again, but its boot check failed until the
# counter ended. GRUB then tries the bad image, which is the second entry. The
# server must not stay there.
case_old_image_fails() {
    bad_image init
    local line
    line=$(console_line)
    set_grubenv boot_counter=0 boot_success=0
    restart
    wait_boot 300
    healthy v1
    starts "$line"
    ok "GRUB does not start the bad image for ever if the old one failed too"
}

# replace_bootc <unit>: this unit uses the script from stdin and not bootc. The
# files are in /etc and /var, so each image uses them.
replace_bootc() {
    vm_ssh "$vm" 'cat >/tmp/bootc'
    root "$1" <<'SCRIPT'
mkdir -p /var/lib/vm-test "/etc/systemd/system/$1.d"
install -m 0755 /tmp/bootc /var/lib/vm-test/bootc
chcon --reference=/usr/bin/true /var/lib/vm-test/bootc
printf '[Service]\nEnvironment=PATH=/var/lib/vm-test:/usr/bin:/usr/sbin\n' >"/etc/systemd/system/$1.d/vm-test.conf"
systemctl daemon-reload
SCRIPT
}
restore_bootc() {
    root "$1" <<'SCRIPT'
rm -r /var/lib/vm-test "/etc/systemd/system/$1.d/vm-test.conf"
systemctl daemon-reload
SCRIPT
}

# power_cut <image>: greenboot goes back from this image, and the power fails
# between "bootc rollback" and the next step of greenboot. After that, the old
# image must be the first one, also for the restarts that follow.
power_cut() {
    local line
    replace_bootc greenboot-healthcheck.service <<'SCRIPT'
#!/bin/bash
/usr/bin/bootc "$@" || exit
if [ "$1" = rollback ] && [ ! -e /var/lib/vm-test/power-cut ]; then
    touch /var/lib/vm-test/power-cut
    sync /var/lib/vm-test/power-cut /var/lib/vm-test
    echo b >/proc/sysrq-trigger
    sleep 60
fi
SCRIPT
    update_to "$1"
    # SSH can also answer in the bad image, and before the power fails
    until wait_boot 600 && vm_ssh "$vm" 'cat /usr/share/vps-edge/vm-test; ls /var/lib/vm-test' 2>/dev/null \
        | tr '\n' ' ' | grep -Fx 'v1 bootc power-cut ' >/dev/null; do :; done
    healthy v1
    root <<'SCRIPT' || fail "$vm: the bad image is the first one after the power failure"
journalctl --no-pager -o cat -u greenboot-healthcheck.service --since -10min | grep vps-check-install: || true
[ "$(bootc status --format json | jq .status.rollbackQueued)" = false ] || { echo "the next restart starts the bad image"; exit 1; }
SCRIPT
    restore_bootc greenboot-healthcheck.service
    line=$(console_line)
    restart
    wait_boot 180
    healthy v1
    [ "$(starts "$line" | awk '{ sum += $1 } END { print sum }')" = 1 ] \
        || fail "$vm: the restart did not start the old image directly"
    ok "a power failure during the rollback from the image $1 does not bring it back"
}
# The old image does the rollback, because the new one does not start
case_power_cut_old() { power_cut init; }
# The new image does the rollback, because its boot check fails
case_power_cut_new() { power_cut check; }

# A step after the download fails. Then no image waits for a restart. The next
# night does the same update again.
case_no_restart() {
    root <<'SCRIPT'
mkdir /var/lib/vps-edge/metrics/vps-update.prom.new
SCRIPT
    update_to mount
    root <<'SCRIPT' || fail "$vm: an update that failed leaves something"
rmdir /var/lib/vps-edge/metrics/vps-update.prom.new
systemctl show -P Result bootc-fetch-apply-updates.service | grep -Fx exit-code
journalctl -b --no-pager -o cat -u bootc-fetch-apply-updates.service | grep -F 'vps-update: downloading image'
bootc status --format json | jq -c .status.staged
grub2-editenv list
[ "$(bootc status --format json | jq -r .status.staged)" = null ]
[ "$(grub2-editenv list)" = boot_success=1 ]
systemctl reset-failed bootc-fetch-apply-updates.service
SCRIPT
    ok "an update that fails after the download leaves no image and no counter"
    bad_image mount
}

# A person restarts the server directly after the download of a bad image,
# before vps-update restarts it.
case_person_restarts() {
    replace_bootc bootc-fetch-apply-updates.service <<'SCRIPT'
#!/bin/bash
/usr/bin/bootc "$@" || exit
if [ "$*" = upgrade ]; then touch /run/vm-test-downloaded; sleep 300; fi
SCRIPT
    local job line
    line=$(console_line)
    update_to initramfs &
    job=$!
    root <<'SCRIPT' || fail "$vm: no image waits for a restart"
for ((i = 0; i < 300; i++)); do [ ! -e /run/vm-test-downloaded ] || break; sleep 1; done
[ "$(bootc status --format json | jq -r .status.staged)" != null ]
SCRIPT
    restart
    wait_boot 300
    wait "$job"
    healthy v1
    note "starts of the kernel for each system:"
    starts "$line"
    restore_bootc bootc-fetch-apply-updates.service
    ok "the server comes back if a person restarts it during an update to a bad image"
}

case_systemd_crash() {
    root <<'SCRIPT' >/dev/null 2>&1 || true
kill -SEGV 1
SCRIPT
    wait_boot 180
    healthy v1
    ok "a crash of systemd restarts the server"
}

# resets <n>: the power fails n times while the kernel starts
resets() {
    local i before
    for ((i = 0; i < $1; i++)); do
        before=$(grep -c 'Kernel command line' "$serial")
        hard_reset
        until [ "$(grep -c 'Kernel command line' "$serial")" -gt "$before" ]; do sleep 0.2; done
    done
}

case_good() {
    update_to v2
    wait_boot 180
    healthy v2
    ok "a good update removes the counter"
    hard_reset
    wait_boot 180
    healthy v2
    resets 6
    wait_boot 180
    healthy v2
    ok "power failures after a good update do not start the old image"
}

# ostree cannot install the new image during the shutdown. The old image starts
# with the counter of the new one. This needs the older image of the case good.
case_finalize() {
    local folder=/etc/systemd/system/ostree-finalize-staged.service.d
    root "$folder" <<'SCRIPT'
[ "$(cat /usr/share/vps-edge/vm-test)" = v2 ]
mkdir -p "$1"
printf '[Service]\nExecStop=\nExecStop=/usr/bin/false\n' >"$1/vm-test.conf"
systemctl daemon-reload
SCRIPT
    update_to v3
    wait_boot 180
    healthy v2
    root "$folder" <<'SCRIPT'
rm -r "$1"
systemctl daemon-reload
bootc status --format json | jq -c '[(.status.booted, .status.rollback).image.imageDigest, .status.rollbackQueued]'
SCRIPT
    restart
    wait_boot 180
    healthy v2
    ok "an update that ostree cannot install changes nothing, also after the next restart"
}

run_cases() {
    local firmware=$1 name
    shift
    vm=$firmware-boot
    serial=$WORK/vm/$vm/serial.log
    stop "$vm"
    trap 'code=$?; [ "$code" = 0 ] || echo "[$(date +%T)] $vm: FAILED" >&2
        if [ "$code" = 0 ] || [ -z "${KEEP:-}" ]; then stop "$vm"; fi' EXIT
    start "$vm" "$firmware"
    wait_boot 180
    healthy v1
    watch_service
    for name; do
        case " ${bad_images[*]} " in
            *" $name "*) bad_image "$name" ;;
            *) "case_$name" ;;
        esac
    done
    ok "all cases passed: $*"
}

case "${1:-}" in
    build) build_bad_images; exit ;;
    --firmware) shift; run_cases "$@"; exit ;;
    bios | uefi) firmwares=("$1"); shift ;;
    both) firmwares=(bios uefi); shift ;;
    *) firmwares=(bios uefi) ;;
esac
[ "$#" = 0 ] || cases=("$@")
jobs=()
for firmware in "${firmwares[@]}"; do
    # "set -e" does not work in a condition, so use a new shell
    bash "${BASH_SOURCE[0]}" --firmware "$firmware" "${cases[@]}" &
    jobs+=("$!")
done
result=0
for job in "${jobs[@]}"; do wait "$job" || result=1; done
[ "$result" = 0 ] || fail "the test of boot failures failed"
echo "vps-edge test of boot failures passed"
