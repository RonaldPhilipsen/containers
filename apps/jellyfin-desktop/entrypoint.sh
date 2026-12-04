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
# The client then runs as PID 1 with exec, so that it gets SIGTERM and stops
# cleanly (dbus-run-session does not pass the signal on).
bus=/tmp/dbus-session
rm -f "$bus"
dbus-daemon --session --address="unix:path=$bus" --nofork --nopidfile --syslog-only &
until [ -S "$bus" ]; do sleep 0.1; done
export DBUS_SESSION_BUS_ADDRESS="unix:path=$bus"

exec jellyfin-desktop "$@"
