#!/usr/bin/env bash
# Smoke test for the runner-k8s-plugin image. Usage: test.sh <image>
set -euo pipefail
IMAGE="$1"

# The Helm chart depends on the user and the entrypoint
CONFIG=$(docker image inspect "$IMAGE" --format '{{.Config.User}} {{json .Config.Entrypoint}}')
[[ "$CONFIG" == '1000:1000 ["/usr/local/bin/forgejo-runner-k8s"]' ]] || { echo "unexpected user or entrypoint: $CONFIG" >&2; exit 1; }

CID=""
cleanup() { [[ -z "$CID" ]] || docker rm -f "$CID" >/dev/null; }
trap cleanup EXIT

# The GPL requires the licence text next to the program, and the changes to it
CID=$(docker create "$IMAGE")
docker cp "$CID:/licenses/LICENSE" - | tar -xO | grep 'GNU GENERAL PUBLIC LICENSE' >/dev/null
docker cp "$CID:/licenses/patches" - | tar -t | grep '\.patch$' >/dev/null
docker rm "$CID" >/dev/null

# Start it as the chart does: a socket in a shared volume, not root, no
# capabilities, and a read-only root file system
CID=$(docker run -d --read-only --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /plugin:mode=1777 "$IMAGE" --listen unix:///plugin/forgejo-runner-k8s.sock)
for _ in $(seq 1 20); do
    LOGS=$(docker logs "$CID" 2>&1)
    grep -q 'plugin listening' <<<"$LOGS" && break
    sleep 0.5
done
grep -qE 'plugin listening.*address=unix:///plugin/forgejo-runner-k8s.sock version=v[0-9]+\.' <<<"$LOGS" \
    || { echo "the plugin does not listen on the socket:" >&2; echo "$LOGS" >&2; exit 1; }

# SIGTERM removes the jobs that still run, and then the plugin exits with 0
docker stop -t 10 "$CID" >/dev/null
CODE=$(docker inspect -f '{{.State.ExitCode}}' "$CID")
[[ "$CODE" == "0" ]] || { echo "SIGTERM not handled: exit code $CODE" >&2; exit 1; }

# no shell in the image
if docker run --rm --entrypoint /bin/sh "$IMAGE" -c true 2>/dev/null; then
    echo "expected no /bin/sh in the image" >&2
    exit 1
fi

echo "runner-k8s-plugin smoke test passed"
