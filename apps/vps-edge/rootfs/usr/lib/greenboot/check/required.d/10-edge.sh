#!/usr/bin/env bash
# Boot check: the services must run, and the administrator must be able to log
# in and to update the server. If this fails, greenboot restarts the server.
# After some failures of a new image it goes back to the old one.
#
# The check uses only this server. A problem with DNS, a certificate, an agent
# or the network must not remove a good image. greenboot runs this file with
# "bash -C", which refuses to replace a file with ">".
set -euo pipefail

# All checks together have this time, in seconds.
limit=120
units=(towonel.service sshd.service NetworkManager.service)
# 9090 is the edge and 9091 is the hub of Towonel. 8444 is Caddy, which
# expects PROXY protocol, so only open a connection and send nothing. 22 is SSH.
ports=(9090 9091 8444 22)

# uptime_seconds: chrony can change the clock during this check, but not this.
uptime_seconds() { awk '{ print int($1) }' /proc/uptime; }

# has_digest: vps-update cannot work without this answer.
has_digest() {
    timeout 60 bootc status --format json 2>/dev/null \
        | jq -e '.status.booted.image.imageDigest | test("^sha256:[0-9a-f]{64}$")' >/dev/null 2>&1
}

# find_problems: say what is not ready. No output means that all is ready.
find_problems() {
    local unit state port
    for unit in "${units[@]}"; do
        state=$(timeout 10 systemctl is-active "$unit") || true
        [ "$state" = active ] || echo "$unit is ${state:-unknown}"
    done
    for port in "${ports[@]}"; do
        (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null \
            || echo "port $port on 127.0.0.1 is closed"
    done
    timeout 10 nft list chain inet vps_edge input >/dev/null 2>&1 \
        || echo "the firewall table vps_edge is not loaded"
}

start=$(uptime_seconds)
digest=""
while :; do
    # This one can be slow, and its answer does not change.
    if [ -z "$digest" ] && has_digest; then digest=known; fi
    problems=$(find_problems)
    [ -n "$digest" ] || problems+="${problems:+$'\n'}bootc status has no digest of the running image"
    seconds=$(($(uptime_seconds) - start))
    if [ -z "$problems" ]; then
        echo "The server is ready after $seconds seconds"
        exit 0
    fi
    [ "$seconds" -lt "$limit" ] || break
    sleep 1
done
echo "The server is not ready after $seconds seconds: ${problems//$'\n'/, }" >&2
exit 1
