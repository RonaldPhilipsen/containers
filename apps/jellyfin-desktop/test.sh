#!/usr/bin/env bash
# Smoke test for the jellyfin-desktop image. Usage: test.sh <image>
# There is no compositor in CI, so the checks use the offscreen Qt platform.
# Docker adds no passwd entry for the image user, as in a pod.
# Every container gets a time limit, so a hang fails the test.
set -euo pipefail
IMAGE="$1"
NAME="jellyfin-desktop-test-$$"
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT

# run <seconds> <docker run arguments...>: run a container in the foreground
# and remove it if it is still running after <seconds>.
run() {
    local limit="$1"
    shift
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    if ! timeout "$limit" docker run --name "$NAME" "$@"; then
        echo "container failed or ran longer than ${limit}s" >&2
        docker logs "$NAME" >&2 || true
        return 1
    fi
    docker rm -f "$NAME" >/dev/null 2>&1 || true
}

# The image is FROM scratch: there is no shell. The Dockerfile already
# checks that every library resolves.
if docker run --rm --entrypoint /bin/sh "$IMAGE" -c true >/dev/null 2>&1; then
    echo "expected no /bin/sh in a scratch image" >&2
    exit 1
fi

# The client starts and prints its version through the launcher. The uid
# has no passwd entry, as in a pod, so this also covers the D-Bus start.
OUTPUT=$(run 60 -e QT_QPA_PLATFORM=offscreen -e WAYLAND_WAIT=0 \
    "$IMAGE" --version 2>&1)
echo "$OUTPUT"
grep -qi 'jellyfin' <<<"$OUTPUT"
if grep -q 'continuing without a session bus' <<<"$OUTPUT"; then
    echo "dbus-daemon did not start" >&2
    exit 1
fi

# With an OTLP endpoint that does not answer, the launcher still starts the
# client and exits: the telemetry flush at exit gives up after 3 seconds.
START=$(date +%s)
OUTPUT=$(run 30 -e QT_QPA_PLATFORM=offscreen -e WAYLAND_WAIT=0 \
    -e OTEL_EXPORTER_OTLP_ENDPOINT=http://192.0.2.1:4318 "$IMAGE" --version 2>&1)
echo "$OUTPUT"
grep -qi 'jellyfin' <<<"$OUTPUT"
if [ $(( $(date +%s) - START )) -ge 15 ]; then
    echo "an unreachable OTLP endpoint delayed the exit" >&2
    exit 1
fi

# The launcher writes the server address into a new default profile. CI has
# no HDMI sound card, so the audio detection keeps the audio settings.
OUTPUT=$(run 60 -e QT_QPA_PLATFORM=offscreen -e WAYLAND_WAIT=0 \
    -e JELLYFIN_SERVER_URL=https://jellyfin.example -e JELLYFIN_AUDIO=hdmi \
    "$IMAGE" --version 2>&1)
echo "$OUTPUT"
grep -q 'launcher: server: https://jellyfin.example' <<<"$OUTPUT"
grep -q 'launcher: audio: ' <<<"$OUTPUT"
if grep -q 'write the settings' <<<"$OUTPUT"; then
    echo "the launcher could not write the settings" >&2
    exit 1
fi

# Without a compositor the client fails at once, and the launcher restarts
# it instead of exiting. SIGTERM still stops the container quickly.
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" -e QT_QPA_PLATFORM=wayland -e WAYLAND_WAIT=0 \
    -e XDG_RUNTIME_DIR=/tmp -e WAYLAND_DISPLAY=wayland-test "$IMAGE" >/dev/null
sleep 8
LOGS=$(docker logs "$NAME" 2>&1)
if [ "$(docker inspect -f '{{.State.Running}}' "$NAME")" != true ] \
    || ! grep -q 'launcher: .*restarting in' <<<"$LOGS"; then
    echo "$LOGS" >&2
    echo "expected the launcher to restart the client" >&2
    exit 1
fi
grep 'launcher: ' <<<"$LOGS"
START=$(date +%s)
docker stop -t 10 "$NAME" >/dev/null
if [ $(( $(date +%s) - START )) -ge 9 ]; then
    echo "SIGTERM during a restart delay did not stop the launcher" >&2
    exit 1
fi

# The launcher forwards SIGTERM to the client, which stops well before the
# 10s kill.
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" --shm-size=256m -e QT_QPA_PLATFORM=offscreen \
    -e WAYLAND_WAIT=0 "$IMAGE" >/dev/null
sleep 10
if [ "$(docker inspect -f '{{.State.Running}}' "$NAME")" != true ]; then
    docker logs "$NAME" >&2 || true
    echo "expected the client to keep running" >&2
    exit 1
fi
START=$(date +%s)
docker stop -t 10 "$NAME" >/dev/null
ELAPSED=$(( $(date +%s) - START ))
CODE=$(docker inspect -f '{{.State.ExitCode}}' "$NAME")
if [ "$ELAPSED" -ge 9 ] || [ "$CODE" -eq 137 ]; then
    docker logs "$NAME" >&2 || true
    echo "SIGTERM not handled: stop took ${ELAPSED}s, exit code $CODE" >&2
    exit 1
fi

echo "jellyfin-desktop smoke test passed"
