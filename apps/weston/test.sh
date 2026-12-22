#!/usr/bin/env bash
# Smoke test for the weston image. Usage: test.sh <image>
# CI has no display and no GPU, so weston runs with the headless backend.
# It uses the GL renderer, which loads EGL and the Mesa software driver, so
# the test fails if a Mesa file is missing from the image.
# The image is FROM scratch and has no shell, so the checks of the Wayland
# socket run from a Debian image that mounts the same volume.
# A volume in the place of /sys/class/drm holds a made-up display
# connector. The test changes its state and expects that the launcher
# starts weston again. Every wait has a limit, so a hang fails the test.
set -euo pipefail
IMAGE="$1"
TOOLS="docker.io/library/debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979"
NAME="weston-test-$$"
RUN_AS="100:103"

cleanup() {
    docker rm -f "$NAME" "$NAME-seatd" >/dev/null 2>&1 || true
    docker volume rm -f "$NAME-run" "$NAME-drm" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
    echo "$1" >&2
    docker logs "$NAME" 2>&1 | tail -n 60 >&2 || true
    exit 1
}

# wait_for <seconds> <command...>: run the command once a second until it
# succeeds, for at most <seconds>.
wait_for() {
    local limit="$1"
    shift
    for _ in $(seq "$limit"); do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep 1
    done
    return 1
}

# logged <container> <text>: the log of the container has the text. The log
# goes into a variable first: with pipefail, grep -q would end the pipe
# early and fail the check.
logged() {
    local logs
    logs=$(docker logs "$1" 2>&1)
    grep -q -- "$2" <<<"$logs"
}

running() { [ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" = true ]; }
stopped() { ! running; }

# tools <script>: run a shell script in the Debian image, as root, with the
# volumes of the test.
tools() {
    docker run --rm --user 0:0 -v "$NAME-run:/tmp/run" -v "$NAME-drm:/drm" \
        --entrypoint /bin/sh "$TOOLS" -c "$1"
}

# The image is FROM scratch: there is no shell. The Dockerfile already
# checks that every library resolves.
if docker run --rm --entrypoint /bin/sh "$IMAGE" -c true >/dev/null 2>&1; then
    echo "expected no /bin/sh in a scratch image" >&2
    exit 1
fi

# seatd prints its version, refuses a group that it does not know, and
# starts with the group app, which is the group of its socket.
docker run --rm --user 0:0 --entrypoint /usr/sbin/seatd "$IMAGE" -v | grep -q '^seatd version' \
    || { echo "seatd did not print its version" >&2; exit 1; }
SEATD=$(docker run --rm --user 0:0 --entrypoint /usr/sbin/seatd "$IMAGE" -g nogroup 2>&1 || true)
grep -q 'Could not find group' <<<"$SEATD" \
    || { echo "expected seatd to refuse an unknown group: $SEATD" >&2; exit 1; }
docker run -d --name "$NAME-seatd" --user 0:0 --tmpfs /run \
    --entrypoint /usr/sbin/seatd "$IMAGE" -g app -l info >/dev/null
seatd_ready() { logged "$NAME-seatd" 'seatd started'; }
wait_for 10 seatd_ready \
    || { docker logs "$NAME-seatd" >&2; echo "seatd did not start with the group app" >&2; exit 1; }
docker rm -f "$NAME-seatd" >/dev/null

docker volume create "$NAME-run" >/dev/null
docker volume create "$NAME-drm" >/dev/null
tools "chown $RUN_AS /tmp/run && chmod 0700 /tmp/run && mkdir /drm/card0-HDMI-A-1 && echo disconnected > /drm/card0-HDMI-A-1/status"

docker run -d --name "$NAME" --user "$RUN_AS" \
    -v "$NAME-run:/tmp/run" -v "$NAME-drm:/sys/class/drm:ro" \
    "$IMAGE" --backend=headless --renderer=gl --shell=kiosk --socket=wayland-1 \
    --width=1920 --height=1080 --idle-time=0 >/dev/null

has_socket() { tools 'test -S /tmp/run/wayland-1'; }
wait_for 30 has_socket || fail "weston did not create its socket"
running || fail "weston stopped"
LOGS=$(docker logs "$NAME" 2>&1)
grep -q 'GL renderer' <<<"$LOGS" || fail "weston did not use the GL renderer"
grep -q 'kiosk-shell.so' <<<"$LOGS" || fail "weston did not load the kiosk shell"

# A display appears. The launcher stops weston and starts it again, and
# the new weston creates the socket again.
tools 'rm /tmp/run/wayland-1* && echo connected > /drm/card0-HDMI-A-1/status'
restarted() { logged "$NAME" 'launcher: the displays changed, restarting'; }
wait_for 20 restarted || fail "the launcher did not restart weston after a display change"
wait_for 30 has_socket || fail "weston did not create its socket after the restart"
running || fail "the launcher stopped after a display change"

# SIGTERM stops weston and the launcher.
docker stop -t 10 "$NAME" >/dev/null
wait_for 5 stopped || fail "the container did not stop"
CODE=$(docker inspect -f '{{.State.ExitCode}}' "$NAME")
[ "$CODE" = 0 ] || fail "expected exit code 0 after SIGTERM, got $CODE"

echo "weston smoke test passed"
