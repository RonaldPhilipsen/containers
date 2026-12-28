#!/usr/bin/env bash
# Test the vps-edge image in virtual machines, in BIOS and in UEFI mode at the
# same time. This does not run in CI. First use: run.sh build
#
#   test-vm.sh [bios|uefi|both] [part...]
#
# The parts are: first update offline static time telemetry. Each part starts with a
# new copy of the disk. KEEP=1 keeps the VM after a failure, and then
# "run.sh ssh <bios|uefi>-<part>" opens it.
# Many scripts below run in a container or a VM, not here, and some variables
# come from run.sh.
# shellcheck disable=SC1091,SC2016,SC2154
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/run.sh"

# In each part, $vm is the name of the VM and $firmware is bios or uefi.
vm=""
firmware=""
ok() { echo "[$(date +%T)] $vm: ok: $*"; }
note() { echo "[$(date +%T)] $vm: $*"; }

# root: run the script from stdin as root in the VM
root() { vm_ssh "$vm" "sudo bash -euo pipefail -s $*"; }

# check <description>: like root, but stop this part if the script fails
check() {
    local output
    if ! output=$(root 2>&1); then
        echo "$output" >&2
        fail "$vm: $1"
    fi
    ok "$1"
}

boot_id() { vm_ssh "$vm" cat /proc/sys/kernel/random/boot_id 2>/dev/null; }

# wait_boot <seconds> [old boot]: wait until SSH answers in another boot, and
# print the ID of that boot
wait_boot() {
    local id end=$((SECONDS + $1))
    while [ "$SECONDS" -lt "$end" ]; do
        if id=$(boot_id) && [ -n "$id" ] && [ "$id" != "${2:-}" ]; then
            echo "$id"
            return
        fi
        sleep 1
    done
    tail -c 3000 "$WORK/vm/$vm/serial.log" >&2
    fail "$vm: no answer from SSH in $1 seconds"
}

# wait_healthy <seconds>: greenboot accepted this boot
wait_healthy() {
    root "$1" <<'SCRIPT' || fail "$vm: greenboot did not accept the boot"
for ((i = 0; i < $1; i++)); do
    state=$(systemctl is-active greenboot-healthcheck.service) || true
    case "$state" in active) exit 0 ;; failed) break ;; esac
    sleep 1
done
systemctl status --no-pager greenboot-healthcheck.service towonel.service || true
exit 1
SCRIPT
}

# The tunnel to the registry comes up a moment after SSH
wait_registry() {
    root <<'SCRIPT' || fail "$vm: the VM cannot reach the registry"
for ((i = 0; i < 30; i++)); do
    ! curl -fs http://127.0.0.1:5055/v2/ >/dev/null || exit 0
    sleep 1
done
exit 1
SCRIPT
}

# digest_of <tag>: the digest that bootc uses. That is the one of the image for
# this platform, not the one of the index around it.
digest_of() { in_vm_container "$vm" skopeo inspect --tls-verify=false --format '{{.Digest}}' "docker://$ref:$1-amd64"; }

# publish <tag>: the tag stable becomes this image
publish() {
    in_vm_container "$vm" skopeo copy -q --preserve-digests --src-tls-verify=false \
        --dest-tls-verify=false "docker://$ref:$1" "docker://$ref:stable"
    note "the tag stable is now the image $1"
}

# image <booted|staged|rollback>: the digest, or null
image() { vm_ssh "$vm" sudo bootc status --format json | jq -r ".status.$1.image.imageDigest"; }

is_running() {
    [ "$(vm_ssh "$vm" cat /usr/share/vps-edge/vm-test)" = "$1" ] || fail "$vm: the running image is not $1"
}

# update: run vps-update as the timer does, but with its output here. A
# restart also ends the connection, so $status is only for a run without one.
update() {
    local result
    status=0
    result=$(root <<'SCRIPT' 2>&1
systemctl start bootc-fetch-apply-updates.service || true
sleep 1
systemctl show -P ExecMainStatus bootc-fetch-apply-updates.service
SCRIPT
) || true
    status=$(tail -n 1 <<<"$result")
    if ! [[ "$status" =~ ^[0-9]+$ ]]; then
        status=restart
        # Do not take the end of the old boot for the new one
        sleep 5
    fi
}
update_log() {
    vm_ssh "$vm" sudo journalctl --no-pager -o cat -n 40 -u bootc-fetch-apply-updates.service
}
# no_restart <boot ID>
no_restart() { [ "$(wait_boot 60)" = "$1" ] || fail "$vm: the server restarted"; }

metric() { vm_ssh "$vm" cat /var/lib/vps-edge/metrics/vps-update.prom | sed -n "s/^$1 //p"; }
success=vps_update_last_success_timestamp_seconds

# print_denials: the messages of SELinux, without one test of bootc. bootc
# writes an invalid label on purpose, to see if it can write any label.
print_denials="journalctl --no-pager -o cat | grep -E 'avc: +denied|SELINUX_ERR' \\
    | grep -vE 'denied  \\{ mac_admin \\} .* comm=\"chcon\"|invalid_bootcinstall_testlabel_t' || true"

# no_failures <description>: the state after each good boot
no_failures() {
    check "no failed units and no SELinux denials ($1)" <<SCRIPT
failed=\$(systemctl list-units --failed --plain --no-legend)
[ -z "\$failed" ] || { echo "\$failed"; exit 1; }
[ "\$(getenforce)" = Enforcing ]
# Without audit messages in the journal, the next check finds nothing
[ -n "\$(journalctl -b --no-pager -n 1 -o cat _TRANSPORT=audit)" ] || { echo "no audit messages"; exit 1; }
denials=\$($print_denials)
[ -z "\$denials" ] || { echo "\$denials"; exit 1; }
SCRIPT
}

part_first() {
    note "first boot without a network"
    VM_LINK=off start "$vm" "$firmware"
    # The normal boot check ends in a few seconds. A unit that waits for the
    # network has a limit of 60 to 90 seconds, so this shows its effect too.
    sleep 150
    monitor "$vm" "set_link nic0 on"
    boot=$(wait_boot 120)
    offline_boot "greenboot accepts a boot without a network, and Towonel has its image (checks 6 and 9)"
    vm_ssh "$vm" 'for unit in greenboot-healthcheck towonel prometheus-node-exporter; do echo "$unit $(systemctl show -P ActiveEnterTimestampMonotonic $unit.service)"; done'
    check "the disk grew to the full size" <<'SCRIPT'
[ "$(df --output=size -BG /sysroot | tail -n 1 | tr -dc 0-9)" -ge 63 ]
SCRIPT
    # The boot check takes up to 120 seconds, and by default systemd unmounts
    # /boot after 120 seconds, together with the units that need it.
    check "a unit that needs /boot can run for more than 120 seconds" <<'SCRIPT'
ls /boot >/dev/null
systemd-run -q --unit=vm-test-boot -p RequiresMountsFor=/boot sleep 300
sleep 150
[ "$(systemctl is-active vm-test-boot.service)" = active ]
systemctl stop vm-test-boot.service
SCRIPT
    no_failures "without a network"
    check "SELinux is enforcing, and only 22, 443 and 51820 are open (check 1)" <<'SCRIPT'
[ "$(getenforce)" = Enforcing ]
[ "$(systemctl is-active towonel.service)" = active ]
# 68 and 546 are the DHCP client, which the VPS itself does not use.
open=$(ss -ltnuH | awk '{print $1, $5}' | grep -vE ' (127\.|\[::1\])' | sed 's/ .*:/ /' | sort -u \
    | grep -vxE 'udp (68|546)')
echo "$open"
[ "$open" = $'tcp 22\ntcp 443\nudp 51820' ]
SCRIPT
    # Make the attempts as strong as possible: both users have a password and
    # a key in their own authorized_keys.
    root <<'SCRIPT'
printf 'admin:vm-test\nroot:vm-test\n' | chpasswd
SCRIPT
    in_vm_container "$vm" bash -c 'ssh-keygen -q -t ed25519 -N "" -f /tmp/other; cat /tmp/other.pub /tmp/key.pub 2>/dev/null || true; ssh-keygen -y -f /tmp/key' \
        | vm_ssh "$vm" sudo bash -c "'cat >/tmp/keys; install -d -m 700 /root/.ssh; install -d -m 700 -o admin -g admin /var/home/admin/.ssh; install -m 600 /tmp/keys /root/.ssh/authorized_keys; install -m 600 -o admin -g admin /tmp/keys /var/home/admin/.ssh/authorized_keys; restorecon -R /root/.ssh /var/home/admin/.ssh'"
    local attempt output
    for attempt in "admin password" "root password" "root key" "admin other"; do
        # shellcheck disable=SC2086 # two words: the user and the method
        output=$(in_vm_container "$vm" bash -s -- ${attempt} <<'SCRIPT' 2>&1
options=(-F none -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o IdentitiesOnly=yes)
case "$2" in
    password) sshpass -p vm-test ssh "${options[@]}" -o PubkeyAuthentication=no "$1@127.0.0.1" id ;;
    key) ssh "${options[@]}" -o BatchMode=yes -i /tmp/key "$1@127.0.0.1" id ;;
    other) ssh "${options[@]}" -o BatchMode=yes -i /tmp/other "$1@127.0.0.1" id ;;
esac
SCRIPT
) && fail "$vm: SSH accepts: $attempt"
        [[ "$output" == *"Permission denied (publickey)."* ]] \
            || fail "$vm: SSH does not refuse the login ($attempt): $output"
    done
    ok "SSH refuses a password, root, and a key in the home folder (check 2)"

    check "the collector does not start with an empty token, and that is not a failure" <<'SCRIPT'
[ ! -s /etc/vps-edge/otlp-token ]
systemctl is-enabled otelcol.service
[ "$(systemctl show -P ActiveState otelcol.service)" = inactive ]
[ "$(systemctl show -P ConditionResult otelcol.service)" = no ]
SCRIPT

    note "restart with a network"
    vm_ssh "$vm" sudo systemctl reboot || true
    boot=$(wait_boot 180 "$boot")
    wait_healthy 150
    no_failures "with a network"
    note "the timer and the numbers (checks 12 and 13):"
    root <<'SCRIPT'
TZ=Europe/Amsterdam systemctl list-timers --no-pager bootc-fetch-apply-updates.timer | head -n 2
systemd-analyze
for unit in towonel greenboot-healthcheck; do
    echo "$unit ready $(($(systemctl show -P ActiveEnterTimestampMonotonic $unit.service) / 1000)) ms after the start of the kernel"
done
df -h /sysroot | tail -n 1
sleep $((300 - $(cut -d. -f1 /proc/uptime)))
echo "memory after 5 minutes, without the collector:"
free -m
systemctl show -P MemoryCurrent towonel.service
SCRIPT
}

part_update() {
    start "$vm" "$firmware"
    boot=$(wait_boot 180)
    wait_healthy 150
    wait_registry

    for tag in unsigned wrongkey; do
        publish "$tag"
        update
        no_restart "$boot"
        [ "$status" = 1 ] || { update_log; fail "$vm: vps-update accepts the image $tag"; }
        update_log | grep -E 'signature was required|signature verification failed|rejected by policy' \
            || { update_log; fail "$vm: another error, not the signature"; }
        is_running v1
        [ "$(image staged)" = null ] || fail "$vm: the image $tag waits for a restart"
    done
    ok "vps-update refuses an image without a signature and with another key (check 3)"

    # The first night after the installation
    publish v1
    update
    no_restart "$boot"
    is_running v1
    [ "$status" = 0 ] && [ "$(metric $success)" -gt 0 ] || fail "$vm: vps-update fails for the installed image"
    ok "vps-update accepts the image of the installation"

    publish v2
    update
    # The network stays down until greenboot had time to accept the boot
    monitor "$vm" "set_link nic0 off"
    sleep 75
    monitor "$vm" "set_link nic0 on"
    boot=$(wait_boot 180 "$boot")
    offline_boot "a restart into the update without a network is healthy"
    has_towonel v1 v2
    ok "the storage has the old and the new Towonel image after an update"
    wait_healthy 150
    is_running v2
    check "the VM starts the new image, with its new Towonel image (check 4)" <<'SCRIPT'
[ "$(cat /usr/share/vps-edge/vm-test)" = v2 ]
digest=$(sed -n 's/^Image=.*@//p' /usr/share/containers/systemd/towonel.container)
podman --storage-opt additionalimagestore=/usr/lib/bootc/storage images --digests | grep -F "$digest"
[ "$(podman --storage-opt additionalimagestore=/usr/lib/bootc/storage inspect --format '{{.ImageDigest}}' towonel)" = "$digest" ]
# The storage of Podman itself is empty, so bootc made the download
[ -z "$(podman images --quiet)" ] || { podman images; echo "Podman had to download Towonel at the start"; exit 1; }
SCRIPT
    wait_registry
    update
    no_restart "$boot"
    [ "$status" = 0 ] || { update_log; fail "$vm: the next search fails"; }
    [ "$(metric $success)" -gt 0 ] || fail "$vm: there is no success time"
    ok "the next vps-update has nothing to do and writes the success time"

    publish v3
    vm_ssh "$vm" sudo bootc upgrade >/dev/null 2>&1
    [ "$(image staged)" = "$(digest_of v3)" ] || fail "$vm: the image v3 does not wait"
    vm_ssh "$vm" "echo $(digest_of v3) | sudo tee -a /var/lib/vps-update/rejected" >/dev/null
    update
    no_restart "$boot"
    update_log
    [ "$status" = 0 ] || fail "$vm: vps-update fails with a bad waiting image"
    [ "$(image staged)" = null ] || fail "$vm: the bad image still waits"
    [ "$(metric vps_update_rejected)" = 1 ] || fail "$vm: vps_update_rejected is not 1"
    vm_ssh "$vm" sudo systemctl reboot || true
    boot=$(wait_boot 180 "$boot")
    wait_healthy 150
    is_running v2
    ok "a bad image that waits is removed, and a restart keeps the old one (check 8)"

    wait_registry
    publish v4
    local time
    time=$(metric $success)
    root <<'SCRIPT'
mkdir -p /etc/systemd/system/ostree-finalize-staged.service.d
printf '[Service]\nExecStop=\nExecStop=/usr/bin/false\n' >/etc/systemd/system/ostree-finalize-staged.service.d/vm-test.conf
systemctl daemon-reload
SCRIPT
    update
    boot=$(wait_boot 180 "$boot")
    wait_healthy 150
    is_running v2
    wait_registry
    # Attention: this first restart gives a new success time for v2, because
    # v2 is the image of the last attempt.
    time=$(metric $success)
    sleep 2
    update
    no_restart "$boot"
    update_log | tail -n 5
    [ "$status" = 1 ] || fail "$vm: the second vps-update does not fail"
    [ "$(metric $success)" = "$time" ] || fail "$vm: the success time is new"
    is_running v2
    root <<'SCRIPT'
rm -r /etc/systemd/system/ostree-finalize-staged.service.d
systemctl daemon-reload
SCRIPT
    publish v5
    update
    boot=$(wait_boot 180 "$boot")
    wait_healthy 150
    is_running v5
    ok "a restart that does not install the image happens one time, and a newer image is tried (check 7)"

    wait_registry
    publish broken
    watch_service
    update
    note "waiting for the rollback"
    sleep 60
    local end=$((SECONDS + 1500)) now
    while :; do
        now=$(image booted 2>/dev/null) || now=""
        [ "$now" != "$(digest_of v5)" ] || break
        [ "$SECONDS" -lt "$end" ] || fail "$vm: no rollback in 25 minutes"
        sleep 5
    done
    boot=$(wait_boot 60)
    wait_healthy 150
    is_running v5
    sleep 5
    note "times when port 443 answered (up) or not (down):"
    in_vm_container "$vm" cat /tmp/service.log
    vm_ssh "$vm" sudo journalctl --list-boots --no-pager | tail -n 6
    grep -Fxq "$(digest_of broken)" <<<"$(vm_ssh "$vm" cat /var/lib/vps-update/rejected)" \
        || fail "$vm: the bad image is not in the list"
    ok "greenboot goes back from a broken image (check 5)"
    wait_registry
    update
    no_restart "$boot"
    update_log | tail -n 4
    [ "$status" = 0 ] && is_running v5 && [ "$(image staged)" = null ] || fail "$vm: vps-update after the rollback"
    [ "$(metric vps_update_rejected)" = 1 ] || fail "$vm: vps_update_rejected is not 1"
    ok "the next vps-update does not install the broken image again (check 5)"
    publish v6
    update
    boot=$(wait_boot 180 "$boot")
    wait_healthy 150
    is_running v6
    ok "a newer image is installed after a rollback"
    no_failures "after all updates"
    check "no boot had to download Towonel" <<'SCRIPT'
[ -z "$(podman images --quiet)" ] || { podman images; exit 1; }
SCRIPT
}

# offline_boot <description>: this boot was healthy before the network came up,
# and it did not try to download Towonel
offline_boot() {
    check "$1" <<'SCRIPT'
up=$(journalctl -b -o short-monotonic --no-pager -u NetworkManager | sed -n 's/^\[ *\([0-9]*\)\..*dhcp4 (.*): state changed new lease.*/\1/p' | head -n 1)
ready=$(systemctl show -P ActiveEnterTimestampMonotonic greenboot-healthcheck.service)
towonel=$(systemctl show -P ActiveEnterTimestampMonotonic towonel.service)
echo "network after ${up:?} s, greenboot after $((ready / 1000000)) s, towonel after $((towonel / 1000000)) s"
[ "$ready" -gt 0 ] && [ "$towonel" -gt 0 ]
[ "$((ready / 1000000))" -lt "$up" ]
[ "$(systemctl is-active towonel.service)" = active ]
[ "$(systemctl show -P NRestarts towonel.service)" = 0 ]
if journalctl -b --no-pager -o cat -u towonel.service | grep -F 'Trying to pull'; then exit 1; fi
[ "$(grub2-editenv list)" = boot_success=1 ]
SCRIPT
}

# has_towonel <image...>: the storage of bootc has the Towonel image of each of
# these system images
has_towonel() {
    local tag digest
    for tag; do
        digest=$(in_vm_container "$vm" bash -euo pipefail -c '
            skopeo inspect --tls-verify=false --config "docker://$1" >/dev/null
            case "$2" in v2 | broken) tag=2 ;; *) tag=1 ;; esac
            skopeo inspect --tls-verify=false --format "{{.Digest}}" "docker://127.0.0.1:5055/$3:$tag"' - "$ref:$tag" "$tag" "$towonel")
        vm_ssh "$vm" sudo podman --storage-opt additionalimagestore=/usr/lib/bootc/storage images --digests \
            | grep -Fq "$digest" || fail "$vm: the storage of bootc lost the Towonel image of $tag"
    done
}

# watch_service: write a line each time that port 443 starts or stops to answer
watch_service() {
    podman exec -d "$prefix-$vm" bash -c '
        old=""
        while sleep 0.5; do
            # Without a certificate, Caddy answers with a TLS alert
            if timeout 3 openssl s_client -connect 127.0.0.1:4443 -servername hub.rphilipsen.nl \
                </dev/null 2>&1 | grep -qi "alert"; then new=up; else new=down; fi
            [ "$new" = "$old" ] || echo "$(date +%T) $new" >>/tmp/service.log
            old=$new
        done'
}

# A new image is bad and the network is down, also during the rollback.
part_offline() {
    start "$vm" "$firmware"
    boot=$(wait_boot 180)
    wait_healthy 150
    wait_registry
    publish broken
    update
    monitor "$vm" "set_link nic0 off"
    note "waiting for the rollback without a network"
    # The kernel writes the path of its system to the serial console: first the
    # old system, then the bad one a few times, then the old one with a new path.
    local end=$((SECONDS + 1500))
    until [ "$(sed -n 's/.*Kernel command line: .*ostree=\([^ ]*\).*/\1/p' "$WORK/vm/$vm/serial.log" | tr -d '\r' | uniq | wc -l)" = 3 ]; do
        [ "$SECONDS" -lt "$end" ] || fail "$vm: no rollback in 25 minutes"
        sleep 5
    done
    sleep 60
    monitor "$vm" "set_link nic0 on"
    boot=$(wait_boot 180 "$boot")
    is_running v1
    offline_boot "the old image finds its Towonel image after a rollback without a network"
}

# The second round of the test adds this part: the data of the collector
# arrives at a local receiver.
part_telemetry() {
    note "not tested yet: the data of otelcol.service (check 10)"
}

part_static() {
    VM_NET=static start "$vm" "$firmware"
    boot=$(wait_boot 180)
    wait_healthy 150
    check "the MAC address of the VPS gives the static network" <<'SCRIPT'
[ "$(nmcli -g GENERAL.CONNECTION device show "$(ls /sys/class/net | grep -v lo)")" = vps-edge ]
device=$(nmcli -g GENERAL.DEVICES connection show --active vps-edge)
ip addr show "$device"; ip route; ip -6 route; resolvectl status "$device"
nmcli connection show vps-edge | grep -E '^ipv[46]\.(method|dns:)'
ip -4 -o addr show "$device" | grep -F ' 159.195.20.131/22 ' | grep -vw dynamic
ip -6 -o addr show "$device" scope global | grep -F ' 2a0a:4cc0:c1:3c1d:4867:6aff:fe8b:e7ba/64 '
[ "$(ip -o addr show "$device" scope global | wc -l)" = 2 ]
[ "$(ip -4 route show default)" = "default via 159.195.20.1 dev $device proto static metric 100 " ]
[ "$(ip -6 route show default | wc -l)" = 1 ]
ip -6 route show default | grep "^default via fe80::1 dev $device proto static "
[ "$(resolvectl dns "$device" | sed 's/^[^:]*: //')" = "9.9.9.9 149.112.112.112 2620:fe::fe 2620:fe::9" ]
[ "$(stat -c '%U %a' /etc/NetworkManager/system-connections/vps-edge.nmconnection)" = 'root 600' ]
open=$(ss -ltnuH | awk '{print $1, $5}' | grep -vE ' (127\.|\[::1\])' | sed 's/ .*:/ /' | sort -u)
echo "$open"
[ "$open" = $'tcp 22\ntcp 443\nudp 51820' ]
SCRIPT
    check "a gateway that does not answer does not delay the boot" <<'SCRIPT'
if ping -c 1 -W 2 159.195.20.1; then exit 1; fi
ready=$(($(systemctl show -P ActiveEnterTimestampMonotonic greenboot-healthcheck.service) / 1000000))
echo "greenboot after $ready seconds"
[ "$ready" -lt 60 ]
SCRIPT
    vm_ssh "$vm" 'systemd-analyze; systemd-analyze blame --no-pager | grep -E "wait-online|greenboot"'
    no_failures "static network"
}

part_time() {
    VM_NET="time" start "$vm" "$firmware"
    # All names have the address of this container, which has a clock.
    in_vm_container "$vm" bash -c '
        printf "local stratum 5\nallow all\ncmdport 0\n" >/tmp/chrony.conf
        chronyd -x -f /tmp/chrony.conf
        dnsmasq --no-resolv --no-hosts --address=/#/10.0.2.2 --listen-address=127.0.0.1 --bind-interfaces'
    boot=$(wait_boot 180)
    root <<'SCRIPT' || fail "$vm: the clock does not synchronize"
for ((i = 0; i < 60; i++)); do
    if chronyc -n tracking | grep -q 'Leap status *: Normal'; then break; fi
    sleep 1
done
chronyc -n tracking | sed -n '1p;$p'
chronyc -n sources
chronyc -n ntpdata | grep -E '^Remote (address|port)'
[ "$(chronyc -n ntpdata | sed -n 's/^Remote port *: //p' | sort -u)" = 123 ]
# Any other port to the outside would need another rule in the firewall
grep -vE '^(#|$)' /etc/chrony.conf
chronyc -n tracking | grep -q 'Leap status *: Normal'
SCRIPT
    ok "the clock synchronizes with UDP port 123 (check 12)"
}

run_firmware() {
    local part result=0
    firmware=$1
    shift
    for part; do
        # "set -e" does not work in a condition, so use a new shell
        bash "${BASH_SOURCE[0]}" --part "$firmware" "$part" || result=1
    done
    return "$result"
}

if [ "${1:-}" = --part ]; then
    firmware=$2
    vm=$firmware-$3
    stop "$vm"
    code=0
    trap 'code=$?; if [ "$code" != 0 ]; then echo "[$(date +%T)] $vm: FAILED" >&2; fi
        if [ "$code" = 0 ] || [ -z "${KEEP:-}" ]; then stop "$vm"; fi' EXIT
    "part_$3"
    ok "part $3 passed"
    exit 0
fi

mode=both
case "${1:-}" in bios | uefi | both) mode=$1; shift ;; esac
parts=("$@")
[ "$#" -gt 0 ] || parts=(first update offline static time telemetry)
[ "$mode" != both ] || mode="bios uefi"
jobs=()
for firmware in $mode; do
    run_firmware "$firmware" "${parts[@]}" &
    jobs+=("$!")
done
result=0
for job in "${jobs[@]}"; do wait "$job" || result=1; done
[ "$result" = 0 ] || fail "the VM test failed"
echo "vps-edge VM test passed"
