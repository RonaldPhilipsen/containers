#!/usr/bin/env bash
# Smoke test for the jellyfin-desktop image. Usage: test.sh <image>
# There is no compositor in CI, so the checks use the offscreen Qt platform.
set -euo pipefail
IMAGE="$1"

# Every shared library of the binary and of the Qt Wayland plugin resolves.
MISSING=$(docker run --rm --entrypoint sh "$IMAGE" -c '
    for f in /usr/bin/jellyfin-desktop \
             /usr/lib/x86_64-linux-gnu/qt6/plugins/platforms/libqwayland*.so \
             /usr/lib/x86_64-linux-gnu/dri/iHD_drv_video.so; do
        ldd "$f" | sed "s|^|$f: |"
    done' | grep 'not found' || true)
if [ -n "$MISSING" ]; then
    echo "missing shared libraries:" >&2
    echo "$MISSING" >&2
    exit 1
fi

# The client starts and prints its version through the entrypoint.
OUTPUT=$(docker run --rm -e QT_QPA_PLATFORM=offscreen -e WAYLAND_WAIT=0 \
    "$IMAGE" --version 2>&1)
echo "$OUTPUT"
grep -qi 'jellyfin' <<<"$OUTPUT"

# The client runs as PID 1 and stops on SIGTERM, well before the 10s kill.
CID=$(docker run -d --shm-size=256m -e QT_QPA_PLATFORM=offscreen \
    -e WAYLAND_WAIT=0 "$IMAGE")
sleep 10
if [ "$(docker inspect -f '{{.State.Running}}' "$CID")" != true ]; then
    docker logs "$CID" >&2 || true
    docker rm -f "$CID" >/dev/null
    echo "expected the client to keep running" >&2
    exit 1
fi
START=$(date +%s)
docker stop -t 10 "$CID" >/dev/null
ELAPSED=$(( $(date +%s) - START ))
CODE=$(docker inspect -f '{{.State.ExitCode}}' "$CID")
docker rm "$CID" >/dev/null
if [ "$ELAPSED" -ge 9 ] || [ "$CODE" -eq 137 ]; then
    echo "SIGTERM not handled: stop took ${ELAPSED}s, exit code $CODE" >&2
    exit 1
fi

echo "jellyfin-desktop smoke test passed"
