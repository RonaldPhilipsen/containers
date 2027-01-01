#!/usr/bin/env bash
# Smoke test for the vps-edge image. Usage: test.sh <image>
# Most checks run in their own container, without systemd as PID 1. In CI,
# Docker runs in Docker, so the test uses no bind mounts. It sends each
# script to the container through stdin.
#
# The last part starts the Towonel image with the settings of the Quadlet. Its
# containers have no network, only a loopback address. So the test cannot
# contact Let's Encrypt, and it shows that Towonel starts without a network.
set -euo pipefail
IMAGE="$1"
APP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

containers=()
volumes=()
layers=
cleanup() {
    local i
    [ -z "$layers" ] || rm -rf "$layers"
    # A test that still runs removes its own containers when it stops.
    for i in $(jobs -p); do kill "$i" 2>/dev/null || true; done
    # The last one goes first, because it can use the network of another one.
    for ((i = ${#containers[@]} - 1; i >= 0; i--)); do
        docker rm -f "${containers[i]}" >/dev/null 2>&1 || true
    done
    if [ "${#volumes[@]}" -gt 0 ]; then
        docker volume rm -f "${volumes[@]}" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

# If a script fails, it says at which command, and prints the files that hold
# the output of its programs.
explain=$(cat <<'SCRIPT'
explain() {
    local code=$? command=$BASH_COMMAND file
    [ "$code" != 0 ] || return 0
    for file in /tmp/units /tmp/timer /tmp/messages /tmp/output /tmp/error; do
        [ ! -s "$file" ] || { echo "last lines of $file:"; tail -n 30 "$file"; }
    done
    echo "exit code $code after the command: $command"
}
trap explain EXIT
SCRIPT
)

# check <description> [docker run options...]: run the script from stdin in
# a new container of the image. Stop the test if the script fails.
check() {
    local description="$1" output
    shift
    if ! output=$({ echo "$explain"; cat; } | docker run --rm -i "$@" "$IMAGE" bash -euo pipefail -s 2>&1); then
        echo "FAIL: $description" >&2
        echo "$output" >&2
        exit 1
    fi
    echo "ok: $description"
}

# The build can only read files in its own folder, so the app has a copy of
# the public key.
cmp "$APP_DIR/../../cosign.pub" "$APP_DIR/cosign.pub" \
    || fail "apps/vps-edge/cosign.pub is not the cosign.pub of the repository"
echo "ok: both cosign.pub files are equal"

check "bootc accepts the image" <<'SCRIPT'
bootc container lint --fatal-warnings
SCRIPT

# rpm -qa accepts patterns and prints only the packages that it finds.
check "unwanted packages are absent" <<'SCRIPT'
found=$(rpm -qa avahi rpcbind nfs-utils samba-common toolbox sssd-common \
    fwupd passim udisks2 'qemu-user-static*')
if [ -n "$found" ]; then
    echo "unexpected packages:"
    echo "$found"
    exit 1
fi
SCRIPT

check "needed packages are present" <<'SCRIPT'
rpm -q greenboot node-exporter podman nftables openssh-server chrony \
    bootc NetworkManager kernel wireguard-tools
SCRIPT

# sshd needs host keys to print its configuration. The first boot makes the
# real ones. The case of the option names differs between versions of sshd.
check "SSH accepts only the key of admin" <<'SCRIPT'
ssh-keygen -q -A
config=$(sshd -T)
for line in \
    'passwordauthentication no' \
    'kbdinteractiveauthentication no' \
    'permitrootlogin no' \
    'allowusers admin' \
    'authorizedkeysfile /usr/share/vps-edge/authorized_keys' \
    'authorizedkeyscommand none' \
    'authenticationmethods publickey' \
    'gssapiauthentication no' \
    'x11forwarding no' \
    'allowtcpforwarding no' \
    'allowagentforwarding no' \
    'maxauthtries 3'; do
    grep -Fxi "$line" <<<"$config" || { echo "sshd has no line: $line"; exit 1; }
done
keys=/usr/share/vps-edge/authorized_keys
[ "$(grep -c . "$keys")" = 1 ]
ssh-keygen -lf "$keys" \
    | grep -F 'SHA256:4a5gyLYg4GbCb8ZvazepJA6qGSLsUKgppZRvojovYd8 no comment'
# sshd ignores a key file that other users can write to.
[ "$(stat -c '%U %a' "$keys")" = 'root 644' ]
SCRIPT

check "the image has no SSH host keys" <<'SCRIPT'
if compgen -G '/etc/ssh/ssh_host_*'; then exit 1; fi
SCRIPT

check "admin has a home folder and sudo without a password" <<'SCRIPT'
[ "$(getent passwd admin | cut -d: -f6,7)" = '/var/home/admin:/bin/bash' ]
systemd-tmpfiles --create --prefix=/var/home
[ "$(stat -c '%U %G %a' /var/home/admin)" = 'admin admin 700' ]
visudo -c
runuser -u admin -- sudo -n true
SCRIPT

# Load the rules in the network namespace of the container, in the same way
# as nftables.service. The second load must replace the first one.
check "the firewall loads, drops by default and has its accept rules" --cap-add NET_ADMIN <<'SCRIPT'
nft -c -f /etc/nftables/vps-edge.nft
nft -f /etc/sysconfig/nftables.conf
first=$(nft list ruleset)
nft -f /etc/sysconfig/nftables.conf
[ "$(nft list ruleset)" = "$first" ]
nft list chain inet vps_edge input | grep -F 'hook input priority filter; policy drop;'
nft list chain inet vps_edge forward | grep -F 'hook forward priority filter; policy drop;'
# The full list of accept rules, as nft prints them. A lost rule and an
# extra rule both fail.
diff - <(nft list chain inet vps_edge input | sed 's/^[[:space:]]*//' | grep 'accept$') <<'RULES'
iifname "lo" accept
ct state established,related accept
meta l4proto { icmp, ipv6-icmp } accept
iifname "wg-home" ip saddr 10.255.255.2 ip daddr 10.255.255.1 tcp dport 22 accept
tcp dport 443 accept
udp dport 51820 accept
udp dport 51821 accept
meta nfproto ipv4 udp sport 67 udp dport 68 accept
ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept
RULES
diff - <(nft list chain inet vps_edge forward | sed 's/^[[:space:]]*//' | grep 'accept$') <<'RULES'
iifname "wg-home" oifname != "wg-home" ip6 saddr 2a03:4000:20:367::/64 accept
oifname "wg-home" ct state established,related accept
RULES
SCRIPT

# One call for each unit: with more units, systemctl succeeds if only one of
# them is enabled.
check "units are enabled" <<'SCRIPT'
for unit in nftables sshd chronyd greenboot-healthcheck prometheus-node-exporter otelcol \
    vps-home-key vps-metrics.timer wg-quick@wg-home; do
    systemctl is-enabled "$unit" || { echo "$unit is not enabled"; exit 1; }
done
SCRIPT

check "the image has no private key of the tunnel" <<'SCRIPT'
if compgen -G '/etc/wireguard/*.key'; then exit 1; fi
if grep -ri 'PrivateKey' /etc/wireguard; then exit 1; fi
SCRIPT

check "IPv6 forwarding is on, and IPv4 forwarding is not set" <<'SCRIPT'
config=$(systemd-analyze cat-config sysctl.d)
grep -Fx 'net.ipv6.conf.all.forwarding = 1' <<<"$config"
if grep -E '^net\.ipv4\.(ip_forward|conf\.all\.forwarding) *= *1' <<<"$config"; then exit 1; fi
SCRIPT

check "the server ignores ICMP redirects" <<'SCRIPT'
config=$(systemd-analyze cat-config sysctl.d)
grep -Fx 'net.ipv4.conf.*.accept_redirects = 0' <<<"$config"
grep -Fx 'net.ipv6.conf.*.accept_redirects = 0' <<<"$config"
if grep -E '^-?net\.ipv[46]\.conf\..*\.accept_redirects *= *1' <<<"$config"; then exit 1; fi
SCRIPT

# "wg-quick strip" reads the file as "wg-quick up" does. It prints only the
# lines for WireGuard itself.
check "the tunnel accepts only the server at home, and its files are private" <<'SCRIPT'
[ "$(stat -c '%U %a' /etc/wireguard)" = 'root 700' ]
[ "$(stat -c '%U %a' /etc/wireguard/wg-home.conf)" = 'root 600' ]
diff - <(wg-quick strip wg-home | grep -vE '^(#|$)') <<'CONF'
[Interface]
ListenPort = 51821
[Peer]
PublicKey = GZK4c06s13XC72aCvfABz/VK/W66lKEJXzERDLZpbXc=
AllowedIPs = 2a03:4000:20:367::/64, 10.255.255.2/32
CONF
# Without these two lines, wg-quick selects an MTU and routes by itself.
grep -Fx 'MTU = 1420' /etc/wireguard/wg-home.conf
grep -Fx 'Table = off' /etc/wireguard/wg-home.conf
# The address for SSH from the server at home
grep -Fx 'Address = 10.255.255.1/30' /etc/wireguard/wg-home.conf
# The tunnel does not start without a good key. The boot check ignores it.
[ -L /etc/systemd/system/wg-quick@wg-home.service.requires/vps-home-key.service ]
if grep -rE 'wg-|vps-home' /usr/lib/greenboot; then exit 1; fi
# The tunnel never runs without the firewall.
unit=$(systemctl cat wg-quick@wg-home.service)
grep -Fx 'Requires=nftables.service' <<<"$unit"
grep -Fx 'After=nftables.service' <<<"$unit"
SCRIPT

check "the server makes the key of the tunnel one time, and never replaces it" <<'SCRIPT'
cd /etc/wireguard
make() { /usr/libexec/vps-home-key >>/tmp/output 2>&1; }
# An interrupted first start leaves a part of a key
echo part >wg-home.key.new
make
[ "$(stat -c '%U %a' wg-home.key)" = 'root 600' ]
[ "$(stat -c '%U %a' wg-home.pub)" = 'root 644' ]
[ "$(wg pubkey <wg-home.key)" = "$(cat wg-home.pub)" ]
[ "$(ls)" = $'wg-home.conf\nwg-home.key\nwg-home.pub' ]
sum=$(sha256sum wg-home.key)
# The next start keeps the key, and writes the public key again
public=$(cat wg-home.pub)
rm wg-home.pub
make
[ "$(sha256sum wg-home.key)" = "$sum" ]
[ "$(cat wg-home.pub)" = "$public" ]
# A damaged key is an error, also if it is empty
if grep -Fqf wg-home.key /tmp/output; then rm /tmp/output; echo "the key is in the output"; exit 1; fi
for damaged in '' "$(head -c 20 wg-home.key)" "$(cat wg-home.key)x"; do
    printf '%s' "$damaged" >wg-home.key
    if make; then echo "the program accepts a damaged key"; exit 1; fi
    [ "$(cat wg-home.key)" = "$damaged" ]
    [ "$(cat wg-home.pub)" = "$public" ]
    if [ -n "$damaged" ] && grep -Fq -e "$damaged" /tmp/output; then
        rm /tmp/output
        echo "the damaged key is in the output"
        exit 1
    fi
done
[ -s /tmp/output ]
SCRIPT

# Docker puts an empty /etc/hostname into each new container, also before it
# starts. So read the file from the layers of the image. The last one counts.
layers=$(mktemp -d)
docker save "$IMAGE" | tar -x -C "$layers"
name=
while read -r layer; do
    if value=$(tar -xOf "$layers/$layer" etc/hostname 2>/dev/null); then name=$value; fi
done < <(jq -r '.[0].Layers[]' "$layers/manifest.json")
rm -rf "$layers"
layers=
[ "$name" = vps-edge ] || fail "the image has the host name '$name' and not vps-edge"
echo "ok: the image has the host name vps-edge"

check "resolved does not listen for LLMNR and mDNS" <<'SCRIPT'
config=$(systemd-analyze cat-config systemd/resolved.conf)
grep -Fx 'LLMNR=no' <<<"$config"
grep -Fx 'MulticastDNS=no' <<<"$config"
SCRIPT

check "tmpfiles.d makes the folders, the environment file and the token file" <<'SCRIPT'
make() { systemd-tmpfiles --create --prefix=/var/lib --prefix=/etc/vps-edge; }
make
[ "$(stat -c '%u %g %a' /var/lib/towonel)" = '10001 10001 700' ]
[ "$(stat -c '%U %a' /var/lib/vps-edge/metrics)" = 'root 755' ]
[ "$(stat -c '%U %a %s' /etc/vps-edge/towonel.env)" = 'root 600 0' ]
[ "$(stat -c '%U %a' /var/lib/vps-update)" = 'root 755' ]
[ "$(stat -c '%U %G %a %s' /etc/vps-edge/otlp-token)" = 'root otelcol 640 0' ]
# The collector can read its token, but not the settings of Towonel.
runuser -u otelcol -- cat /etc/vps-edge/otlp-token
if runuser -u otelcol -- cat /etc/vps-edge/towonel.env; then exit 1; fi
if runuser -u prometheus -- cat /etc/vps-edge/otlp-token; then exit 1; fi
# The next boot must keep the content.
echo NAME=value >/etc/vps-edge/towonel.env
echo value >/etc/vps-edge/otlp-token
make
[ "$(cat /etc/vps-edge/towonel.env)" = 'NAME=value' ]
[ "$(cat /etc/vps-edge/otlp-token)" = value ]
SCRIPT

check "the Quadlet gives a correct towonel.service" <<'SCRIPT'
/usr/lib/systemd/system-generators/podman-system-generator --dryrun >/tmp/units 2>/tmp/messages
cat /tmp/units /tmp/messages
grep -Fxq -- '---towonel.service---' /tmp/units
if grep -iE 'error|warn|unsupported|invalid' /tmp/messages; then exit 1; fi
for line in 'Restart=always' 'StartLimitIntervalSec=0' 'WantedBy=multi-user.target' \
    'SuccessExitStatus=143'; do
    grep -Fxq "$line" /tmp/units || { echo "the unit has no line: $line"; exit 1; }
done
# The edge can use 25 seconds to finish its connections. Podman must wait
# longer than that, and systemd must wait longer than Podman.
podman_timeout=$(sed -n 's/^ExecStart=.*--stop-timeout[ =]\([0-9]*\) .*/\1/p' /tmp/units)
systemd_timeout=$(sed -n 's/^TimeoutStopSec=//p' /tmp/units)
echo "stop timeouts: Podman ${podman_timeout:=0}, systemd ${systemd_timeout:=0}"
[ "$podman_timeout" -gt 25 ]
[ "$systemd_timeout" -gt "$podman_timeout" ]
# The unit must start also if the network does not come up.
if grep '^[^#].*network-online' /tmp/units; then exit 1; fi
command=$(grep '^ExecStart=' /tmp/units)
for option in '--network host' '--user 10001' '--read-only' '--cap-drop all' \
    '--cap-add net_bind_service' '--security-opt no-new-privileges' \
    '--env-file /etc/vps-edge/towonel.env' '-v /var/lib/towonel:/data:Z' \
    '-v /usr/share/vps-edge/Caddyfile:/etc/caddy/Caddyfile:ro' \
    'additionalimagestore=/usr/lib/bootc/storage'; do
    # Podman can write an option and its value with a space or with "=".
    grep -Fq -e "$option" <<<"$command" || grep -Fq -e "${option/ /=}" <<<"$command" \
        || { echo "podman does not get: $option"; exit 1; }
done
# systemd must accept the unit too.
/usr/lib/systemd/system-generators/podman-system-generator /run/systemd/generator
systemd-analyze verify --man=no --recursive-errors=no /run/systemd/generator/towonel.service
SCRIPT

check "the Towonel image is part of the system" <<'SCRIPT'
[ "$(readlink /usr/lib/bootc/bound-images.d/towonel.container)" \
    = /usr/share/containers/systemd/towonel.container ]
# With a tag, bootc deletes the image after each update (see the Dockerfile).
grep '^Image=' /usr/lib/bootc/bound-images.d/towonel.container
grep -Ex 'Image=[a-z0-9.-]+(/[a-z0-9._-]+)+@sha256:[0-9a-f]{64}' /usr/lib/bootc/bound-images.d/towonel.container
SCRIPT

# The system image needs a signature. The Towonel image does not, because the
# Quadlet pins its digest. "bootc install" reads both from local storage.
image_ref=ghcr.io/ronaldphilipsen/vps-edge
check "the signature policy refuses all images without a rule" <<SCRIPT
diff <(jq -S . /etc/containers/policy.json) <(jq -S . <<'POLICY'
{
    "default": [{"type": "reject"}],
    "transports": {
        "docker": {
            "$image_ref": [{
                "type": "sigstoreSigned",
                "keyPath": "/usr/share/vps-edge/cosign.pub",
                "signedIdentity": {"type": "matchRepository"}
            }],
            "git.ow-ops.eu/towonel/towonel-hub-caddy": [{"type": "insecureAcceptAnything"}]
        },
        "containers-storage": {"": [{"type": "insecureAcceptAnything"}]}
    }
}
POLICY
)
python3 - <<'YAML'
import yaml
with open("/etc/containers/registries.d/vps-edge.yaml") as file:
    assert yaml.safe_load(file) == {"docker": {"$image_ref": {"use-sigstore-attachments": True}}}
YAML
openssl pkey -pubin -in /usr/share/vps-edge/cosign.pub -noout
SCRIPT
docker run --rm "$IMAGE" cat /usr/share/vps-edge/cosign.pub | cmp - "$APP_DIR/cosign.pub" \
    || fail "the image has the public key of this repository"

# Ask skopeo in the way that bootc does it: over a socket, with the policy of
# the system. This reads only the manifest, not the layers.
check "skopeo applies the signature policy" <<'SCRIPT'
cat >/tmp/open-image.py <<'PYTHON'
import json, socket, subprocess, sys

ours, theirs = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
subprocess.Popen(["skopeo", "experimental-image-proxy", "--sockfd", str(theirs.fileno())],
                 pass_fds=[theirs.fileno()])
theirs.close()
for method, args in (("Initialize", []), ("OpenImage", [sys.argv[1]])):
    ours.send(json.dumps({"method": method, "args": args}).encode())
    answer = json.loads(ours.recv(65536))
    if not answer["success"]:
        sys.exit(answer["error"])
PYTHON
for image in ghcr.io/ronaldphilipsen/db-bridge:1.4.0 docker.io/library/alpine:3; do
    if python3 /tmp/open-image.py "docker://$image" 2>/tmp/error; then
        echo "$image is accepted"
        exit 1
    fi
    # Another error, for example of the network, does not count.
    cat /tmp/error
    grep -F 'is rejected by policy' /tmp/error
done
towonel=$(sed -n 's/^Image=//p' /usr/share/containers/systemd/towonel.container)
python3 /tmp/open-image.py "docker://$towonel"
SCRIPT

# systemd --test loads the units with their drop-ins and prints the result.
# It refuses to run as root, and it needs the folder /run/systemd, which only
# some container programs make.
check "the update runs at 04:00, and no other timer reports or updates" <<'SCRIPT'
mkdir -p /run/systemd
runuser -u admin -- /usr/lib/systemd/systemd --test --system \
    --unit=bootc-fetch-apply-updates.timer >/tmp/units 2>&1
# unit <name>: print the part of one unit.
unit() { awk -v name="$1:" '$1 == "→" && $2 == "Unit" { found = ($3 == name) } found' /tmp/units; }
unit bootc-fetch-apply-updates.timer >/tmp/timer
cat /tmp/timer
[ "$(grep -cE '^[[:space:]]*On[A-Z][A-Za-z]*: .*[0-9]' /tmp/timer)" = 1 ]
grep -Fx $'\t\tOnCalendar: *-*-* 04:00:00 Europe/Amsterdam' /tmp/timer
grep -Fx $'\t\tPersistent: no' /tmp/timer
[ "$(systemctl cat bootc-fetch-apply-updates.timer | sed -n 's/^RandomizedDelaySec=//p' | tail -n 1)" = 5m ]
[ "$(unit bootc-fetch-apply-updates.service | sed -n 's/.*Command Line: //p')" = /usr/libexec/vps-update ]
systemctl is-enabled bootc-fetch-apply-updates.timer
[ "$(systemctl is-enabled rpm-ostree-countme.timer)" = masked ]
SCRIPT

# Nobody can log in on the console. The VM test (vm/test-boot-failure.sh) shows
# that these settings work.
check "a failure of an early boot restarts the server" <<'SCRIPT'
python3 -c '
import glob, tomllib
print(*[arg for name in sorted(glob.glob("/usr/lib/bootc/kargs.d/*.toml")) for arg in tomllib.load(open(name, "rb"))["kargs"]])' >/tmp/output
[ "$(cat /tmp/output)" = 'panic=10 systemd.crash_action=reboot rd.shell=0 rd.emergency=reboot rd.retry=60' ]
mkdir -p /run/systemd
for name in emergency rescue; do
    runuser -u admin -- /usr/lib/systemd/systemd --test --system --unit=$name.target >/tmp/units 2>&1
    awk -v name="$name.service:" '$1 == "→" && $2 == "Unit" { found = ($3 == name) } found' /tmp/units >/tmp/messages
    [ "$(sed -n 's/^[[:space:]]*Command Line: //p' /tmp/messages)" = "/usr/bin/echo \"vps-edge: $name mode, so the server restarts\"" ]
    [ "$(systemctl cat $name.service | grep -cE '^(Success|Failure)Action=reboot-force$')" = 2 ]
done
# "bootc install" makes the menu of GRUB from these files, in this order.
cd /usr/lib/bootupd/grub2-static/configs.d
grub2-script-check 07_vps-edge.cfg
[ "$(ls | grep -A 1 -Fx 07_vps-edge.cfg)" = $'07_vps-edge.cfg\n08_greenboot.cfg' ]
if grep -rn fwsetup .; then echo "GRUB can start the firmware settings"; exit 1; fi
SCRIPT

# bootc needs a real installation, so the next checks use a program with the
# same name that gives prepared answers. It writes its arguments to a file.
# The answers have the format of bootc 1.17.1. ostree is the real program.
bootc_stub=$(cat <<'SCRIPT'
systemd-tmpfiles --create --prefix=/var/lib
real_bootc=$(command -v bootc)
mkdir /tmp/stubs /tmp/state
PATH=/tmp/stubs:$PATH
cat >/tmp/stubs/bootc <<'STUB'
#!/bin/bash
echo "bootc $*" >>/tmp/state/calls
case "$*" in
    'status --format json') answer=status ;;
    # greenboot uses this one.
    'status --booted --json') answer=status ;;
    'upgrade --check') answer=check ;;
    upgrade)
        answer=upgrade
        [ ! -e /boot/grub2/grubenv ] || cp /boot/grub2/grubenv /tmp/state/grubenv-at-download
        # A download changes the next answer of bootc status.
        if [ -e /tmp/state/status-after-upgrade ]; then
            mv /tmp/state/status-after-upgrade /tmp/state/status
        fi ;;
    # vps-check-install uses this one. It prints nothing here.
    rollback) exit 0 ;;
    *) echo "unexpected: bootc $*" >&2; exit 99 ;;
esac
cat "/tmp/state/$answer"
exit "$(cat "/tmp/state/$answer.exit")"
STUB
chmod +x /tmp/stubs/bootc

# /boot is read-only, and only a new mount namespace can write to it. The
# container cannot mount, so grub2-editenv looks if both commands ran.
cat >/tmp/stubs/unshare <<'STUB'
#!/bin/bash
while [[ "$1" == --* ]]; do [ "$1" != --mount ] || export NEW_NAMESPACE=yes; shift; done
[ "$1" != slave ] || shift
exec "$@"
STUB
cat >/tmp/stubs/mount <<'STUB'
#!/bin/bash
[ "$NEW_NAMESPACE $*" = 'yes -o remount,rw /boot' ] || { echo "unexpected: mount $*" >&2; exit 99; }
[ "$(cat /tmp/state/remount.exit)" = 0 ] || exit 32
touch /tmp/state/writable
STUB
# The real grub2-editenv does not work on the file system of a container.
cat >/tmp/stubs/grub2-editenv <<'STUB'
#!/bin/bash
[ -e "$1" ] || { echo "no file $1" >&2; exit 1; }
[ "$2" != list ] || exec cat "$1"
rm /tmp/state/writable || { echo "/boot is read-only" >&2; exit 1; }
sed -i "/^${3%%=*}=/d" "$1"
[ "$2" != set ] || echo "$3" >>"$1"
STUB
chmod +x /tmp/stubs/*
mkdir -p /boot/grub2
echo 0 >/tmp/state/remount.exit

# answer <status|check|upgrade> <exit code>: the text comes from stdin.
answer() { cat >"/tmp/state/$1"; echo "$2" >"/tmp/state/$1.exit"; }

digest() { printf 'sha256:'; printf "$1%.0s" {1..64}; }
running=$(digest a) other=$(digest b) newest=$(digest c)
image=ghcr.io/ronaldphilipsen/vps-edge:stable

# deployment <digest> [digest of cachedUpdate]: one entry of bootc status.
deployment() {
    [ -n "$1" ] || { echo null; return; }
    jq -n --arg image "$image" --arg digest "$1" --arg cached "${2:-}" '
        def status($digest): {image: {image: $image, transport: "registry"}, version: "45.1",
            timestamp: "2026-12-28T20:00:00Z", imageDigest: $digest, architecture: "amd64"};
        {image: status($digest), cachedUpdate: (if $cached == "" then null else status($cached) end),
         incompatible: false, pinned: false, softRebootCapable: false, downloadOnly: false,
         store: "ostreeContainer", ostree: {checksum: "0", deploySerial: 0, stateroot: "default"},
         composefs: null}'
}

# status <staged> <booted> <rollback> [digest of cachedUpdate of booted]
# queued=true means that the next restart starts the image "rollback".
queued=false
status() {
    jq -n --argjson staged "$(deployment "$1")" --argjson booted "$(deployment "$2" "${4:-}")" \
        --argjson rollback "$(deployment "$3")" --argjson queued "$queued" '
        {apiVersion: "org.containers.bootc/v1", kind: "BootcHost", metadata: {name: "host"},
         spec: {image: $booted.image.image, bootOrder: "default"},
         status: {staged: $staged, booted: $booted, rollback: $rollback,
                  rollbackQueued: $queued, type: "bootcHost"}}' | answer status 0
}
SCRIPT
)

# The update program. "restart" means systemctl reboot. The program
# rpm-ostree removes the image that waits for a restart.
check "vps-update installs a new image one time, and never one that failed before" <<SCRIPT
$bootc_stub
$(cat <<'SCRIPT2'
rejected=/var/lib/vps-update/rejected
attempted=/var/lib/vps-update/attempted
metrics=/var/lib/vps-edge/metrics
cat >/tmp/stubs/rpm-ostree <<'STUB'
#!/bin/bash
echo "rpm-ostree $*" >>/tmp/state/calls
[ "$(cat /tmp/state/cleanup.exit)" = 0 ] || exit 1
jq '.status.staged = null' /tmp/state/status >/tmp/state/status.new || exit 0
mv /tmp/state/status.new /tmp/state/status
STUB
cat >/tmp/stubs/systemctl <<'STUB'
#!/bin/bash
echo "systemctl $*" >>/tmp/state/calls
cp /var/lib/vps-update/attempted /tmp/state/attempted-at-restart
cp /boot/grub2/grubenv /tmp/state/grubenv-at-restart
exit "$(cat /tmp/state/restart.exit)"
STUB
chmod +x /tmp/stubs/*
mkdir /tmp/empty

# pulled <digest>: the last image that bootc downloaded, in the real storage.
ref=ostree/container/image/docker_3A__2F__2F_ghcr_2E_io/ronaldphilipsen/vps-edge_3A_stable
pulled() {
    ostree --repo=/ostree/repo commit --branch="$ref" --tree=dir=/tmp/empty \
        --add-metadata-string=ostree.manifest-digest="$1" >/dev/null
}

no_changes() { echo "No changes in: docker://$image" | answer check 0; }
new_image() {
    answer check 0 <<EOF
Update available for: docker://$image
  Version: 45.2
  Digest: $1
Total new layers: 66    Size: 1.0 GB
Removed layers:   1     Size: 20 bytes
Added layers:     1     Size: 20 bytes
EOF
}
# download_gives <status arguments...>: bootc status after bootc upgrade.
download_gives() {
    cp /tmp/state/status /tmp/state/status-before
    status "$@"
    mv /tmp/state/status /tmp/state/status-after-upgrade
    mv /tmp/state/status-before /tmp/state/status
}

# night <description>: the next run on the same server.
night() {
    description="$1"
    echo "case: $description"
    rm -f /tmp/state/calls /tmp/state/status-after-upgrade
}
# case_of <description>: a server that runs an image without problems.
case_of() {
    night "$1"
    rm -rf /var/lib/vps-update/rejected /var/lib/vps-update/attempted
    rm -f /var/lib/vps-edge/metrics/vps-image.prom
    printf 'vps_update_last_success_timestamp_seconds 1000\nvps_update_rejected 0\n' \
        >"$metrics/vps-update.prom"
    pulled "$running"
    status '' "$running" ''
    no_changes
    answer upgrade 0 </dev/null
    echo 0 >/tmp/state/restart.exit
    echo 0 >/tmp/state/remount.exit
    echo 0 >/tmp/state/cleanup.exit
    echo boot_success=1 >/boot/grub2/grubenv
}

wrong() {
    echo "$description: $1"
    tail -n 99 /tmp/output /tmp/state/calls "$metrics"/* /var/lib/vps-update/*
    exit 1
}
metric() { sed -n "s/^$1 //p" "$metrics/vps-update.prom"; }
count() { grep -cFx "$1" /tmp/state/calls || true; }

# expect <ok|error> <restart|keep> <new|old success time> <vps_update_rejected> [removed]
expect() {
    local result=0 restarts=0 removals=0 time
    /usr/libexec/vps-update >/tmp/output 2>&1 || result=$?
    if [ "$1" = ok ]; then
        [ "$result" = 0 ] || wrong "the exit code is $result"
    else
        [ "$result" = 1 ] || wrong "the exit code is $result"
    fi
    [ -s /tmp/output ] || wrong 'there is no message'
    if [ "$2" = restart ]; then
        restarts=1
        # Without this number, GRUB starts a kernel that stops for ever.
        [ "$(cat /tmp/state/grubenv-at-restart)" = $'boot_success=1\nboot_counter=2' ] \
            || wrong 'GRUB does not count the starts of the new image'
        [ "$1" = error ] || sed -i /^boot_counter=/d /boot/grub2/grubenv
    fi
    [ "$(cat /boot/grub2/grubenv)" = boot_success=1 ] \
        || wrong 'GRUB counts, but there is no restart'
    [ "$(count 'systemctl reboot')" = "$restarts" ] || wrong "not $restarts restarts"
    time=$(metric vps_update_last_success_timestamp_seconds)
    if [ "$3" = new ]; then
        [ "$time" -ge "$start" ] || wrong 'no new success time'
    else
        [ "$time" = 1000 ] || wrong 'the success time changed'
    fi
    [ "$(metric vps_update_rejected)" = "$4" ] || wrong "vps_update_rejected is not $4"
    [ -z "${5:-}" ] || removals=1
    [ "$(count 'rpm-ostree cleanup --pending')" = "$removals" ] || wrong "not $removals removals"
    # At no time can an image wait for a restart that GRUB does not count.
    if [ "$(count 'bootc upgrade')" != 0 ]; then
        [ "$(cat /tmp/state/grubenv-at-download)" = $'boot_success=1\nboot_counter=2' ] \
            || wrong 'GRUB does not count at the time of the download'
        [ "$1 $2" = 'ok restart' ] || ! jq -e '.status.staged' /tmp/state/status >/dev/null \
            || wrong 'an image still waits for a restart'
    fi
    # Only files that node-exporter can read. No part of a file stays there.
    [ -z "$(find "$metrics" -type f ! \( -name '*.prom' -perm 0644 \))" ] || wrong "a file in $metrics"
}
downloads() { [ "$(count 'bootc upgrade')" = "$1" ] || wrong "not $1 downloads"; }
start=$(date +%s)

case_of 'no new image'
expect ok keep new 0
downloads 0
[ "$(sed -n 's/^vps_image_created_timestamp_seconds //p' "$metrics/vps-image.prom")" \
    = "$(date -d 2026-12-28T20:00:00Z +%s)" ]
runuser -u prometheus -- cat "$metrics/vps-update.prom" "$metrics/vps-image.prom" >/dev/null

# bootc itself must see the same name in the real storage as this test.
[ "$("$real_bootc" internals ostree-container image list --repo /ostree/repo)" = "docker://$image" ]

case_of 'a new image'
new_image "$newest"
download_gives "$newest" "$running" ''
expect ok restart old 0
[ "$(cat /tmp/state/attempted-at-restart)" = "$newest" ] || wrong 'the attempt is not in the file'

night 'the night after a good update'
status '' "$newest" "$running"
pulled "$newest"
no_changes
expect ok keep new 0

# With a new image each day, the newest image never runs at 04:00. The last
# update was good, so the success time must not get old.
case_of 'a new image the night after a good update'
echo "$running" >"$attempted"
new_image "$newest"
download_gives "$newest" "$running" "$other"
expect ok restart new 0

case_of 'the restart does not install the image'
new_image "$newest"
download_gives "$newest" "$running" ''
expect ok restart old 0
night 'the second night with the same image'
status '' "$running" ''
pulled "$newest"
no_changes
expect error keep old 0
downloads 0
night 'the third night with the same image'
expect error keep old 0
night 'a new image after a failed attempt'
new_image "$other"
download_gives "$other" "$running" ''
expect ok restart old 0
[ "$(cat "$attempted")" = "$other" ] || wrong 'the attempt is not in the file'

case_of 'a new image in the list'
printf '%s\n' "$other" "$newest" >"$rejected"
new_image "$newest"
expect ok keep old 1
downloads 0

case_of 'a new image after a bad one'
echo "$other" >"$rejected"
echo "$other" >"$attempted"
status '' "$running" "$other" "$other"
pulled "$other"
new_image "$newest"
download_gives "$newest" "$running" "$other"
expect ok restart old 0

case_of 'the registry changes to a bad image during the update'
echo "$other" >"$rejected"
new_image "$newest"
download_gives "$other" "$running" ''
expect ok keep old 1 removed
[ ! -e "$attempted" ] || wrong 'there is an attempt'

case_of 'the registry changes to the image of the last rollback during the update'
status '' "$running" "$other"
pulled "$other"
new_image "$newest"
download_gives "$other" "$running" "$other"
expect ok keep old 1 removed

case_of 'the registry changes to a failed attempt during the update'
echo "$other" >"$attempted"
new_image "$newest"
download_gives "$other" "$running" ''
expect error keep old 0 removed

case_of 'the registry does not answer'
answer check 1 </dev/null
expect error keep old 0

case_of 'the download fails'
new_image "$newest"
answer upgrade 1 </dev/null
expect error keep old 0
downloads 1
[ ! -e "$attempted" ] || wrong 'there is an attempt'

# bootc downloads the Towonel image after the system image. If that fails,
# the system image is there, but bootc does not install it.
night 'the night after a download that stopped halfway'
pulled "$newest"
no_changes
answer upgrade 0 </dev/null
download_gives "$newest" "$running" ''
expect ok restart old 0

case_of 'bootc upgrade gives no error, but no image waits'
new_image "$newest"
expect error keep old 0
downloads 1
[ ! -e "$attempted" ] || wrong 'there is an attempt'

case_of 'the status is wrong after the download'
new_image "$newest"
echo '{}' >/tmp/state/status-after-upgrade
expect error keep old 0 removed

case_of 'the restart command fails'
new_image "$newest"
download_gives "$newest" "$running" ''
echo 1 >/tmp/state/restart.exit
expect error restart old 0 removed
[ ! -e "$attempted" ] || wrong 'there is an attempt'
night 'the night after a restart command that failed'
echo 0 >/tmp/state/restart.exit
download_gives "$newest" "$running" ''
expect ok restart old 0

case_of '/boot cannot be writable'
new_image "$newest"
download_gives "$newest" "$running" ''
echo 1 >/tmp/state/remount.exit
expect error keep old 0
grep -F 'cannot write to /boot' /tmp/output >/dev/null || wrong 'another message'
downloads 0
[ ! -e "$attempted" ] || wrong 'there is an attempt'
night 'the night after /boot was not writable'
echo 0 >/tmp/state/remount.exit
download_gives "$newest" "$running" ''
expect ok restart old 0

case_of 'there are no variables of GRUB'
new_image "$newest"
download_gives "$newest" "$running" ''
mv /boot/grub2/grubenv /tmp/grubenv
result=0
/usr/libexec/vps-update >/tmp/output 2>&1 || result=$?
mv /tmp/grubenv /boot/grub2/grubenv
[ "$result" = 1 ] && [ "$(count 'systemctl reboot')" = 0 ] || wrong 'the server restarts'
downloads 0

case_of 'the attempt cannot be written'
new_image "$newest"
download_gives "$newest" "$running" ''
mkdir "$attempted.new"
expect error keep old 0 removed
rmdir "$attempted.new"

case_of 'the metrics cannot be written'
new_image "$newest"
download_gives "$newest" "$running" ''
mkdir "$metrics/vps-update.prom.new"
expect error keep old 0 removed
night 'the night after metrics that could not be written'
rmdir "$metrics/vps-update.prom.new"
download_gives "$newest" "$running" ''
expect ok restart old 0

# The image can still start at the next restart, so GRUB must count.
case_of 'the waiting image cannot be removed'
new_image "$newest"
download_gives "$newest" "$running" ''
mkdir "$metrics/vps-update.prom.new"
echo 1 >/tmp/state/cleanup.exit
result=0
/usr/libexec/vps-update >/tmp/output 2>&1 || result=$?
rmdir "$metrics/vps-update.prom.new"
[ "$result" = 1 ] || wrong "the exit code is $result"
[ "$(cat /boot/grub2/grubenv)" = $'boot_success=1\nboot_counter=2' ] || wrong 'GRUB does not count'
[ ! -e "$attempted" ] || wrong 'there is an attempt'

# systemd stops the program, for example because a person restarts the server.
# The second call of bootc status comes after the download.
case_of 'the program must stop after the download'
new_image "$newest"
download_gives "$newest" "$running" ''
mv /tmp/stubs/bootc /tmp/stubs/bootc-answers
cat >/tmp/stubs/bootc <<'STUB'
#!/bin/bash
if [ "$*" = 'status --format json' ] && grep -qFx 'bootc upgrade' /tmp/state/calls \
    && [ ! -e /tmp/state/stopped ]; then
    touch /tmp/state/stopped
    pkill -TERM -o -f /usr/libexec/vps-update
    sleep 1
fi
exec /tmp/stubs/bootc-answers "$@"
STUB
chmod +x /tmp/stubs/bootc
result=0
/usr/libexec/vps-update >/tmp/output 2>&1 || result=$?
mv /tmp/stubs/bootc-answers /tmp/stubs/bootc
[ -e /tmp/state/stopped ] && [ "$result" = 143 ] || wrong "the exit code is $result"
[ "$(count 'systemctl reboot')" = 0 ] || wrong 'the server restarts'
[ "$(jq .status.staged /tmp/state/status)" = null ] || wrong 'an image still waits for a restart'
[ "$(cat /boot/grub2/grubenv)" = boot_success=1 ] || wrong 'GRUB counts, but there is no restart'

case_of 'there is no success time yet'
rm "$metrics/vps-update.prom"
echo "$newest" >"$rejected"
new_image "$newest"
/usr/libexec/vps-update >/tmp/output 2>&1 || wrong 'the exit code is not 0'
[ "$(metric vps_update_rejected)" = 1 ] || wrong 'vps_update_rejected is not 1'
[ -z "$(metric vps_update_last_success_timestamp_seconds)" ] || wrong 'there is a success time'

# After a rollback, bootc prints "No changes", because the bad image is still
# the last one that it downloaded. bootc upgrade would install it again.
case_of 'the night after a rollback'
echo "$other" >"$rejected"
echo "$other" >"$attempted"
status '' "$running" "$other" "$other"
pulled "$other"
expect ok keep old 1
downloads 0

# With a kernel that does not start, no program can write to the list.
case_of 'the night after a rollback, and the image is not in the list'
status '' "$running" "$other"
pulled "$other"
expect ok keep old 1
downloads 0

case_of 'the registry goes back to the image before the running one'
status '' "$running" "$other"
new_image "$other"
download_gives "$other" "$running" "$other"
expect ok restart old 0

case_of 'the registry has the running image again'
status '' "$running" "$other"
pulled "$other"
new_image "$running"
expect ok keep new 0

case_of 'the running image is in the list, because its first start failed'
echo "$running" >"$rejected"
expect ok keep new 0

case_of 'an image waits for a restart'
status "$newest" "$running" ''
pulled "$newest"
expect ok restart old 0

case_of 'an image waits for a restart, but it is in the list'
echo "$newest" >"$rejected"
status "$newest" "$running" ''
pulled "$newest"
expect ok keep old 1 removed

case_of 'an image waits for a restart, but the server went back from it'
status "$other" "$running" "$other"
pulled "$other"
expect ok keep old 1 removed

case_of 'an image waits for a restart, but an earlier attempt failed'
echo "$newest" >"$attempted"
status "$newest" "$running" ''
pulled "$newest"
expect error keep old 0 removed

case_of 'a bad image waits, and the registry does not answer'
echo "$newest" >"$rejected"
status "$newest" "$running" ''
answer check 1 </dev/null
expect error keep old 0 removed

for text in '' '{}' '[]' 'null' 'no JSON' '{"status": {"booted": null}}' \
    '{"status": {"booted": {"image": null}}}'; do
    case_of "bootc status prints: $text"
    new_image "$newest"
    answer status 0 <<<"$text"
    expect error keep old 0
    downloads 0
done

# edit_status <description> <jq filter>
edit_status() {
    case_of "$1"
    new_image "$newest"
    status "$newest" "$running" "$other"
    jq "$2" /tmp/state/status >/tmp/edited
    answer status 0 </tmp/edited
    expect error keep old 0
    downloads 0
}
edit_status 'the running image has no digest' 'del(.status.booted.image.imageDigest)'
edit_status 'the digest is not complete' '.status.booted.image.imageDigest = "sha256:abc"'
edit_status 'the waiting image has no digest' '.status.staged.image = null'
edit_status 'the digest of the waiting image is empty' '.status.staged.image.imageDigest = ""'
edit_status 'the status has no key staged' 'del(.status.staged)'
edit_status 'the previous image has no digest' 'del(.status.rollback.image.imageDigest)'
edit_status 'the digest of the previous image is wrong' '.status.rollback.image.imageDigest = "none"'
edit_status 'the status has no key rollback' 'del(.status.rollback)'
edit_status 'the image does not come from a registry' '.status.booted.image.image.transport = "oci"'

case_of 'bootc status fails'
new_image "$newest"
status '' "$running" ''
echo 1 >/tmp/state/status.exit
expect error keep old 0

for text in '' 'Something else' "Update available for: docker://$image" \
    $'Update available for: x\n  Digest: sha256:abc'; do
    case_of "bootc upgrade --check prints: $text"
    answer check 0 <<<"$text"
    expect error keep old 0
    downloads 0
done

case_of 'the storage has no image'
ostree --repo=/ostree/repo refs --delete "$ref"
expect error keep old 0

for list in "$rejected" "$attempted"; do
    case_of "$list is not readable"
    mkdir "$list"
    new_image "$newest"
    download_gives "$newest" "$running" ''
    expect error keep old 0
done
SCRIPT2
)
SCRIPT

check "vps-reject-image adds the running image to the list once" <<SCRIPT
$bootc_stub
$(cat <<'SCRIPT2'
rejected=/var/lib/vps-update/rejected
for text in '' '{}' 'no JSON' '{"status": {"booted": {"image": null}}}' \
    '{"status": {"booted": {"image": {"imageDigest": "sha256:abc"}}}}'; do
    answer status 0 <<<"$text"
    if /usr/libexec/vps-reject-image 2>/tmp/error; then
        echo "exit code 0 with the status: $text"
        exit 1
    fi
    [ -s /tmp/error ]
    [ ! -e "$rejected" ]
done
status "$newest" "$running" "$other"
/usr/libexec/vps-reject-image
/usr/libexec/vps-reject-image
[ "$(cat "$rejected")" = "$running" ]
status '' "$other" "$running"
/usr/libexec/vps-reject-image
[ "$(cat "$rejected")" = "$running"$'\n'"$other" ]
SCRIPT2
)
SCRIPT

# If ostree cannot install the new image, greenboot must not go back from the
# image that runs.
check "greenboot goes back only from an image that is installed" <<SCRIPT
$bootc_stub
$(cat <<'SCRIPT2'
systemctl cat greenboot-healthcheck.service | grep -Fx 'ExecStartPre=-/usr/libexec/vps-check-install'
variable=greenboot_next_deployment_id
# expect <kept|removed> <digest in the variable>
expect() {
    printf 'boot_success=0\nfallback=1\n%s=%s\n' "$variable" "$2" >/boot/grub2/grubenv
    /usr/libexec/vps-check-install
    if [ "$1" = kept ]; then
        grep -Fx "$variable=$2" /boot/grub2/grubenv
    else
        [ "$(cat /boot/grub2/grubenv)" = $'boot_success=0\nfallback=1' ]
    fi
}
echo 'case: the new image runs'
status '' "$newest" "$running"
expect kept "$newest"
rollbacks() { [ "$(grep -cFx 'bootc rollback' /tmp/state/calls || true)" = "$1" ] || { echo "not $1 rollbacks"; exit 1; }; }
rollbacks 0
echo 'case: the new image does not start, and GRUB started the old one'
queued=true
status '' "$running" "$newest"
expect kept "$newest"
rollbacks 0
# After "bootc rollback", greenboot removes the variable. If the power fails
# before that, a second rollback would select the bad image again.
echo 'case: the same, but the power failed after the rollback'
queued=false
status '' "$running" "$newest"
expect removed "$newest"
rollbacks 0
# Here the boot check of the new image failed. After the power failure, GRUB
# starts the second entry, which is the new image now.
echo 'case: the power failed after the rollback, and GRUB started the new image'
queued=true
status '' "$newest" "$running"
expect kept "$newest"
rollbacks 1
queued=false
echo 'case: ostree did not install the new image'
status '' "$running" "$other"
expect removed "$newest"
echo 'case: the same, on a server with one image'
status '' "$running" ''
expect removed "$newest"
echo 'case: a normal start'
echo boot_success=0 >/boot/grub2/grubenv
: >/tmp/state/calls
/usr/libexec/vps-check-install
[ ! -s /tmp/state/calls ]
echo 'case: bootc status does not work'
for text in '' '{}' 'no JSON' "$(status '' "$running" "$newest"; jq 'del(.status.rollbackQueued)' /tmp/state/status)"; do
    printf '%s=%s\n' "$variable" "$newest" >/boot/grub2/grubenv
    answer status 0 <<<"$text"
    if /usr/libexec/vps-check-install; then echo "no error"; exit 1; fi
    grep -Fx "$variable=$newest" /boot/grub2/grubenv
done
SCRIPT2
)
SCRIPT

# greenboot runs its scripts with "bash -C" and does not use the first line.
# In a container, the real greenboot does all but the restart and rollback.
check "greenboot accepts a server that works, and rejects an image with a problem" --cap-add NET_ADMIN <<SCRIPT
$bootc_stub
$(cat <<'SCRIPT2'
status '' "$running" "$other"
rejected=/var/lib/vps-update/rejected
units=(towonel.service sshd.service NetworkManager.service)
ports=(9090 9091 8444 22)
# For each unit there is a file that says how often systemctl gives
# "activating". After that it gives "active".
cat >/tmp/stubs/systemctl <<'STUB'
#!/bin/bash
echo "systemctl $*" >>/tmp/state/calls
[ "$1" = is-active ] && [ "$#" = 2 ] || exit 99
starting=$(cat "/tmp/state/starting-$2") || exit 99
[ "$starting" = 0 ] && { echo active; exit 0; }
echo $((starting - 1)) >"/tmp/state/starting-$2"
echo activating
exit 3
STUB
# sleep does not wait, but the uptime then has 10 more seconds.
cat >/tmp/stubs/sleep <<'STUB'
#!/bin/bash
[ "$1" = 1 ] || exit 99
echo 10 >>/tmp/state/sleeps
STUB
cat >/tmp/stubs/awk <<'STUB'
#!/bin/bash
if [ "${*: -1}" = /proc/uptime ]; then
    exec /usr/bin/awk '{ sum += $1 } END { print int(sum) }' /tmp/state/sleeps /proc/uptime
fi
exec /usr/bin/awk "$@"
STUB
chmod +x /tmp/stubs/systemctl /tmp/stubs/sleep /tmp/stubs/awk

# listen <port...>: only accept connections, as programs of this server do.
listen() {
    python3 -c '
import socket, sys, time
sockets = [socket.create_server(("127.0.0.1", int(port))) for port in sys.argv[1:]]
open("/tmp/state/listening", "w")
time.sleep(600)' "$@" &
    listener=$!
    until [ -e /tmp/state/listening ]; do /usr/bin/sleep 0.1; done
    rm /tmp/state/listening
}
load_firewall() { nft -f /etc/sysconfig/nftables.conf; }
# good_server: all that the check looks at is ready.
good_server() {
    [ -z "${listener:-}" ] || { kill "$listener"; wait "$listener" || true; }
    listen "${ports[@]}"
    for unit in "${units[@]}"; do echo 0 >"/tmp/state/starting-$unit"; done
    load_firewall
    status '' "$running" "$other"
    rm -f "$rejected"
}
# greenboot_result <pass|fail>
greenboot_result() {
    local result=pass
    : >/tmp/state/sleeps
    : >/tmp/state/calls
    /usr/libexec/greenboot/greenboot health-check >/tmp/output 2>&1 || result=fail
    cat /tmp/output
    grep -F 'Container environment detected' /tmp/output
    grep -F '/check/required.d/10-edge.sh' /tmp/output
    [ "$result" = "$1" ] || { echo "greenboot: $result"; exit 1; }
    waited=$(/usr/bin/awk '{ sum += $1 } END { print sum + 0 }' /tmp/state/sleeps)
}
# fails_with <message>: the check waits for 120 seconds, not longer, and names
# only the check that failed.
fails_with() {
    greenboot_result fail
    [ "$waited" -ge 100 ]
    [ "$waited" -le 120 ]
    grep -E "The server is not ready after 12[0-9] seconds: $1\$" /tmp/output
}

echo 'case: all is ready'
good_server
greenboot_result pass
[ "$waited" = 0 ]
[ ! -e "$rejected" ]
for unit in "${units[@]}"; do
    echo "case: $unit is still starting"
    echo 10 >"/tmp/state/starting-$unit"
    greenboot_result pass
    [ "$waited" = 100 ]
done
# bootc status can be slow, so one good answer is enough.
[ "$(grep -cFx 'bootc status --format json' /tmp/state/calls)" = 1 ]

for unit in "${units[@]}"; do
    echo "case: $unit does not start"
    good_server
    echo 100000 >"/tmp/state/starting-$unit"
    fails_with "$unit is activating"
    [ "$(cat "$rejected")" = "$running" ]
done
for closed in "${ports[@]}"; do
    echo "case: port $closed is closed"
    good_server
    kill "$listener"
    wait "$listener" || true
    listen $(printf '%s\n' "${ports[@]}" | grep -vx "$closed")
    fails_with "port $closed on 127.0.0.1 is closed"
done
echo 'case: the firewall is not loaded'
good_server
nft delete table inet vps_edge
fails_with 'the firewall table vps_edge is not loaded'
for text in '' '{}' 'no JSON' '{"status": {"booted": {"image": null}}}' \
    '{"status": {"booted": {"image": {"imageDigest": "sha256:abc"}}}}'; do
    echo "case: bootc status prints: $text"
    good_server
    answer status 0 <<<"$text"
    fails_with 'bootc status has no digest of the running image'
done
echo 'case: two problems'
good_server
nft delete table inet vps_edge
echo 100000 >/tmp/state/starting-sshd.service
fails_with 'sshd.service is activating, the firewall table vps_edge is not loaded'
# greenboot tries the same image more than once.
greenboot_result fail
[ "$(cat "$rejected")" = "$running" ]
SCRIPT2
)
SCRIPT

# The collector. systemd cannot run in the containers of the CI, because they
# cannot write cgroups. So the test starts the real journal, and it starts the
# programs of otelcol.service with the command, the user, the groups and the
# environment that systemd reads from the unit. The VM test covers the rest.
#
# These functions run in a container. "home" is the receiver at home: the same
# program, which writes all data to a file and refuses a wrong token.
telemetry_options=(--init --cap-add SYS_ADMIN --security-opt apparmor=unconfined --security-opt label=disable)
telemetry=$(cat <<'SCRIPT'
unit=/tmp/otelcol.unit
config=/usr/share/vps-edge/otelcol.yaml
if [ ! -e "$unit" ]; then
    mkdir -p /run/systemd/journal /run/log/journal /tmp/stubs
    systemd-machine-id-setup 2>/dev/null
    runuser -u admin -- /usr/lib/systemd/systemd --test --system --unit=otelcol.service 2>/dev/null \
        | awk '$1 == "→" && $2 == "Unit" { found = ($3 == "otelcol.service:") } found' >"$unit"
    systemd-tmpfiles --create --prefix=/var/lib --prefix=/etc/vps-edge --prefix=/run/log 2>/dev/null
    # journald reads the unit of a line from the cgroup, which does not work
    # here. This program only adds that field, from the name of the sender. The
    # VM test covers the real field. If the collector stops jq, journalctl
    # stops too.
    cat >/tmp/stubs/journalctl <<'STUB'
#!/bin/bash
exec jq -c --unbuffered '._SYSTEMD_UNIT = (.SYSLOG_IDENTIFIER // "none"
    | if startswith("otelcol-") then "otelcol" else . end) + ".service"' \
    < <(exec setpriv --pdeathsig KILL /usr/bin/journalctl "$@")
STUB
    chmod +x /tmp/stubs/journalctl
fi
# property <name>: one value of the unit
property() { sed -n "s/^[[:space:]]*$1: //p" "$unit"; }
for folder in $(property StateDirectory); do
    install -d -m "$(property StateDirectoryMode)" -o "$(property User)" -g "$(property Group)" "/var/lib/$folder"
done

# run_line <ExecStart|ExecStopPost>: run this line of the unit.
run_line() {
    local command groups environment
    command=$(awk -v name="$1:" 'found { sub(/.*Command Line: /, ""); print; exit } $2 == name { found = 1 }' "$unit")
    [ -n "$command" ] || { echo "the unit has no $1"; return 1; }
    groups=$(getent group $(property Group) $(property SupplementaryGroups) | cut -d: -f3 | paste -sd,)
    mapfile -t environment < <(property Environment)
    PATH=/tmp/stubs:$PATH systemd-cat -t "$(basename "${command%% *}")" \
        setpriv --reuid="$(property User)" --regid="$(property Group)" --groups="$groups" \
        --bounding-set=-all --inh-caps=-all --no-new-privs env "${environment[@]}" $command
}
start_collector() { run_line ExecStart </dev/null >/dev/null 2>&1 & }
collector_runs() { pgrep -x -u "$(property User)" otelcol-contrib >/dev/null; }
stop_collector() {
    pkill -x -u "$(property User)" otelcol-contrib
    for _ in $(seq 150); do collector_runs || return 0; sleep 0.2; done
    echo "the collector does not stop"
    return 1
}

# boot: start the journal, with a new boot ID.
boot() {
    local id
    if pkill -x systemd-journal; then
        while pgrep -x systemd-journal >/dev/null; do sleep 0.1; done
        umount /proc/sys/kernel/random/boot_id
    fi
    id=$(mktemp)
    uuidgen >"$id"
    chmod 0644 "$id"
    mount --bind "$id" /proc/sys/kernel/random/boot_id
    /usr/lib/systemd/systemd-journald </dev/null >/dev/null 2>&1 &
    until systemd-cat true 2>/dev/null; do sleep 0.1; done
}
# write_log <priority> <text>
write_log() { systemd-cat -t edge-test -p "$1" echo "$2"; }

token_file=/tmp/token
[ -e "$token_file" ] || (umask 077; openssl rand -hex 32 >"$token_file")
start_home() {
    CONFIG=$(cat <<'CONFIG'
extensions:
  bearertokenauth:
    filename: /tmp/token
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
  telemetry: {metrics: {level: none}}
CONFIG
    ) otelcol-contrib --config=env:CONFIG </dev/null >>/tmp/home.log 2>&1 &
}
stop_home() {
    pkill -x -u root otelcol-contrib
    while pgrep -x -u root otelcol-contrib >/dev/null; do sleep 0.1; done
}

# change <old> <new>: change the configuration for the test.
change() {
    grep -Fq -- "$1" "$config" || { echo "the configuration has no: $1"; return 1; }
    sed -i "s|$1|$2|" "$config"
}
# The real configuration with another address, and a scrape each 2 seconds.
prepare() {
    change https://otlp.rphilipsen.nl http://127.0.0.1:4319
    change 'scrape_interval: 60s' 'scrape_interval: 2s'
    cat "$token_file" >/etc/vps-edge/otlp-token
}

# received <jq filter>: run the filter with these functions:
# logs, metrics and spans give one object for each item that arrived.
received() {
    jq -nc '
        def attributes: map({key, value: (.value | to_entries[0].value)}) | from_entries;
        [inputs] as $all
        | def resources: $all[] | (.resourceLogs, .resourceMetrics, .resourceSpans)[]?
            | .resource.attributes | attributes;
          def logs: $all[].resourceLogs[]? | (.resource.attributes | attributes) as $resource
            | .scopeLogs[].logRecords[] | {$resource, attributes: ((.attributes // []) | attributes),
                severity: .severityNumber, body: (.body | to_entries[0].value | tostring)};
          def metrics: $all[].resourceMetrics[]? | (.resource.attributes | attributes) as $resource
            | .scopeMetrics[].metrics[] | .name as $name | (.gauge // .sum // empty).dataPoints[]
            | {$resource, $name, attributes: ((.attributes // []) | attributes),
                value: (.asDouble // .asInt), time: (.timeUnixNano | tonumber / 1e9)};
          def spans: $all[].resourceSpans[]? | (.resource.attributes | attributes) as $resource
            | .scopeSpans[].spans[] | {$resource, name, attributes: ((.attributes // []) | attributes)};
        '"$1" /tmp/received.json
}
# arrives <description> <jq filter that gives true>
arrives() {
    for _ in $(seq 90); do
        # The last line of the file can be incomplete, so an error is normal.
        if [ "$(received "$2" 2>/dev/null)" = true ]; then return; fi
        sleep 1
    done
    echo "this does not arrive at home: $1"
    # Without the lines of the stack traces.
    journalctl --no-pager -o cat -t otelcol-contrib | grep '^20' | cut -c1-700 | tail -n 10
    tail -n 5 /tmp/home.log
    return 1
}
# own_metric <name>: the sum of a metric of the collector itself
own_metric() {
    curl -s http://127.0.0.1:8888/metrics | awk -v name="$1" 'index($1, name) == 1 { sum += $2 } END { printf "%d\n", sum }'
}
SCRIPT
)

check "otelcol.service has its limits and does not wait for the network" <<SCRIPT
$telemetry
$(cat <<'SCRIPT2'
while IFS= read -r line; do
    grep -Fxq $'\t\t'"$line" "$unit" || { echo "the unit has no: $line"; exit 1; }
done <<'LINES'
ConditionFileNotEmpty: /etc/vps-edge/otlp-token untested
User: otelcol
Group: otelcol
SupplementaryGroups: systemd-journal
CapabilityBoundingSet: 
ProtectSystem: strict
ProtectHome: yes
PrivateDevices: yes
StateDirectoryMode: 0700
Restart: always
RestartSec: 5s
TimeoutStopSec: 1min 30s
MemoryMax: 268435456
CPUQuotaPerSecSec: 500ms
Before: towonel.service (origin-file)
LINES
# systemd does not print these two.
systemctl cat otelcol.service >/tmp/messages
grep -Fx 'NoNewPrivileges=true' /tmp/messages
grep -Fx 'StartLimitIntervalSec=0' /tmp/messages
if grep -i network "$unit" | grep -v PrivateNetwork; then exit 1; fi
SCRIPT2
)
SCRIPT

# The next checks take long, so they run at the same time as the others.
# background <name> [docker run options...]: run "check" with the script from
# stdin. finish_background waits for all of them.
background_files=$(mktemp -d)
background_jobs=()
background() {
    local name="$1" script
    shift
    script=$(cat)
    containers+=("vps-edge-test-$$-${#background_jobs[@]}")
    check "$name" --name "${containers[-1]}" "$@" <<<"$script" \
        >"$background_files/${#background_jobs[@]}" 2>&1 &
    background_jobs+=("$!")
}
# background_program <command...>: the same for a program on this side.
background_program() {
    "$@" >"$background_files/${#background_jobs[@]}" 2>&1 &
    background_jobs+=("$!")
}
finish_background() {
    local i result=0
    for i in "${!background_jobs[@]}"; do
        wait "${background_jobs[i]}" || result=1
        cat "$background_files/$i"
    done
    rm -r "${background_files:?}"
    return "$result"
}

# The test of keys.sh starts its own containers and removes them.
background_program "$APP_DIR/scripts/test-keys.sh" "$IMAGE"

background "the collector recovers from damaged files, and keeps good ones" \
    --network none "${telemetry_options[@]}" <<SCRIPT
$telemetry
$(cat <<'SCRIPT2'
queue=/var/lib/otelcol/queue
position=/var/lib/otelcol/position
boot
prepare
# Fill the storage, and keep a copy. Nothing receives the data.
start_collector
for i in $(seq 20); do write_log info "line $i"; sleep 0.2; done
stop_collector
cp -a /var/lib/otelcol /tmp/good
# The trial must open the same files as the collector.
names=$(cd /var/lib/otelcol && find . -type f | sort)
[ "$(wc -l <<<"$names")" = 4 ]

# repair_case <description> <expected: none, queue, position or both>: run the
# program after a failure, and look at which files it removed.
repair_case() {
    local before after removed=none seconds=$SECONDS
    echo "case: $1"
    # Two cases can be in the same second, so look for the new lines by position.
    before=$(journalctl --no-pager -n 1 -o cat --show-cursor | sed -n 's/^-- cursor: //p')
    SERVICE_RESULT=${result:-exit-code} run_line ExecStopPost
    [ $((SECONDS - seconds)) -lt 60 ]
    [ -n "$(ls "$queue")" ] || removed=queue
    if [ -z "$(ls "$position")" ]; then
        [ "$removed" = none ] && removed=position || removed=both
    fi
    after=$(journalctl --no-pager -o cat -t otelcol-repair --after-cursor="$before")
    echo "$after"
    [ "$removed" = "$2" ] || { echo "removed: $removed"; exit 1; }
    if [ "$2" != none ]; then
        grep -F damaged <<<"$after"
    elif grep damaged <<<"$after"; then
        echo "a message about a file that is not damaged"
        exit 1
    fi
    # No copy and no folder of the trial stays there.
    [ "$(ls /var/lib/otelcol)" = $'position\nqueue' ]
}
good_storage() {
    rm -rf /var/lib/otelcol/queue /var/lib/otelcol/position
    cp -a /tmp/good/. /var/lib/otelcol/
}
same_as_before() { diff <(cd "$1" && find . -type f | sort) <(cd "$2" && find . -type f | sort); }
# Only the first page stays, so the damage never depends on the data.
cut_files() { truncate -s 4096 "$1"/*; }
random_pages() {
    for file in "$1"/*; do
        dd if=/dev/urandom of="$file" bs=4096 seek=2 count=$(($(stat -c %s "$file") / 4096 - 2)) conv=notrunc status=none
    done
}
starts_again() {
    start_collector
    sleep 5
    collector_runs || { echo "the collector does not run"; journalctl --no-pager -t otelcol-contrib -n 5 -o cat; exit 1; }
    [ "$(cd /var/lib/otelcol && find . -type f | sort)" = "$names" ]
    stop_collector
}

result=success repair_case 'a normal stop' none
# During a trial no port is open, and the token is not readable.
chmod 0 /etc/vps-edge/otlp-token
(sleep 4; ss -Hlntu >/tmp/ports; pgrep -a -x otelcol-contrib >/tmp/trial) &
repair_case 'an error that has another cause' none
wait $! || true
grep -F otelcol-trial.yaml /tmp/trial
[ ! -s /tmp/ports ] || { cat /tmp/ports; exit 1; }
systemd-tmpfiles --create --prefix=/etc/vps-edge 2>/dev/null
same_as_before /tmp/good /var/lib/otelcol

# A wrong configuration stops the collector, but the storage is good.
good_storage
cp "$config" /tmp/config
echo 'wrong: true' >>"$config"
if run_line ExecStart; then echo "the collector accepts a wrong configuration"; exit 1; fi
repair_case 'a wrong configuration' none
same_as_before /tmp/good /var/lib/otelcol
cat /tmp/config >"$config"

good_storage; cut_files "$queue"
repair_case 'a queue that is cut' queue
starts_again
good_storage; random_pages "$queue"
repair_case 'a queue with random pages' queue
good_storage; cut_files "$position"
repair_case 'a position that is cut' position
good_storage; random_pages "$position"
repair_case 'a position with random pages' position
starts_again
good_storage; cut_files "$queue"; random_pages "$position"
repair_case 'both are damaged' both

good_storage; cut_files "$queue"
cp /usr/bin/otelcol-contrib /tmp/program
# A new file, because Linux does not permit a write to a program that still runs.
rm /usr/bin/otelcol-contrib
printf '#!/bin/bash\nexit 1\n' >/usr/bin/otelcol-contrib
chmod 755 /usr/bin/otelcol-contrib
repair_case 'the program does not work' none
rm /usr/bin/otelcol-contrib
repair_case 'there is no program' none
SCRIPT2
)
SCRIPT

background "a full queue does not stop the collector, and the journal keeps the lines" \
    --network none "${telemetry_options[@]}" <<SCRIPT
$telemetry
$(cat <<'SCRIPT2'
boot
prepare
# The queue is 40 percent of the file, as in the real configuration. A small
# file doubles its size when it grows, so the limit must be a power of two. A
# file of 1 MB is too small, because one item has 100 lines.
limit=8388608
change 'max_size: 333000000' "max_size: $limit"
change 'queue_size: 130000000' 'queue_size: 3355000'
change 'min_size: 1000000' 'min_size: 50000'
change 'max_size: 2000000' 'max_size: 100000'
prometheus-node-exporter --web.listen-address=127.0.0.1:9100 </dev/null >/dev/null 2>&1 &
start_home
start_collector
arrives "a metric before the queue is full" 'any(metrics; .name == "node_load1")'
stop_home
seq -f 'line-%05g' 6000 | awk '{ printf "%s %01000d\n", $1, 0 }' | systemd-cat -t edge-test
full() { [ "$(own_metric otelcol_exporter_enqueue_failed_metric_points)" -gt 0 ] \
    && [ "$(own_metric 'otelcol_exporter_queue_size{data_type="logs"')" -gt 3000000 ]; }
for _ in $(seq 120); do ! full || break; sleep 1; done
full || { echo "the queue is not full"; exit 1; }
sleep 5
collector_runs
largest=$(stat -c %s /var/lib/otelcol/queue/* | sort -n | tail -n 1)
[ "$largest" -le "$limit" ] || { echo "a file has $largest bytes"; exit 1; }
# A restart in this state. The collector has up to 100 lines in memory while it
# waits for space in the queue, and only those get lost.
stop_collector
start_collector
sleep 3
write_log info after-full
start_home
back=$(date +%s)
arrives "a new line" 'any(logs; .body == "after-full")'
arrives "all other lines" '[logs | .body | select(startswith("line-"))[:10]] | unique | length >= 5900'
arrives "a new metric" "any(metrics; .name == \"node_load1\" and .time > $((back + 5)))"
collector_runs
# The queue was full before the file. If not, the collector drops data.
if journalctl --no-pager -o cat -t otelcol-contrib | grep -F 'run out of available space'; then exit 1; fi
SCRIPT2
)
SCRIPT

# Read the settings of the Quadlet and turn them into options for docker.
# An unknown line stops the test. So nobody can change the limits in the
# Quadlet without a change here.
quadlet=$(docker run --rm "$IMAGE" cat /usr/share/containers/systemd/towonel.container) \
    || fail "the image has a Quadlet for Towonel"
towonel_image=""
options=()
section=""
while IFS= read -r line; do
    case "$line" in
        '' | '#'*) continue ;;
        '['*) section="$line"; continue ;;
    esac
    [ "$section" = '[Container]' ] || continue
    value="${line#*=}"
    case "$line" in
        Image=*) towonel_image="$value" ;;
        User=*) options+=(--user "$value") ;;
        ReadOnly=true) options+=(--read-only) ;;
        DropCapability=*) options+=(--cap-drop "$value") ;;
        AddCapability=*) options+=(--cap-add "$value") ;;
        StopTimeout=*) options+=(--stop-timeout "$value") ;;
        NoNewPrivileges=true) options+=(--security-opt no-new-privileges) ;;
        Environment=*) options+=(--env "$value") ;;
        # The test has its own volumes, network and variables.
        Volume=/var/lib/towonel:/data:Z) ;;
        Volume=/usr/share/vps-edge/Caddyfile:/etc/caddy/Caddyfile:ro) ;;
        EnvironmentFile=/etc/vps-edge/towonel.env) ;;
        Network=host) ;;
        # These lines have no effect on the program in the container.
        ContainerName=* | GlobalArgs=--storage-opt=additionalimagestore=/usr/lib/bootc/storage) ;;
        *) fail "test.sh does not know this line of the Quadlet: $line" ;;
    esac
done <<<"$quadlet"
[ -n "$towonel_image" ] || fail "the Quadlet has an image"

caddyfile=$(docker run --rm "$IMAGE" cat /usr/share/vps-edge/Caddyfile) \
    || fail "the image has a Caddyfile"

# adapt_caddyfile [docker run options...]: print the real Caddyfile as JSON,
# and make sure that Caddy accepts it. This does not ask for a certificate.
adapt_caddyfile() {
    docker run --rm -i --network none "$@" --entrypoint bash "$towonel_image" -euo pipefail -c '
        cat >/tmp/Caddyfile
        caddy validate --config /tmp/Caddyfile --adapter caddyfile >/tmp/log 2>&1 || { cat /tmp/log >&2; exit 1; }
        caddy adapt --config /tmp/Caddyfile --adapter caddyfile 2>/dev/null' <<<"$caddyfile"
}

letsencrypt='"ca":"https://acme-v02.api.letsencrypt.org/directory"'
for setting in 'UNUSED=' 'ACME_DIRECTORY='; do
    config=$(adapt_caddyfile --env "$setting") || fail "Caddy accepts the Caddyfile with $setting"
    grep -Fq "$letsencrypt" <<<"$config" || fail "the default ACME server is Let's Encrypt with $setting"
    grep -Fq '"http":{"disabled":true}' <<<"$config" || fail "the ACME HTTP challenge is off"
    ! grep -Fq '"email"' <<<"$config" || fail "the Caddyfile has no email address"
done
config=$(adapt_caddyfile --env ACME_DIRECTORY=https://acme.invalid/directory) \
    || fail "Caddy accepts another ACME server"
grep -Fq '"ca":"https://acme.invalid/directory"' <<<"$config" \
    || fail "ACME_DIRECTORY sets the ACME server"
! grep -Fq letsencrypt <<<"$config" || fail "ACME_DIRECTORY replaces Let's Encrypt"
echo "ok: Caddy accepts the Caddyfile, and ACME_DIRECTORY sets the ACME server"

# The same Caddyfile with certificates from Caddy itself.
test_caddyfile=$(sed '/issuer acme {/,/^[[:space:]]*}$/c\issuer internal' <<<"$caddyfile")
grep -Fq 'issuer internal' <<<"$test_caddyfile" || fail "the test replaces the ACME issuer"
! grep -Fq 'issuer acme' <<<"$test_caddyfile" || fail "the test replaces every ACME issuer"

# make_edge [docker run options...]: start Towonel and Caddy with the Caddyfile
# from stdin. /etc/caddy/ca.pem has the text of the variable acme_ca. The
# variable edge is the container.
acme_ca=""
make_edge() {
    local data config
    # The volumes need a name. Podman removes a volume without a name together
    # with the first container that used it.
    data="vps-edge-test-$$-${#volumes[@]}-data"
    config="vps-edge-test-$$-${#volumes[@]}-config"
    volumes+=("$data" "$config")
    docker run --rm -i --network none --user 0 -v "$config:/etc/caddy" --env "CA=$acme_ca" \
        --entrypoint sh "$towonel_image" -c 'cat >/etc/caddy/Caddyfile; echo "$CA" >/etc/caddy/ca.pem'
    edge=$(docker run -d "${options[@]}" "$@" -v "$data:/data" \
        -v "$config:/etc/caddy:ro" "$towonel_image")
    containers+=("$edge")
}

# start_edge: the same, and wait until the hub answers.
start_edge() {
    make_edge --network none <<<"$test_caddyfile"
    for _ in $(seq 60); do
        if [ "$(status /v1/health)" = 200 ]; then
            return
        fi
        [ "$(docker inspect -f '{{.State.Running}}' "$edge")" = true ] || break
        sleep 1
    done
    docker logs "$edge" 2>&1 | grep -v migration >&2
    fail "Towonel and Caddy start"
}

# The checks below use grep without -q. With -q, grep stops at the first match,
# and then the program before the pipe can fail.
#
# request <path> [curl options...]: send a request to the hub name on port 443.
request() {
    local path="$1"
    shift
    docker exec "$edge" curl -s --max-time 10 --path-as-is \
        --cacert /data/caddy/pki/authorities/local/root.crt \
        --resolve hub.rphilipsen.nl:443:127.0.0.1 "$@" "https://hub.rphilipsen.nl$path"
}

status() {
    local path="$1"
    shift
    request "$path" -o /dev/null -w '%{http_code}' "$@" || true
}

# expect <status> <path> [curl options...]
expect() {
    local want="$1" got
    shift
    got=$(status "$@")
    [ "$got" = "$want" ] || { docker logs --tail 20 "$edge" >&2; fail "$1 gives $got, not $want"; }
}

# Caddy adds the header Via to each answer that comes from Towonel.
expect_hub() {
    expect "$@"
    shift
    request "$1" -o /dev/null -D - "${@:2}" | grep -i '^via:.*caddy' >/dev/null || fail "$1 reaches the hub"
}

expect_blocked() {
    expect 404 "$1"
    ! request "$1" -o /dev/null -D - | grep -i '^via:' >/dev/null || fail "$1 does not reach the hub"
}

# The first certificate, with the real Caddyfile. Pebble is an ACME server for
# tests. It connects to port 443 for the TLS-ALPN challenge, so this also tests
# the split of that port. Renovate does not update this image.
pebble_image=ghcr.io/letsencrypt/pebble:2.10.3@sha256:0c81f05db371f436c97fb894bd6d2ab8fc9c8e2ce40f8bef8a8e15941bcd75ef
pebble=$(docker create --network none --add-host hub.rphilipsen.nl:127.0.0.1 --env PEBBLE_VA_NOSLEEP=1 \
    "$pebble_image" -config /pebble.json)
containers+=("$pebble")
pebble_config='{"pebble": {"listenAddress": "127.0.0.1:14000", "managementListenAddress": "127.0.0.1:15000",
    "certificate": "test/certs/localhost/cert.pem", "privateKey": "test/certs/localhost/key.pem",
    "httpPort": 80, "tlsPort": 443}}'
docker run --rm -i "$IMAGE" bash -c 'cat >/tmp/pebble.json; tar -cC /tmp pebble.json' <<<"$pebble_config" \
    | docker cp - "$pebble:/"
acme_ca=$(docker cp "$pebble:/test/certs/pebble.minica.pem" - | tar -xO)
docker start "$pebble" >/dev/null
# Pebble must answer before Caddy starts, because Caddy waits a minute after a
# request that failed.
docker run --rm --network "container:$pebble" "$IMAGE" \
    curl -sk --retry 30 --retry-connrefused --retry-delay 1 -o /dev/null https://127.0.0.1:14000/dir \
    || fail "the ACME test server starts"
make_edge --network "container:$pebble" --env ACME_DIRECTORY=https://127.0.0.1:14000/dir \
    --env SSL_CERT_FILE=/etc/caddy/ca.pem <<<"$caddyfile"
docker exec "$edge" bash -c '
    root=/data/acme-root.pem
    curl -sf --cacert /etc/caddy/ca.pem -o "$root" https://127.0.0.1:15000/roots/0 || exit 1
    for ((i = 0; i < 60; i++)); do
        status=$(curl -s --max-time 5 --cacert "$root" --resolve hub.rphilipsen.nl:443:127.0.0.1 \
            -o /dev/null -w "%{http_code}" https://hub.rphilipsen.nl/v1/health)
        [ "$status" != 200 ] || exit 0
        sleep 0.5
    done
    exit 1' || { docker logs --tail 20 "$pebble" >&2; docker logs --tail 20 "$edge" >&2; fail "Caddy gets a certificate"; }
echo "ok: Caddy gets its first certificate through port 443"
docker rm -f "$edge" >/dev/null
docker rm -f "$pebble" >/dev/null
acme_ca=""

start_edge
echo "ok: Towonel and Caddy start with the limits of the Quadlet and without a network"

tenant=$(printf 'ab%.0s' {1..32})
expect_hub 200 /v1/health
expect_hub 405 /v1/bootstrap
expect_hub 405 /v1/agent/refresh
expect_hub 405 /v1/entries
expect_hub 405 "/v1/tenants/$tenant/entries" -X POST
expect_hub 200 '/v1/health?x=1'
expect_hub 405 '/v1/entries?x=1'
expect_hub 405 "/v1/tenants/$tenant/entries?since=/v1/invites" -X POST
for path in / /v1 /v1/invites /v1/edges /v1/readyz /v1/acme/account /v1/users \
    /v1/tenants/x "/v1/tenants/$tenant" "/v1/tenants/$tenant/ports" \
    "/v1/tenants/$tenant/entries/x" "/v1/tenants/$tenant/entries/" \
    "/v1/tenants/$tenant/ports/../entries" "/v1/tenants/$tenant%2Fports/entries" \
    "/v1/tenants/$tenant%2Fentries" "/v1/tenants/$tenant%2fentries" /v1%2Fentries \
    /v1/%65ntries /v1/%68ealth '/v1/invites?/v1/entries' '/v1/invites?/v1/health' \
    /v1/health/x /v1/health/ //v1/health /v1/invites/../health /v1/bootstrap/x \
    /v1/agent /v1/agent/refresh/x /v1/entries/x \
    /metrics /metrics/edge /metrics/hub /metrics/node; do
    expect_blocked "$path"
done
echo "ok: agents can reach the hub, and all other hub paths are blocked"

# rejected_names: how many connections Towonel closed because no agent serves
# the name. Towonel has no such line before the first one.
rejected_names() {
    docker exec "$edge" curl -sf --max-time 10 http://127.0.0.1:9090/metrics | awk '
        $1 == "towonel_edge_connections_rejected_prepare_total{reason=\"no_route\"}" { count = $2 }
        END { print count + 0 }'
}

# No agent serves this name. Towonel must close the connection.
before=$(rejected_names)
result=0
docker exec "$edge" curl -sk --max-time 10 -o /dev/null \
    --resolve other.rphilipsen.nl:443:127.0.0.1 https://other.rphilipsen.nl/ || result=$?
# 35: the TLS handshake failed. 56: the connection closed.
case "$result" in
    35 | 56) ;;
    *) fail "an unknown name closes the TLS connection, but curl gives $result" ;;
esac
after=$(rejected_names)
[ "$after" -eq $((before + 1)) ] \
    || fail "Towonel counts the unknown name: $before before, $after after"
expect_hub 200 /v1/health
echo "ok: an unknown name closes the connection, and the hub keeps running"

# Run the program of prometheus-node-exporter.service next to Caddy.
exporter=$(docker run -d --network "container:$edge" "$IMAGE" bash -euo pipefail -c '
    systemd-tmpfiles --create --prefix=/var/lib
    {
        echo "vps_update_last_success_timestamp_seconds 1000"
        # The container does not have the file systems of the server.
        for folder in /boot /etc /sysroot /sysroot/ostree/deploy/default/var /tmp /var; do
            echo "node_filesystem_test_bytes{mountpoint=\"$folder\"} 1"
        done
    } >/var/lib/vps-edge/metrics/test.prom
    command=$(systemctl cat prometheus-node-exporter.service | sed -n "s/^ExecStart=//p" | tail -n 1)
    exec runuser -u prometheus -- $command')
containers+=("$exporter")

# expect_metric <port> <pattern>: a program on this server can read the metric.
expect_metric() {
    docker exec "$edge" curl -sf --max-time 10 --retry 10 --retry-connrefused \
        "http://127.0.0.1:$1/metrics" | grep "$2" >/dev/null \
        || fail "port $1 has a metric with the pattern $2"
}
expect_metric 9090 '^towonel_edge_'
expect_metric 9091 '^towonel_hub_'
expect_metric 9100 '^vps_update_last_success_timestamp_seconds 1000$'
echo "ok: the metrics are on the loopback ports"

# The times of the tunnel and the certificate. The container has the network of
# Towonel, and no tunnel, so "wg" is not real.
docker run --rm -i --network "container:$edge" "$IMAGE" bash -euo pipefail -s <<'SCRIPT' \
    || fail "vps-metrics writes the times of the tunnel and the certificate"
systemd-tmpfiles --create --prefix=/var/lib
mkdir /tmp/stubs
# expect <handshake>: run the program and compare the file with the values.
expect() {
    PATH=/tmp/stubs:$PATH /usr/libexec/vps-metrics
    cat "$file"
    [ "$(stat -c '%U %a' "$file")" = 'root 644' ]
    [ "$(ls /var/lib/vps-edge/metrics)" = vps-metrics.prom ]
    grep -Fx "vps_home_tunnel_last_handshake_timestamp_seconds $1" "$file"
    expiry=$(sed -n 's/^vps_hub_certificate_expiry_timestamp_seconds //p' "$file")
}
file=/var/lib/vps-edge/metrics/vps-metrics.prom
printf '#!/bin/bash\n[ "$*" = "show wg-home latest-handshakes" ] && printf "key=\\t1700000000\\n"\n' >/tmp/stubs/wg
chmod +x /tmp/stubs/wg
expect 1700000000
# Caddy makes this certificate itself, for 12 hours.
[ "$expiry" -gt "$(date +%s)" ]
[ "$expiry" -le "$(($(date +%s) + 86400))" ]
printf '#!/bin/bash\nexit 1\n' >/tmp/stubs/wg
expect 0
# Nothing listens on this port.
sed 's/127.0.0.1:443/127.0.0.1:1/' /usr/libexec/vps-metrics >/tmp/vps-metrics
grep -F 127.0.0.1:1 /tmp/vps-metrics
bash /tmp/vps-metrics
grep -Fx 'vps_hub_certificate_expiry_timestamp_seconds 0' "$file"
SCRIPT
echo "ok: vps-metrics writes the times of the tunnel and the certificate"

# This container has the network of Towonel, so it has the same loopback.
system=$(docker run -d --network "container:$edge" "${telemetry_options[@]}" "$IMAGE" sleep infinity)
containers+=("$system")
# in_system: run the script from stdin with the functions above.
in_system() {
    { echo "$explain"; echo "$telemetry"; cat; } | docker exec -i "$system" bash -euo pipefail -s
}

in_system <<'SCRIPT' || fail "the collector sends metrics and the journal"
boot
prepare
start_home
start_collector
arrives "the metric of the node exporter" 'any(metrics; .name == "node_load1"
    and .attributes.job == "node-exporter" and .attributes.instance == "vps-edge")'
arrives "the metric of the updates" 'any(metrics; .name == "vps_update_last_success_timestamp_seconds"
    and .value == 1000 and .attributes.job == "node-exporter" and .attributes.instance == "vps-edge")'
arrives "the disk as /, and /tmp" '[metrics | select(.name == "node_filesystem_test_bytes")
    | .attributes.mountpoint] | unique == ["/", "/tmp"]'
arrives "a metric of the edge" 'any(metrics; .name | startswith("towonel_edge_"))'
arrives "a metric of the hub" 'any(metrics; .name | startswith("towonel_hub_"))'
arrives "the queue size of the collector" 'any(metrics; .name == "otelcol_exporter_queue_size")'
# "merge: true" in the configuration, for the lines from before a restart.
pgrep -a -x journalctl | grep -F -e ' --merge' || { echo "journalctl runs without --merge"; exit 1; }

write_log info "test-info"
write_log err "test-error"
arrives "an info line of the journal" 'any(logs; .body == "test-info" and .severity == 9
    and .attributes["systemd.unit"] == "edge-test.service" and .attributes["syslog.identifier"] == "edge-test")'
arrives "an error line of the journal" 'any(logs; .body == "test-error" and .severity == 17)'
SCRIPT
echo "ok: the metrics and the lines of the journal arrive at home with the token"

# One connection with an unknown name, and one that gives a line in the log.
docker exec "$edge" curl -sk --max-time 10 -o /dev/null \
    --resolve other.rphilipsen.nl:443:127.0.0.1 https://other.rphilipsen.nl/ || true
docker exec "$edge" bash -c 'echo no-proxy-header >/dev/tcp/127.0.0.1/4443'
in_system <<'SCRIPT' || fail "the collector sends the traces and logs of Towonel"
arrives "the span of the connection" 'any(spans; .name == "conn" and .resource["service.name"] == "towonel")'
arrives "a log line of Towonel" 'any(logs; .body | contains("sent invalid PROXY v2 header"))'
SCRIPT
echo "ok: the traces and logs of Towonel arrive"

# On the server, Podman writes the output of the container to the journal: the
# standard output (Towonel) as info, and the standard error (Caddy) as error.
docker logs "$edge" 2>/dev/null | docker exec -i "$system" sh -c 'cat >/tmp/towonel.log'
docker logs "$edge" 2>&1 >/dev/null | docker exec -i "$system" sh -c 'cat >/tmp/caddy.log'
in_system <<'SCRIPT' || fail "the lines of Towonel arrive once, and the lines of Caddy and of a crash too"
warning='sent invalid PROXY v2 header'
grep -Fc "$warning" /tmp/towonel.log
grep -Fc 'serving initial configuration' /tmp/caddy.log
systemd-cat -t towonel -p info cat /tmp/towonel.log
systemd-cat -t towonel -p err cat /tmp/caddy.log
systemd-cat -t towonel -p err echo "thread main panicked"
systemd-cat -t otelcol-repair -p info echo "line of the repair program"
arrives "a line that is not JSON" 'any(logs; .body == "thread main panicked" and .severity == 17)'
arrives "a line of the repair program" 'any(logs; .body == "line of the repair program")'
[ "$(received "[logs | select(.body | contains(\"$warning\"))] | length")" = 1 ]
[ "$(received '[logs | select(.body | contains("serving initial configuration")) | .severity]')" = '[9]' ]
[ "$(received 'all(resources; .["host.name"] == "vps-edge" and .["service.namespace"] == "vps-edge")')" = true ]
messages=$(journalctl --no-pager -o cat -t otelcol-contrib)
[ -z "$messages" ] || { echo "the collector gives warnings: $messages"; exit 1; }
SCRIPT
echo "ok: the lines of Towonel arrive once, and the lines of Caddy and of a crash too"

# Only HTTPS and the tunnel of the agents (QUIC) are open. The rest listens on loopback.
listeners=$(docker run --rm --network "container:$edge" "$IMAGE" ss -Hlntu \
    | awk '$5 !~ /^(127\.0\.0\.1|\[::1\]):/ {print $1, $5}' | sort -u)
echo "$listeners"
[ "$(awk '{sub(/.*:/, "", $2); print}' <<<"$listeners" | sort -u)" = $'tcp 443\nudp 51820' ] \
    || fail "only TCP 443 and UDP 51820 are open"
grep -Fxq '127.0.0.1:4318' <<<"$(docker exec "$system" ss -Hlnt | awk '{print $4}')" \
    || fail "the collector listens on 127.0.0.1:4318"
echo "ok: only TCP 443 and UDP 51820 are open"

# The receiver at home is down. The first collector puts data in its queue, and
# stops with an error. Its storage is good, so all of it must stay there. A line
# comes while no collector runs. Then the server restarts.
in_system <<'SCRIPT' || fail "the collector stops while home is down"
stop_home
date +%s >/tmp/outage-start
write_log info "test-outage-queue"
sleep 5
date +%s >/tmp/outage-end
stop_collector
write_log info "test-outage-stopped"
SERVICE_RESULT=exit-code run_line ExecStopPost
SCRIPT
expect_hub 200 /v1/health
in_system <<'SCRIPT' || fail "data from a time without a receiver or a collector arrives later"
boot
start_home
start_collector
arrives "a line from the time without a receiver" 'any(logs; .body == "test-outage-queue")'
arrives "a line from before the restart, without a collector" 'any(logs; .body == "test-outage-stopped")'
arrives "a metric from the time without a receiver" "any(metrics; .name == \"node_load1\"
    and .time > $(cat /tmp/outage-start) and .time < $(cat /tmp/outage-end))"
SCRIPT
echo "ok: data from a time without a receiver or a collector arrives later, also after a restart of the server"

# The token must not be in the data, and not in the log of a program.
docker logs "$edge" 2>&1 | docker exec -i "$system" sh -c 'cat >/tmp/towonel.log'
in_system <<'SCRIPT' || fail "the token is not in the data or the logs"
journalctl --no-pager --merge -o cat >/tmp/journal.log
for file in /tmp/received.json /tmp/home.log /tmp/journal.log /tmp/towonel.log; do
    [ -s "$file" ] || { echo "$file is empty"; exit 1; }
    ! grep -Fqf "$token_file" "$file" || { echo "the token is in $file"; exit 1; }
done
SCRIPT
echo "ok: the token is not in the data or the logs"

# The boot check with the real programs. The container has no network, no
# gateway, no certificate and no agent. Only the answers of systemctl and bootc
# are not real.
docker run --rm -i --network "container:$edge" --cap-add NET_ADMIN "$IMAGE" bash -euo pipefail -s <<'SCRIPT' \
    || fail "the boot check accepts a server without a network"
mkdir /tmp/stubs
printf '#!/bin/bash\necho active\n' >/tmp/stubs/systemctl
printf '#!/bin/bash\necho "{\\"status\\": {\\"booted\\": {\\"image\\": {\\"imageDigest\\": \\"sha256:%064d\\"}}}}"\n' 0 \
    >/tmp/stubs/bootc
chmod +x /tmp/stubs/systemctl /tmp/stubs/bootc
ssh-keygen -q -A
/usr/sbin/sshd
nft -f /etc/sysconfig/nftables.conf
PATH=/tmp/stubs:$PATH timeout 20 bash -C /usr/lib/greenboot/check/required.d/10-edge.sh
nft delete table inet vps_edge
SCRIPT
echo "ok: the boot check accepts a server without a network"

# stops_with <program>: stop one of the two programs. The container must
# stop too, also while a client has an open request. systemd then starts both
# programs again.
stops_with() {
    docker exec -d "$edge" sh -c 'sleep 100 | curl -sk -T - -X POST \
        --resolve hub.rphilipsen.nl:443:127.0.0.1 https://hub.rphilipsen.nl/v1/entries' >/dev/null
    sleep 1
    docker exec "$edge" bash -c '
        for process in /proc/[0-9]*; do
            if [ "$(readlink "$process/exe")" = "/usr/local/bin/$1" ]; then
                kill -KILL "${process#/proc/}"
                exit
            fi
        done
        exit 1' bash "$1" || fail "the test stops $1"
    timeout 30 docker wait "$edge" >/dev/null || fail "the container stops if $1 stops"
    echo "ok: the container stops if $1 stops"
}
stops_with caddy

start_edge
stops_with towonel

# systemd must not show an error after a normal stop.
start_edge
docker stop "$edge" >/dev/null
exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$edge")
grep -Fxq "SuccessExitStatus=$exit_code" <<<"$quadlet" \
    || fail "the Quadlet accepts the exit code of a normal stop: $exit_code"
echo "ok: a normal stop of the container is not an error"

finish_background || exit 1

echo "vps-edge smoke test passed"
