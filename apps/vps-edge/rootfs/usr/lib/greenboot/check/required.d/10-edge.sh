#!/usr/bin/env bash
# Boot check: Towonel and Caddy must run. If this fails, greenboot restarts
# the server. After some failures of a new image it goes back to the old one.
#
# The check uses only this server. A problem with DNS, a certificate, an agent
# or the network must not remove a good image. greenboot runs this file with
# "bash -C", which refuses to replace a file with ">".
set -euo pipefail

# 9090 is the edge and 9091 is the hub of Towonel. 8444 is Caddy, which
# expects PROXY protocol, so only open a connection and send nothing.
ports=(9090 9091 8444)

# find_problem: say what is not ready. No output means that all is ready.
find_problem() {
    local state port
    state=$(systemctl is-active towonel.service) || true
    if [ "$state" != active ]; then
        echo "towonel.service is ${state:-unknown}"
        return
    fi
    for port in "${ports[@]}"; do
        if ! (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
            echo "port $port on 127.0.0.1 is closed"
            return
        fi
    done
}

for ((second = 0; second <= 120; second++)); do
    problem=$(find_problem)
    if [ -z "$problem" ]; then
        echo "Towonel and Caddy are ready after $second seconds"
        exit 0
    fi
    [ "$second" = 120 ] || sleep 1
done
echo "Towonel and Caddy are not ready after 120 seconds: $problem" >&2
exit 1
