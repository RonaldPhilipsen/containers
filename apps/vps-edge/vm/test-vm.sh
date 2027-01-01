#!/usr/bin/env bash
# Test the vps-edge image in virtual machines, in BIOS and in UEFI mode at the
# same time. This does not run in CI. First use: run.sh build
#
#   test-vm.sh [bios|uefi|both] [part...]
#
# The parts are: first update offline static tunnel time telemetry. Each part
# starts with a new copy of the disk. KEEP=1 keeps the VM after a failure, and then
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
root() { vm_ssh "$vm" "sudo bash -euo pipefail -s"; }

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

# wait_healthy <seconds>: greenboot accepted this boot. Early in a slow boot, a
# login can still fail, so that is not an error.
wait_healthy() {
    local state end=$((SECONDS + $1))
    while [ "$SECONDS" -lt "$end" ]; do
        state=$(vm_ssh "$vm" systemctl is-active greenboot-healthcheck.service 2>/dev/null) || true
        case "$state" in active) return ;; failed) break ;; esac
        sleep 1
    done
    vm_ssh "$vm" systemctl status --no-pager greenboot-healthcheck.service towonel.service >&2 || true
    fail "$vm: greenboot did not accept the boot"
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
# update_log: the lines of the last run of vps-update, and not of earlier runs
update_log() {
    root <<'SCRIPT'
id=$(systemctl show -P InvocationID bootc-fetch-apply-updates.service)
journalctl --no-pager -o cat -n 40 -u bootc-fetch-apply-updates.service "_SYSTEMD_INVOCATION_ID=${id:?}"
SCRIPT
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

# login <port in the VM> <"user method">: log in without the configuration of
# the test, and print the name of the user
login() {
    # shellcheck disable=SC2086 # two words: the user and the method
    in_vm_container "$vm" bash -s -- "$1" $2 <<'SCRIPT'
options=(-F none -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o IdentitiesOnly=yes)
# sshd in the VM does not forward this port, so bash in the VM connects to it
[ "$1" = 22 ] || options+=(-o "ProxyCommand=ssh -F /tmp/ssh.conf vm 'exec 3<>/dev/tcp/127.0.0.1/$1; cat <&3 & cat >&3'")
case "$3" in
    password) sshpass -p vm-test ssh "${options[@]}" -o PubkeyAuthentication=no "$2@127.0.0.1" id -un ;;
    key) ssh "${options[@]}" -o BatchMode=yes -i /tmp/key "$2@127.0.0.1" id -un ;;
    other) ssh "${options[@]}" -o BatchMode=yes -i /tmp/other "$2@127.0.0.1" id -un ;;
esac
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
    check "SELinux is enforcing, and only 22, 443, 51820 and 51821 are open (check 1)" <<'SCRIPT'
[ "$(getenforce)" = Enforcing ]
[ "$(systemctl is-active towonel.service)" = active ]
# 68 and 546 are the DHCP client, which the VPS itself does not use.
open=$(ss -ltnuH | awk '{print $1, $5}' | grep -vE ' (127\.|\[::1\])' | sed 's/ .*:/ /' | sort -u \
    | grep -vxE 'udp (68|546)')
echo "$open"
[ "$open" = $'tcp 22\ntcp 443\nudp 51820\nudp 51821' ]
SCRIPT
    # Make the attempts as strong as possible: both users have a password and
    # a key in their own authorized_keys.
    local keys attempt output
    keys=$(in_vm_container "$vm" bash -euo pipefail -c '
        ssh-keygen -q -t ed25519 -N "" -C "" -f /tmp/other
        cat /tmp/other.pub
        ssh-keygen -y -f /tmp/key')
    [ "$(grep -c '^ssh-ed25519 ' <<<"$keys")" = 2 ] || fail "$vm: there are no two keys for the logins"
    # A second sshd on port 2022 accepts everything. If it accepts the four
    # logins, then the rules of the real sshd are what refuses them.
    check "a second sshd without the rules of the image runs" <<SCRIPT
keys='$keys'
$(cat <<'BODY'
printf 'admin:vm-test\nroot:vm-test\n' | chpasswd
for user in root admin; do
    home=$(getent passwd "$user" | cut -d: -f6)
    install -d -m 700 -o "$user" -g "$user" "$home/.ssh"
    printf '%s\n' "$keys" >"$home/.ssh/authorized_keys"
    chown "$user:$user" "$home/.ssh/authorized_keys"
    chmod 600 "$home/.ssh/authorized_keys"
    restorecon -R "$home/.ssh"
done
cat >/run/vm-test-sshd.conf <<'CONF'
Port 2022
ListenAddress 127.0.0.1
PidFile /run/vm-test-sshd.pid
HostKey /etc/ssh/ssh_host_ed25519_key
UsePAM yes
PermitRootLogin yes
PasswordAuthentication yes
CONF
/usr/sbin/sshd -f /run/vm-test-sshd.conf
BODY
)
SCRIPT
    for attempt in "admin password" "root password" "root key" "admin other"; do
        output=$(login 2022 "$attempt" 2>&1) || fail "$vm: this login never works, so it tests nothing ($attempt): $output"
        [ "$output" = "${attempt% *}" ] || fail "$vm: another user than expected ($attempt): $output"
    done
    root <<'SCRIPT'
kill "$(cat /run/vm-test-sshd.pid)"
SCRIPT
    ok "that sshd accepts a password, root, and a key in the home folder"
    for attempt in "admin password" "root password" "root key" "admin other"; do
        output=$(login 22 "$attempt" 2>&1) && fail "$vm: SSH accepts: $attempt"
        [[ "$output" == *"Permission denied (publickey)."* ]] \
            || fail "$vm: SSH does not refuse the login ($attempt): $output"
    done
    ok "SSH refuses a password, root, and a key in the home folder (check 2)"
    # After failed logins, sshd refuses this address for some seconds
    wait_boot 60 >/dev/null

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
    local tag message public
    public=$(vm_ssh "$vm" sudo cat /etc/wireguard/wg-home.pub)
    [ -n "$public" ] || fail "$vm: the tunnel has no key"

    for tag in unsigned wrongkey; do
        message="signature was required"
        [ "$tag" = unsigned ] || message="signature verification failed"
        publish "$tag"
        update
        no_restart "$boot"
        [ "$status" = 1 ] || { update_log; fail "$vm: vps-update accepts the image $tag"; }
        update_log | grep -F "$message" \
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
images=$(podman images --quiet)
[ -z "$images" ] || { podman images; echo "Podman had to download Towonel at the start"; exit 1; }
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
    [ "$(vm_ssh "$vm" sudo cat /etc/wireguard/wg-home.pub)" = "$public" ] \
        && [ "$(vm_ssh "$vm" sudo wg show wg-home public-key)" = "$public" ] \
        || fail "$vm: an update or the rollback changed the key of the tunnel"
    ok "the updates and the rollback keep the key of the tunnel"
    check "no boot had to download Towonel" <<'SCRIPT'
images=$(podman images --quiet)
[ -z "$images" ] || { podman images; exit 1; }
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
[ "$ready" -gt 0 ]
[ "$towonel" -gt 0 ]
[ "$((ready / 1000000))" -lt "$up" ]
[ "$(systemctl is-active towonel.service)" = active ]
[ "$(systemctl show -P NRestarts towonel.service)" = 0 ]
log=$(journalctl -b --no-pager -o cat -u towonel.service)
[ -n "$log" ]
if grep -F 'Trying to pull' <<<"$log"; then exit 1; fi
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
    # The kernel writes a line to the serial console at each start: one of the
    # old system, three of the bad one, because vps-update sets boot_counter=2,
    # and one after the rollback.
    local end=$((SECONDS + 1500))
    until [ "$(grep -c 'Kernel command line: ' "$WORK/vm/$vm/serial.log")" -ge 5 ]; do
        [ "$SECONDS" -lt "$end" ] || fail "$vm: no rollback in 25 minutes"
        sleep 5
    done
    sleep 60
    monitor "$vm" "set_link nic0 on"
    boot=$(wait_boot 180 "$boot")
    is_running v1
    offline_boot "the old image finds its Towonel image after a rollback without a network"
}

# start_receiver: the receiver at home, next to the VM. It writes all data to a
# file and refuses a wrong token.
start_receiver() {
    podman exec -d --env "TOKEN=$token" --env "CONFIG=$receiver_config" "$prefix-$vm" \
        bash -c 'echo $$ >/tmp/receiver.pid; exec otelcol-contrib --config=env:CONFIG >>/tmp/receiver.log 2>&1'
}
stop_receiver() { in_vm_container "$vm" bash -c 'kill "$(cat /tmp/receiver.pid)"'; }
receiver_config='
extensions:
  bearertokenauth:
    token: ${env:TOKEN}
receivers:
  otlp:
    protocols:
      http:
        endpoint: 127.0.0.1:4319
        auth:
          authenticator: bearertokenauth
exporters:
  file:
    path: /tmp/received.json
    append: true
service:
  extensions: [bearertokenauth]
  pipelines:
    logs: {receivers: [otlp], exporters: [file]}
    metrics: {receivers: [otlp], exporters: [file]}
    traces: {receivers: [otlp], exporters: [file]}
  telemetry: {metrics: {level: none}}'

# received <jq filter>: as in test.sh. logs, metrics and spans give one object
# for each item that arrived. The last line can be incomplete.
received() {
    in_vm_container "$vm" bash -c 'sed "\$!b;/}\$/!d" /tmp/received.json | jq -nc "$1"' - '
        def attributes: map({key, value: (.value | to_entries[0].value)}) | from_entries;
        [inputs] as $all
        | def logs: $all[].resourceLogs[]? | (.resource.attributes | attributes) as $resource
            | .scopeLogs[].logRecords[] | {$resource, attributes: ((.attributes // []) | attributes),
                severity: .severityNumber, body: ((.body // {"": ""}) | to_entries[0].value | tostring)};
          def metrics: $all[].resourceMetrics[]? | (.resource.attributes | attributes) as $resource
            | .scopeMetrics[].metrics[] | .name as $name | (.gauge // .sum // empty).dataPoints[]
            | {$resource, $name, value: (.asDouble // .asInt), time: (.timeUnixNano | tonumber / 1e9)};
          def spans: $all[].resourceSpans[]? | (.resource.attributes | attributes) as $resource
            | .scopeSpans[].spans[] | {$resource, name};
        '"$1"
}
# arrives <seconds> <description> <jq filter that gives true>
arrives() {
    local end=$((SECONDS + $1))
    while [ "$SECONDS" -lt "$end" ]; do
        [ "$(received "$3" 2>/dev/null)" != true ] || return 0
        sleep 2
    done
    vm_ssh "$vm" sudo journalctl -b --no-pager -n 20 -u otelcol.service >&2 || true
    in_vm_container "$vm" tail -n 10 /tmp/receiver.log >&2 || true
    fail "$vm: $2 does not arrive"
}

# Check 10. The collector is the real one, only with another address.
part_telemetry() {
    start "$vm" "$firmware"
    boot=$(wait_boot 180)
    wait_healthy 150
    wait_registry
    local token directory since
    token=$(openssl rand -hex 32)
    start_receiver
    check "the collector does not start with an empty token, and that is not a failure" <<'SCRIPT'
[ ! -s /etc/vps-edge/otlp-token ]
systemctl start otelcol.service
[ "$(systemctl show -P ActiveState otelcol.service)" = inactive ]
[ "$(systemctl show -P ConditionResult otelcol.service)" = no ]
failed=$(systemctl list-units --failed --plain --no-legend)
[ -z "$failed" ]
SCRIPT
    vm_ssh "$vm" "sudo bash -c 'cat >/etc/vps-edge/otlp-token'" <<<"$token"
    check "the collector starts with a token and has its limits" <<'SCRIPT'
mkdir -p /etc/systemd/system/otelcol.service.d
cat >/etc/systemd/system/otelcol.service.d/vm-test.conf <<'CONF'
[Service]
ExecStart=
ExecStart=/usr/bin/otelcol-contrib --config=/usr/share/vps-edge/otelcol.yaml "--config=yaml:exporters::otlp_http::endpoint: http://127.0.0.1:4319"
CONF
systemctl daemon-reload
systemctl start otelcol.service
sleep 8
[ "$(systemctl is-active otelcol.service)" = active ]
[ "$(systemctl show -P NRestarts otelcol.service)" = 0 ]
[ "$(stat -c '%U:%G %a' /etc/vps-edge/otlp-token)" = 'root:otelcol 640' ]
[ "$(systemctl show -P MemoryMax otelcol.service)" = 268435456 ]
[ "$(systemctl show -P CPUQuotaPerSecUSec otelcol.service)" = 500ms ]
[ "$(cat /sys/fs/cgroup/system.slice/otelcol.service/memory.max)" = 268435456 ]
systemd-run -q --unit=vm-line echo vm-line-1
SCRIPT
    # A name that no agent serves gives one span
    in_vm_container "$vm" bash -c 'openssl s_client -connect 127.0.0.1:4443 -servername other.rphilipsen.nl </dev/null >/dev/null 2>&1 || true'
    arrives 60 "a journal line with its unit" 'any(logs; .body == "vm-line-1" and .attributes["systemd.unit"] == "vm-line.service")'
    arrives 60 "the span of a connection" 'any(spans; .name == "conn" and .resource["service.name"] == "towonel")'
    arrives 150 "a metric of the server" 'any(metrics; .name == "node_load1" and .resource["host.name"] == "vps-edge")'
    arrives 90 "a metric of Towonel" 'any(metrics; .name | startswith("towonel_edge_"))'
    [ "$(received '[logs | select(.attributes["syslog.identifier"] == "otelcol-contrib")] | length')" = 0 ] \
        || fail "$vm: the collector sends its own lines"
    [ "$(received '[logs | select(.attributes["systemd.unit"] == "towonel.service" and (.body | startswith("{\"timestamp\":")))] | length')" = 0 ] \
        || fail "$vm: lines of Towonel arrive two times"
    ok "a journal line, a metric and a span arrive (check 10)"

    check "the collector starts again after a crash" <<'SCRIPT'
old=$(systemctl show -P MainPID otelcol.service)
systemctl kill -s KILL --kill-whom=main otelcol.service
sleep 12
[ "$(systemctl is-active otelcol.service)" = active ]
[ "$(systemctl show -P MainPID otelcol.service)" != "$old" ]
[ "$(systemctl show -P NRestarts otelcol.service)" -ge 1 ]
# A signal is not an exit code, so the repair program has nothing to do
lines=$(journalctl -b --no-pager -o cat -t otelcol-repair)
[ -z "$lines" ]
SCRIPT
    for directory in queue position; do
        check "the collector recovers from a damaged file in $directory" <<SCRIPT
directory=$directory
$(cat <<'BODY'
systemctl stop otelcol.service
since=$(date +%s)
ls -l "/var/lib/otelcol/$directory"
truncate -s 4096 "/var/lib/otelcol/$directory"/*
systemctl start otelcol.service || true
sleep 90
pid=$(systemctl show -P MainPID otelcol.service)
sleep 15
journalctl --no-pager --since "@$since" -u otelcol.service -t otelcol-repair -o cat | cut -c1-300
[ "$(systemctl is-active otelcol.service)" = active ]
[ "$pid" != 0 ]
[ "$pid" = "$(systemctl show -P MainPID otelcol.service)" ]
[ "$(journalctl --no-pager --since "@$since" -t otelcol-repair -o cat | grep -Fxc "otelcol-repair: removed /var/lib/otelcol/$directory, because a file in it was damaged")" = 1 ]
[ "$(ls /var/lib/otelcol)" = $'position\nqueue' ]
systemd-cat -t vm-test echo "after-damage-$directory"
BODY
)
SCRIPT
        arrives 60 "a line after the damage in $directory" "any(logs; .body == \"after-damage-$directory\")"
        # Without its position in the journal, the collector starts at the end.
        # Then the lines from before that start stay on this server.
        [ "$directory" = position ] \
            || arrives 60 "the line of the repair program" 'any(logs; .body | contains("removed /var/lib/otelcol/queue"))'
    done

    note "restart of the server while the receiver is down"
    stop_receiver
    since=$(vm_ssh "$vm" date +%s)
    # A scrape comes each 60 seconds
    sleep 65
    root <<'SCRIPT' || true
echo before-reboot-1 | systemd-cat -t vm-test
sleep 5
systemctl stop otelcol.service
echo before-reboot-2 | systemd-cat -t vm-test
systemctl reboot
SCRIPT
    boot=$(wait_boot 180 "$boot")
    local started
    started=$(vm_ssh "$vm" date -d "'$(vm_ssh "$vm" uptime -s)'" +%s)
    start_receiver
    wait_healthy 150
    arrives 120 "a line from before the restart" 'any(logs; .body == "before-reboot-1")'
    arrives 120 "a line from between the stop of the collector and the restart" 'any(logs; .body == "before-reboot-2")'
    arrives 120 "a metric from before the restart" \
        "any(metrics; .name == \"node_load1\" and .time > $since and .time < $started)"
    ok "the lines and metrics from before a restart arrive"
    no_failures "with the collector"
    note "memory with the collector after $(vm_ssh "$vm" cut -d. -f1 /proc/uptime) seconds:"
    vm_ssh "$vm" 'free -m; systemctl show -P MemoryCurrent otelcol.service; sudo du -sh /var/lib/otelcol'
}

part_static() {
    VM_NET=static start "$vm" "$firmware"
    boot=$(wait_boot 180)
    wait_healthy 150
    check "the MAC address of the VPS gives the static network" <<'SCRIPT'
[ "$(nmcli -g GENERAL.CONNECTION device show "$(ls /sys/class/net | grep -vx -e lo -e wg-home)")" = vps-edge ]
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
[ "$open" = $'tcp 22\ntcp 443\nudp 51820\nudp 51821' ]
SCRIPT
    # node-exporter sends this name, and the dashboard for nodes shows it
    check "the host name is vps-edge" <<'SCRIPT'
hostnamectl
[ "$(hostnamectl --static)" = vps-edge ]
[ "$(uname -n)" = vps-edge ]
curl -fsS http://127.0.0.1:9100/metrics | grep '^node_uname_info{.*nodename="vps-edge"'
SCRIPT
    check "node-exporter has the disk, the restarts and the file of vps-metrics" <<'SCRIPT'
# systemd sends no line to the journal for each run
systemctl start vps-metrics.service
[ "$(systemctl is-active vps-metrics.timer)" = active ]
[ -z "$(journalctl -b --no-pager -o cat -u vps-metrics.service)" ]
curl -fsS http://127.0.0.1:9100/metrics >/run/vm-metrics
grep '^node_filesystem_' /run/vm-metrics | grep -E '_(size_bytes|readonly)'
# otelcol.yaml renames /var, because node-exporter has no "/"
grep '^node_filesystem_readonly{.*mountpoint="/var"} 0$' /run/vm-metrics
if grep '^node_filesystem_.*mountpoint="/"' /run/vm-metrics; then exit 1; fi
grep '^node_systemd_service_restart_total{name="towonel.service"} ' /run/vm-metrics
grep '^vps_home_tunnel_last_handshake_timestamp_seconds 0$' /run/vm-metrics
grep '^vps_hub_certificate_expiry_timestamp_seconds ' /run/vm-metrics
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

# tunnel_ready <description>: the tunnel to the home network runs as the image
# defines it
tunnel_ready() {
    check "$1" <<'SCRIPT'
cd /etc/wireguard
block=2a03:4000:20:367::/64
[ "$(systemctl is-active wg-quick@wg-home.service)" = active ]
[ "$(stat -c '%n %U %a' . wg-home.conf wg-home.key wg-home.pub)" \
    = $'. root 700\nwg-home.conf root 600\nwg-home.key root 600\nwg-home.pub root 644' ]
[ "$(wg show wg-home public-key)" = "$(cat wg-home.pub)" ]
[ "$(wg show wg-home listen-port)" = 51821 ]
[ "$(wg show wg-home allowed-ips)" = "GZK4c06s13XC72aCvfABz/VK/W66lKEJXzERDLZpbXc="$'\t'"$block 10.255.255.2/32" ]
[ "$(ip -4 -o addr show dev wg-home | awk '{print $4}')" = 10.255.255.1/30 ]
[ "$(cat /sys/class/net/wg-home/mtu)" = 1420 ]
nmcli device
[ "$(nmcli -g GENERAL.STATE device show wg-home)" = '10 (unmanaged)' ]
ip -6 route show "$block"
[ "$(ip -6 route show "$block" | awk '{print $1, $2, $3}')" = "$block dev wg-home"$'\n'"unreachable $block dev" ]
ip -6 route show "$block" | grep '^2a03:.* metric 100 '
ip -6 route show "$block" | grep '^unreachable .* metric 4096 '
# The server forwards IPv6 only, and keeps its way to the internet
[ "$(sysctl -n net.ipv6.conf.all.forwarding)" = 1 ]
if sysctl -a 2>/dev/null | grep -E '^net\.ipv4\.(ip_forward|conf\..*\.forwarding) = 1'; then exit 1; fi
# No interface accepts an ICMP redirect, also not the tunnel that comes later
[ "$(sysctl -n net.ipv4.conf.wg-home.accept_redirects)" = 0 ]
[ "$(sysctl -n net.ipv6.conf.wg-home.accept_redirects)" = 0 ]
if sysctl -a 2>/dev/null | grep -E '^net\.ipv[46]\.conf\..*\.accept_redirects = 1'; then exit 1; fi
ip -6 route get 2620:fe::fe | grep ' via fe80::1 .* src 2a0a:4cc0:c1:3c1d:4867:6aff:fe8b:e7ba '
if journalctl --no-pager -o cat | grep -Ff wg-home.key >/dev/null; then echo "the journal has the private key"; exit 1; fi
SCRIPT
}

# The IPv6 of the home network. The VM has two network namespaces: "home" is the
# server at home with the other end of the tunnel, and "internet" is a server on
# the internet. The addresses 192.0.2.x and 2001:db8:: are only for examples.
part_tunnel() {
    VM_NET=static start "$vm" "$firmware"
    boot=$(wait_boot 180)
    wait_healthy 150
    tunnel_ready "the tunnel runs, and only IPv6 forwarding is on"
    no_failures "with the tunnel"
    local public
    public=$(vm_ssh "$vm" sudo cat /etc/wireguard/wg-home.pub)

    check "the other end of the tunnel connects" <<'SCRIPT'
mkdir -p /run/vm-test/www
cd /run/vm-test
umask 077
wg genkey >home.key
ip netns add home
ip link add vt-home type veth peer name eth0 netns home
ip addr add 192.0.2.1/24 dev vt-home
ip link set vt-home up
ip -n home addr add 192.0.2.2/24 dev eth0
ip -n home link set lo up
ip -n home link set eth0 up
ip netns add internet
ip link add vt-internet type veth peer name eth0 netns internet
ip addr add 2001:db8:1::1/64 dev vt-internet nodad
ip link set vt-internet up
ip -n internet addr add 2001:db8:1::2/64 dev eth0 nodad
ip -n internet link set lo up
ip -n internet link set eth0 up
ip -n internet -6 route add default via 2001:db8:1::1
ip addr add 198.51.100.1/24 dev vt-internet
ip -n internet addr add 198.51.100.2/24 dev eth0
wg set wg-home peer "$(wg show wg-home peers)" remove
wg set wg-home peer "$(wg pubkey <home.key)" allowed-ips 2a03:4000:20:367::/64,10.255.255.2/32
ip -n home link add wg-vps mtu 1420 type wireguard
ip netns exec home wg set wg-vps private-key home.key peer "$(cat /etc/wireguard/wg-home.pub)" \
    endpoint 192.0.2.1:51821 allowed-ips ::/0,0.0.0.0/0 persistent-keepalive 25
ip -n home addr add 2a03:4000:20:367::1/64 dev wg-vps nodad
# An address that does not belong to the home network
ip -n home addr add 2001:db8:bad::1/64 dev wg-vps nodad
ip -n home addr add 10.255.255.2/30 dev wg-vps
# IPv4 addresses that the server must not accept in the tunnel
ip -n home addr add 10.255.255.9/32 dev wg-vps
ip -n home addr add 172.16.50.10/32 dev wg-vps
ip -n home link set wg-vps up
# advmss: ask for TCP packets of 1500 bytes, which are too large for the tunnel
ip -n home -6 route add default dev wg-vps src 2a03:4000:20:367::1 advmss 1440
head -c 10000000 /dev/urandom >www/file
for name in home internet; do
    systemd-run -q --unit="vm-test-$name" -p "NetworkNamespacePath=/run/netns/$name" \
        python3 -m http.server --bind :: --directory /run/vm-test/www 8080
done
for name in home internet; do
    ip netns exec "$name" curl -gsS --retry 10 --retry-connrefused -o /dev/null 'http://[::1]:8080/'
done
for ((i = 0; i < 20; i++)); do
    [ "$(wg show wg-home latest-handshakes | cut -f 2)" = 0 ] || exit 0
    sleep 1
done
wg show wg-home
exit 1
SCRIPT
    check "vps-metrics writes the time of the handshake" <<'SCRIPT'
systemctl start vps-metrics.service
time=$(sed -n 's/^vps_home_tunnel_last_handshake_timestamp_seconds //p' /var/lib/vps-edge/metrics/vps-metrics.prom)
echo "handshake at $time"
[ "$time" = "$(wg show wg-home latest-handshakes | cut -f 2)" ]
[ "$time" -gt 0 ]
SCRIPT
    check "home reaches the internet with a ping and with TCP" <<'SCRIPT'
ip netns exec home ping -c 3 -W 2 2001:db8:1::2
ip netns exec home curl -gsS -m 10 'http://[2001:db8:1::2]:8080/' | grep -F file
SCRIPT
    # Each of the next three checks also opens the firewall for a moment, to see
    # that the firewall is what stops the packets.
    check "home reaches HTTPS on the server through the tunnel, but not SSH" <<'SCRIPT'
connect() {
    timeout 4 ip netns exec home bash -c \
        "exec 3<>/dev/tcp/2a0a:4cc0:c1:3c1d:4867:6aff:fe8b:e7ba/$1" && result=open || result=closed
    echo "port $1: $result"
}
connect 443
[ "$result" = open ]
connect 22
[ "$result" = closed ]
nft insert rule inet vps_edge input iifname wg-home tcp dport 22 accept
connect 22
nft -f /etc/sysconfig/nftables.conf
[ "$result" = open ]
connect 22
[ "$result" = closed ]
SCRIPT
    check "only the server at home reaches SSH through the tunnel" <<'SCRIPT'
cat >/run/vm-test/connect.py <<'PYTHON'
import socket, sys
source, target, port = sys.argv[1:]
try:
    with socket.create_connection((target, int(port)), 3, (source, 0)) as connection:
        print("open" if connection.recv(4) == b"SSH-" else "no SSH")
except OSError:
    print("closed")
PYTHON
# ssh_from <source> <target> <open|closed>
ssh_from() {
    local result
    result=$(ip netns exec home python3 /run/vm-test/connect.py "$1" "$2" 22)
    echo "SSH from $1 to $2: $result"
    [ "$result" = "$3" ]
}
public=2a0a:4cc0:c1:3c1d:4867:6aff:fe8b:e7ba
home_peer=$(wg show wg-home peers)
tunnel_ips=2a03:4000:20:367::/64,10.255.255.2/32
ip -n home route add 159.195.20.131/32 dev wg-vps
all_closed() {
    # A device at home has a source address in the block
    ssh_from 2a03:4000:20:367::1 "$public" closed
    ssh_from 10.255.255.2 159.195.20.131 closed
    ssh_from 172.16.50.10 10.255.255.1 closed
    ssh_from 10.255.255.9 10.255.255.1 closed
}
ssh_from 10.255.255.2 10.255.255.1 open
all_closed
# WireGuard drops the two wrong IPv4 sources already. The firewall does it too.
for address in 172.16.50.10 10.255.255.9; do ip route add "$address/32" dev wg-home; done
wg set wg-home peer "$home_peer" allowed-ips "$tunnel_ips,10.255.255.9/32,172.16.50.10/32"
all_closed
nft insert rule inet vps_edge input iifname wg-home tcp dport 22 accept
ssh_from 2a03:4000:20:367::1 "$public" open
ssh_from 10.255.255.2 159.195.20.131 open
ssh_from 172.16.50.10 10.255.255.1 open
ssh_from 10.255.255.9 10.255.255.1 open
nft -f /etc/sysconfig/nftables.conf
all_closed
wg set wg-home peer "$home_peer" allowed-ips "$tunnel_ips"
for address in 172.16.50.10 10.255.255.9; do ip route del "$address/32" dev wg-home; done
ip -n home route del 159.195.20.131/32 dev wg-vps
SCRIPT
    check "the internet reaches HTTPS on the server, but not SSH" <<'SCRIPT'
connect() {
    timeout 4 ip netns exec internet bash -c "exec 3<>/dev/tcp/$1/$2" && result=open || result=closed
    echo "$1 port $2: $result"
}
ip -n internet route add 10.255.255.1/32 via 198.51.100.1
for address in 198.51.100.1 2001:db8:1::1 10.255.255.1; do
    connect "$address" 443
    [ "$result" = open ]
    connect "$address" 22
    [ "$result" = closed ]
done
# The rule of "Open a root shell without SSH" in the README
nft insert rule inet vps_edge input tcp dport 22 accept
for address in 198.51.100.1 2001:db8:1::1; do
    connect "$address" 22
    [ "$result" = open ]
done
nft -f /etc/sysconfig/nftables.conf
connect 198.51.100.1 22
[ "$result" = closed ]
SCRIPT
    check "the internet cannot open a connection to home" <<'SCRIPT'
reach() {
    ip netns exec internet ping -c 2 -W 2 2a03:4000:20:367::1 && result=ping || result=
    ip netns exec internet curl -gsS -m 4 -o /dev/null 'http://[2a03:4000:20:367::1]:8080/' && result+=tcp || true
}
reach
[ -z "$result" ]
nft insert rule inet vps_edge forward oifname wg-home accept
reach
nft -f /etc/sysconfig/nftables.conf
[ "$result" = pingtcp ]
reach
[ -z "$result" ]
SCRIPT
    check "a source address that is not in the block goes nowhere" <<'SCRIPT'
ip netns exec internet nft -f - <<'RULES'
table inet vm_test {
    counter wrong_source { }
    chain input {
        type filter hook input priority filter; policy accept;
        ip6 saddr 2001:db8:bad::/64 counter name wrong_source
    }
}
RULES
# send: print how many of three packets arrive
send() {
    ip netns exec internet nft reset counter inet vm_test wrong_source >/dev/null
    ip netns exec home ping -c 3 -i 0.3 -W 1 -I 2001:db8:bad::1 2001:db8:1::2 >/dev/null || true
    ip netns exec internet nft list counter inet vm_test wrong_source | sed -n 's/.*packets \([0-9]*\) .*/\1/p'
}
[ "$(send)" = 0 ]
# WireGuard drops them already. The firewall does it too.
wg set wg-home peer "$(wg show wg-home peers)" allowed-ips 2a03:4000:20:367::/64,10.255.255.2/32,2001:db8:bad::/64
[ "$(send)" = 0 ]
nft insert rule inet vps_edge forward iifname wg-home accept
[ "$(send)" = 3 ]
nft -f /etc/sysconfig/nftables.conf
[ "$(send)" = 0 ]
wg set wg-home peer "$(wg show wg-home peers)" allowed-ips 2a03:4000:20:367::/64,10.255.255.2/32
SCRIPT
    check "the server answers a packet of 1500 bytes with \"packet too big\", and a large file arrives" <<'SCRIPT'
# known_mtu: the MTU for the way to home that this answer gave to the internet
known_mtu() { ip -n internet -6 route get 2a03:4000:20:367::1 | sed -n 's/.* mtu \([0-9]*\).*/\1/p'; }
[ -z "$(known_mtu)" ]
# 1452 + 48 = 1500. Home sends it in two parts. The answer is one packet, so
# the first one gets lost.
ip netns exec home ping -c 4 -W 2 -M dont -s 1452 2001:db8:1::2 || true
[ "$(known_mtu)" = 1420 ]
ip netns exec home ping -c 2 -W 2 -M dont -s 1452 2001:db8:1::2
# The same again for TCP
ip -n internet -6 route flush cache
[ -z "$(known_mtu)" ]
ip netns exec home curl -gsS -m 60 -o /run/vm-test/received 'http://[2001:db8:1::2]:8080/file'
cmp /run/vm-test/www/file /run/vm-test/received
[ "$(known_mtu)" = 1420 ]
SCRIPT
    check "without the tunnel, the server refuses packets for home" <<'SCRIPT'
systemctl stop wg-quick@wg-home.service
if [ -e /sys/class/net/wg-home ]; then exit 1; fi
route=$(ip -6 route get 2a03:4000:20:367::1 2>&1) || true
echo "$route"
grep -E 'unreachable|No route to host' <<<"$route"
answer=$(ip netns exec internet ping -c 1 -W 2 2a03:4000:20:367::1) || true
echo "$answer"
grep -F 'From 2001:db8:1::1 icmp_seq=1 Destination unreachable' <<<"$answer"
systemctl start wg-quick@wg-home.service
SCRIPT
    check "the tunnel stops together with the firewall" <<'SCRIPT'
systemctl stop nftables.service
[ -z "$(nft list ruleset)" ]
[ "$(systemctl is-active wg-quick@wg-home.service)" = inactive ]
if [ -e /sys/class/net/wg-home ]; then exit 1; fi
route=$(ip -6 route get 2a03:4000:20:367::1 2>&1) || true
echo "$route"
grep -E 'unreachable|No route to host' <<<"$route"
systemctl start nftables.service wg-quick@wg-home.service
nft list chain inet vps_edge forward | grep -F 'oifname "wg-home" ct state established,related accept'
SCRIPT
    tunnel_ready "the tunnel runs again with the firewall"

    vm_ssh "$vm" sudo systemctl reboot || true
    boot=$(wait_boot 180 "$boot")
    wait_healthy 150
    tunnel_ready "the tunnel runs after a restart"
    [ "$(vm_ssh "$vm" sudo cat /etc/wireguard/wg-home.pub)" = "$public" ] \
        || fail "$vm: the restart changed the key of the tunnel"
    ok "a restart keeps the key of the tunnel"
    no_failures "with the tunnel, after a restart"

    note "restart with a damaged key"
    root <<'SCRIPT'
echo vm-test-damaged-key >/etc/wireguard/wg-home.key
SCRIPT
    vm_ssh "$vm" sudo systemctl reboot || true
    boot=$(wait_boot 180 "$boot")
    wait_healthy 150
    check "a damaged key stops only the tunnel" <<'SCRIPT'
[ "$(cat /etc/wireguard/wg-home.key)" = vm-test-damaged-key ]
journalctl -b --no-pager -o cat -u vps-home-key.service
journalctl -b --no-pager -o cat -u vps-home-key.service | grep -Fx 'vps-home-key: /etc/wireguard/wg-home.key is damaged, so the tunnel does not start'
if journalctl -b --no-pager -o cat -t vps-home-key -t wg-quick -t systemd | grep -F vm-test-damaged-key; then exit 1; fi
[ "$(systemctl list-units --failed --plain --no-legend | cut -d' ' -f1)" = vps-home-key.service ]
[ "$(systemctl is-active wg-quick@wg-home.service)" = inactive ]
if [ -e /sys/class/net/wg-home ]; then exit 1; fi
ip -6 route show 2a03:4000:20:367::/64 | grep '^unreachable '
for unit in multi-user.target towonel.service sshd.service nftables.service; do
    [ "$(systemctl is-active "$unit")" = active ]
done
[ "$(grub2-editenv list)" = boot_success=1 ]
open=$(ss -ltnuH | awk '{print $1, $5}' | grep -vE ' (127\.|\[::1\])' | sed 's/ .*:/ /' | sort -u)
echo "$open"
[ "$open" = $'tcp 22\ntcp 443\nudp 51820' ]
SCRIPT
    check "the server makes a new key after somebody removes the old one" <<'SCRIPT'
cd /etc/wireguard
# The first time the tunnel is down, and the second time it runs
for state in inactive active; do
    [ "$(systemctl is-active wg-quick@wg-home.service)" = "$state" ]
    old=$(cat wg-home.pub)
    rm wg-home.key
    systemctl restart wg-quick@wg-home.service
    [ "$(cat wg-home.pub)" != "$old" ]
done
SCRIPT
    tunnel_ready "the tunnel runs with the new key"
    check "a new key does not stop the tunnel before the next start" <<'SCRIPT'
cd /etc/wireguard
old=$(wg show wg-home public-key)
rm wg-home.key
/usr/libexec/vps-home-key
[ "$(cat wg-home.pub)" != "$old" ]
[ "$(wg show wg-home public-key)" = "$old" ]
systemctl restart wg-quick@wg-home.service
SCRIPT
    tunnel_ready "the tunnel runs with a key that was made before the start"
    no_failures "with a new key"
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
[ "$#" -gt 0 ] || parts=(first update offline static tunnel time telemetry)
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
