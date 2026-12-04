#!/bin/sh
# Start Jellyfin Desktop on the Wayland socket that the compositor provides.
set -eu

# Wait for the compositor socket. Without it, the client exits at once.
# WAYLAND_WAIT=0 skips the wait (the smoke test uses it).
if [ "${QT_QPA_PLATFORM:-}" = wayland ] && [ "${WAYLAND_WAIT:-1}" != 0 ]; then
    socket="${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is not set}/${WAYLAND_DISPLAY:-wayland-0}"
    until [ -S "$socket" ]; do
        echo "waiting for $socket"
        sleep 1
    done
fi

# Jellyfin Desktop uses the D-Bus session bus for screensaver control and
# MPRIS. A pod has no session bus, so start a private one in the background.
#
# dbus-daemon refuses to start if the uid has no passwd entry, and the pod
# can run as any uid. nss_wrapper gives dbus-daemon a passwd entry for the
# current uid. Only dbus-daemon gets the preload.
uid=$(id -u)
gid=$(id -g)
nss=/tmp/nss
mkdir -p "$nss"
echo "kiosk:x:$uid:$gid:kiosk:$HOME:/bin/sh" > "$nss/passwd"
echo "kiosk:x:$gid:" > "$nss/group"

bus=/tmp/dbus-session
rm -f "$bus"
LD_PRELOAD=libnss_wrapper.so NSS_WRAPPER_PASSWD="$nss/passwd" NSS_WRAPPER_GROUP="$nss/group" \
    dbus-daemon --session --address="unix:path=$bus" --nofork --nopidfile --syslog-only &

# Wait at most 5 seconds. Without a bus the client still works, but it
# cannot stop the screensaver or offer MPRIS.
tries=0
until [ -S "$bus" ]; do
    tries=$((tries + 1))
    if [ "$tries" -gt 50 ]; then
        echo "dbus-daemon did not start, continuing without a session bus" >&2
        break
    fi
    sleep 0.1
done
if [ -S "$bus" ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=$bus"
fi

# The client runs as PID 1 with exec, so that it gets SIGTERM and stops
# cleanly.
exec jellyfin-desktop "$@"
