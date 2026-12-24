#!/usr/bin/env bash
# Smoke test for the grayjay-desktop image. Usage: test.sh <image>
# Grayjay needs a compositor, also in its headless mode. The test starts
# weston with the headless backend in a second container, and the two share
# a volume for the Wayland socket. WAYLAND_WAIT=0 stops the launcher from
# waiting for a display on a DRM connector, which CI does not have.
# The image is FROM scratch and has no shell, so the checks inside Grayjay's
# container run from a tool image, in a container that joins its network
# and process namespaces and mounts its /config volume.
# The test also serves a small plugin from a container in Grayjay's network
# namespace, and expects that grayjay-plugins installs it.
# Docker adds no passwd entry for the user, as in a pod. Every wait has a
# limit, so a hang fails the test.
set -euo pipefail
IMAGE="$1"
# The compositor is the weston image of this repository, as in the pod.
WESTON="ghcr.io/ronaldphilipsen/weston:14.0.2.1@sha256:110bfb3d22dd9a09fe80866ab70283d2759f1b4c5188a14fe0e39dac48a58480"
# That image has no shell. The checks and the plugin server use busybox,
# because they need a shell, wget and nc.
TOOLS="docker.io/library/busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028"
NAME="grayjay-desktop-test-$$"
# The user of the weston image. Grayjay runs as the same user, as in the
# pod, so that it can open the Wayland socket.
RUN_AS="100:103"

cleanup() {
    # The plugin server first: it uses the network of Grayjay's container.
    docker rm -f "$NAME-plugin" "$NAME-probe" >/dev/null 2>&1 || true
    docker rm -f "$NAME" "$NAME-weston" >/dev/null 2>&1 || true
    docker volume rm -f "$NAME-run" "$NAME-config" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
    echo "$1" >&2
    docker logs "$NAME" 2>&1 | grep -v '^ *at ' | tail -n 40 >&2 || true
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

running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
stopped() { ! running "$1"; }

# The image is FROM scratch: there is no shell. The Dockerfile already
# checks the files that are left out and that every library resolves.
if docker run --rm --entrypoint /bin/sh "$IMAGE" -c true >/dev/null 2>&1; then
    echo "expected no /bin/sh in a scratch image" >&2
    exit 1
fi

# Volumes for XDG_RUNTIME_DIR and for /config, owned by the user of the
# containers.
docker volume create "$NAME-run" >/dev/null
docker volume create "$NAME-config" >/dev/null
docker run --rm --user 0:0 --entrypoint /bin/chown \
    -v "$NAME-run:/run/xdg" -v "$NAME-config:/config" \
    "$TOOLS" "$RUN_AS" /run/xdg /config

# has_display: the Wayland socket of weston exists.
has_display() {
    docker run --rm --user "$RUN_AS" -v "$NAME-run:/run/xdg" \
        --entrypoint /bin/sh "$TOOLS" -c 'test -S /run/xdg/wayland-1'
}

start_weston() {
    docker run -d --name "$NAME-weston" --user "$RUN_AS" \
        -e XDG_RUNTIME_DIR=/run/xdg -v "$NAME-run:/run/xdg" \
        "$WESTON" --backend=headless --shell=kiosk --socket=wayland-1 \
        --width=1920 --height=1080 --idle-time=0 >/dev/null
    wait_for 20 has_display \
        || { docker logs "$NAME-weston" >&2; echo "weston did not start" >&2; exit 1; }
}

# probe <script>: run a shell script from the tool image inside the
# namespaces of Grayjay's container, with its /config.
probe() {
    docker run --rm --name "$NAME-probe" --user "$RUN_AS" \
        --network "container:$NAME" --pid "container:$NAME" \
        -v "$NAME-config:/config" --entrypoint /bin/sh "$TOOLS" -c "$1"
}

# Grayjay writes the port of its local web server when the server is up.
has_port() { probe 'test -s /config/Grayjay/port'; }
# shellcheck disable=SC2016 # the variable is for the shell in the container
answers() { probe 'wget -q -O /dev/null "http://127.0.0.1:$(cat /config/Grayjay/port)/web/index.html"'; }

# A test plugin: its configuration on port 8081 and its script on 8082 of
# Grayjay's loopback address. The tool image has nc and no web server, so
# each port answers every request with one file.
PLUGIN_ID="5f0b6e5e-2c0f-4d53-9d0e-6a1f0c5b7a11"
PLUGIN_URL="http://127.0.0.1:8081/SmokeConfig.json"
# shellcheck disable=SC2016 # the variables are for the shell in the container
PLUGIN_SERVER='
trap "exit 0" TERM
printf "%s" "{\"name\":\"Smoke\",\"description\":\"Test plugin\",\"author\":\"test\",\"authorUrl\":\"http://127.0.0.1:8081\",\"sourceUrl\":\"$PLUGIN_URL\",\"scriptUrl\":\"http://127.0.0.1:8082/SmokeScript.js\",\"repositoryUrl\":\"http://127.0.0.1:8081\",\"version\":1,\"iconUrl\":\"./icon.png\",\"id\":\"$PLUGIN_ID\",\"scriptSignature\":\"\",\"scriptPublicKey\":\"\",\"packages\":[\"Http\"],\"allowEval\":false,\"allowUrls\":[\"127.0.0.1\"]}" > /tmp/config
printf "%s\n" "source.enable = function (conf, settings, savedState) {};" "source.getHome = function () { return new ContentPager([], false); };" > /tmp/script
serve() {
    while true; do
        { printf "HTTP/1.0 200 OK\r\nContent-Type: %s\r\nContent-Length: %s\r\n\r\n" "$2" "$(wc -c < "$3")"; cat "$3"; } | nc -l -p "$1" >/dev/null
    done
}
serve 8081 application/json /tmp/config &
serve 8082 application/javascript /tmp/script &
wait'

# Grayjay as in the pod: read-only root filesystem, data in /config.
start_grayjay() {
    docker run -d --name "$NAME" --user "$RUN_AS" --read-only --shm-size=256m \
        --tmpfs /tmp:rw,exec -v "$NAME-config:/config" \
        -e XDG_RUNTIME_DIR=/run/xdg -e WAYLAND_DISPLAY=wayland-1 \
        -e WAYLAND_WAIT=0 -e "GRAYJAY_PLUGINS=$PLUGIN_URL" \
        -v "$NAME-run:/run/xdg" "$IMAGE" >/dev/null
}

start_weston
start_grayjay
docker run -d --name "$NAME-plugin" --user "$RUN_AS" --network "container:$NAME" \
    -e "PLUGIN_ID=$PLUGIN_ID" -e "PLUGIN_URL=$PLUGIN_URL" \
    --entrypoint /bin/sh "$TOOLS" -c "$PLUGIN_SERVER" >/dev/null

wait_for 60 has_port || fail "Grayjay did not start its web server"
wait_for 30 answers || fail "the web interface did not answer"

# grayjay-plugins asks Grayjay to install and enable the test plugin.
logged() { docker logs "$NAME" 2>&1 | grep -q "$1"; }
wait_for 90 logged 'grayjay-plugins: installed and enabled Smoke' \
    || fail "grayjay-plugins did not install the test plugin"
probe "test -s /config/Grayjay/plugin_scripts/$PLUGIN_ID && grep -q $PLUGIN_ID /config/Grayjay/enabledClients" \
    || fail "Grayjay did not store and enable the test plugin"
# The Chromium of Grayjay chose Wayland and keeps running.
sleep 10
running "$NAME" || fail "Grayjay stopped"
# docker top fails in the CI runner (Docker in a pod), so read /proc.
probe 'cat /proc/[0-9]*/cmdline | tr "\0" " " | grep -q -- "--ozone-platform=wayland"' \
    || fail "Chromium does not run on Wayland"
if docker logs "$NAME" 2>&1 | grep -q 'A new update is available'; then
    fail "Grayjay offers an update"
fi

# When the compositor stops, Grayjay exits with code 0. The launcher stays
# and starts Grayjay again, which runs once the compositor is back.
docker rm -f "$NAME-weston" >/dev/null
restarted() { docker logs "$NAME" 2>&1 | grep -q 'launcher: .*exited with code 0, restarting in'; }
wait_for 30 restarted || fail "the launcher did not restart Grayjay without a compositor"
running "$NAME" || fail "the launcher stopped without a compositor"
probe 'rm -f /config/Grayjay/port'
start_weston
wait_for 90 answers || fail "Grayjay did not come back with the compositor"
# The plugin is not installed twice.
wait_for 90 logged 'grayjay-plugins: Smoke is installed' \
    || fail "grayjay-plugins did not find the installed plugin after a restart"

# Grayjay does not stop on SIGTERM. The launcher kills it after 3 seconds
# and exits with code 0, well before the 10s kill.
START=$(date +%s)
docker stop -t 10 "$NAME" >/dev/null
ELAPSED=$(( $(date +%s) - START ))
CODE=$(docker inspect -f '{{.State.ExitCode}}' "$NAME")
if [ "$ELAPSED" -ge 9 ] || [ "$CODE" -eq 137 ]; then
    fail "SIGTERM not handled: stop took ${ELAPSED}s, exit code $CODE"
fi

# The killed Grayjay left the lock of its Chromium profile in /config. A
# new container starts with it, because the launcher deletes the lock.
docker rm -f "$NAME-plugin" >/dev/null
docker rm -f "$NAME" >/dev/null
probe_volume() {
    docker run --rm --name "$NAME-probe" --user "$RUN_AS" -v "$NAME-config:/config" \
        --entrypoint /bin/sh "$TOOLS" -c "$1"
}
probe_volume 'test -L /config/Grayjay/cef_cache/SingletonLock' \
    || fail "expected the lock of the killed Chromium in the profile"
probe_volume 'rm -f /config/Grayjay/port'
start_grayjay
wait_for 90 answers || fail "Grayjay did not start in a new container on the same data"
wait_for 90 logged 'grayjay-plugins: Smoke is installed' \
    || fail "the plugin is gone in a new container"
docker rm -f "$NAME" >/dev/null

echo "grayjay-desktop smoke test passed"
