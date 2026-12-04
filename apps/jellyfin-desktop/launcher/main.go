// Command launcher starts Jellyfin Desktop in an image without a shell.
//
// It starts a private D-Bus session bus and runs jellyfin-desktop as its
// child. Before every start of the client it waits for a connected display
// (a DRM connector with a TV or receiver on) and the compositor's Wayland
// socket, and writes the server address and the HDMI audio output
// into the default profile. It stays PID 1: it forwards SIGTERM and SIGINT
// to the client, reaps orphaned processes, and restarts the client after a
// crash or a lost display (weston restarts on HDMI hotplug), without the
// growing restart delay of Kubernetes. A clean exit (code 0) ends it.
//
// Environment:
//
//	QT_QPA_PLATFORM      if "wayland", wait for a display and the Wayland
//	                     socket
//	WAYLAND_WAIT         "0" skips both waits (the smoke test uses it)
//	XDG_RUNTIME_DIR      directory of the Wayland socket
//	WAYLAND_DISPLAY      socket name or absolute path (default wayland-0)
//	HOME                 home directory written to the passwd entry
//	XDG_DATA_HOME        data directory (default $HOME/.local/share)
//	JELLYFIN_SERVER_URL  if set, the server the client connects to
//	JELLYFIN_AUDIO       "hdmi" detects the connected HDMI sink, makes it the
//	                     ALSA default in $HOME/.asoundrc and sets the
//	                     channels and passthrough to match it
//	JELLYFIN_AUDIO_SINK  sink names to prefer, separated by commas, for
//	                     example "marantz,denon": with a TV and an
//	                     amplifier on separate HDMI ports, the first name
//	                     that matches a connected sink wins
//	OTEL_EXPORTER_OTLP_ENDPOINT
//	                     an OTLP/HTTP collector: the launcher sends metrics
//	                     (client starts, exits, uptime, the audio sink) and
//	                     a trace per client start. The other OTEL_*
//	                     variables (OTEL_SERVICE_NAME,
//	                     OTEL_RESOURCE_ATTRIBUTES, OTEL_METRIC_EXPORT_INTERVAL
//	                     and so on) work as in every OTel SDK
package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

const (
	client     = "/usr/bin/jellyfin-desktop"
	dbusDaemon = "/usr/bin/dbus-daemon"
	busSocket  = "/tmp/dbus-session"
	nssDir     = "/tmp/nss"
	busWait    = 5 * time.Second
)

func main() {
	log.SetFlags(0)
	log.SetPrefix("launcher: ")
	s := newSupervisor()
	if err := setupTelemetry(context.Background()); err != nil {
		log.Printf("telemetry: %v, continuing without it", err)
	}

	socket := ""
	if os.Getenv("QT_QPA_PLATFORM") == "wayland" && os.Getenv("WAYLAND_WAIT") != "0" {
		var err error
		if socket, err = waylandSocket(os.Getenv("XDG_RUNTIME_DIR"), os.Getenv("WAYLAND_DISPLAY")); err != nil {
			log.Fatal(err)
		}
	}

	// One session bus for every run of the client.
	if err := startBus(); err != nil {
		log.Printf("%v, continuing without a session bus", err)
	} else {
		os.Setenv("DBUS_SESSION_BUS_ADDRESS", "unix:path="+busSocket)
	}

	// Before every start: wait for a display and for the compositor, which
	// restarts on hotplug, and detect the HDMI sink again.
	prepare := func(ctx context.Context) {
		if socket != "" {
			_, span := tracer.Start(ctx, "display.wait")
			if since := waitForDisplay(); !since.IsZero() {
				waitForNewSocket(socket, since, socketRestart)
			}
			span.End()
			_, span = tracer.Start(ctx, "wayland.wait")
			waitForSocket(socket, 0)
			span.End()
		}
		configure(ctx)
	}
	exit(supervise(s, append([]string{client}, os.Args[1:]...), prepare))
}

// configure writes the server address and the detected audio output into
// the default profile. A failure is logged: the client starts anyway.
func configure(ctx context.Context) {
	values := map[string]map[string]any{}
	if url := os.Getenv("JELLYFIN_SERVER_URL"); url != "" {
		values["main"] = map[string]any{"userWebClient": url}
		log.Printf("server: %s", url)
	}
	if os.Getenv("JELLYFIN_AUDIO") == "hdmi" {
		preferred := sinkNames(os.Getenv("JELLYFIN_AUDIO_SINK"))
		if s := configureAudio(ctx, "/sys/class/input", "/dev/snd", os.Getenv("HOME"), preferred); s != nil {
			values["audio"] = s
		}
	}
	if len(values) == 0 {
		return
	}
	_, span := tracer.Start(ctx, "settings.write")
	defer span.End()
	path, err := profileSettingsPath(dataDir())
	if err == nil {
		err = setSettings(path, values)
	}
	if err != nil {
		spanError(span, err)
		log.Printf("write the settings: %v", err)
	}
}

// sinkNames splits a comma-separated list of sink names into lower-case
// names, without spaces and empty names.
func sinkNames(list string) []string {
	var names []string
	for n := range strings.SplitSeq(list, ",") {
		if n = strings.ToLower(strings.TrimSpace(n)); n != "" {
			names = append(names, n)
		}
	}
	return names
}

// dataDir is where jellyfin-desktop keeps its profiles.
func dataDir() string {
	base := os.Getenv("XDG_DATA_HOME")
	if base == "" {
		base = filepath.Join(os.Getenv("HOME"), ".local", "share")
	}
	return filepath.Join(base, "jellyfin-desktop")
}

// waylandSocket returns the path of the compositor socket, as libwayland
// resolves it: an absolute WAYLAND_DISPLAY is used as is, otherwise it is a
// name in XDG_RUNTIME_DIR.
func waylandSocket(runtimeDir, display string) (string, error) {
	if display == "" {
		display = "wayland-0"
	}
	if filepath.IsAbs(display) {
		return display, nil
	}
	if runtimeDir == "" {
		return "", fmt.Errorf("XDG_RUNTIME_DIR is not set")
	}
	return filepath.Join(runtimeDir, display), nil
}

// waitForSocket waits until path is a socket. A timeout of 0 waits forever.
// It reports whether the socket appeared.
func waitForSocket(path string, timeout time.Duration) bool {
	start := time.Now()
	lastLog := time.Time{}
	for {
		if fi, err := os.Stat(path); err == nil && fi.Mode()&os.ModeSocket != 0 {
			return true
		}
		if timeout > 0 && time.Since(start) >= timeout {
			return false
		}
		if timeout == 0 && time.Since(lastLog) >= 30*time.Second {
			log.Printf("waiting for %s", path)
			lastLog = time.Now()
		}
		time.Sleep(100 * time.Millisecond)
	}
}

// nssFiles returns a passwd and a group file with one entry for uid and gid.
func nssFiles(uid, gid int, home string) (passwd, group string) {
	passwd = fmt.Sprintf("kiosk:x:%d:%d:kiosk:%s:/nonexistent\n", uid, gid, home)
	group = fmt.Sprintf("kiosk:x:%d:\n", gid)
	return passwd, group
}

// startBus starts dbus-daemon in the background and waits for its socket.
//
// dbus-daemon refuses to start if the uid has no passwd entry, and the pod
// can run as any uid. nss_wrapper gives dbus-daemon an entry for the
// current uid. Only dbus-daemon gets the preload. The daemon is a child of
// the launcher and serves every run of the client.
func startBus() error {
	passwd, group := nssFiles(os.Getuid(), os.Getgid(), os.Getenv("HOME"))
	if err := os.MkdirAll(nssDir, 0o700); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(nssDir, "passwd"), []byte(passwd), 0o600); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(nssDir, "group"), []byte(group), 0o600); err != nil {
		return err
	}
	_ = os.Remove(busSocket)

	cmd := exec.Command(dbusDaemon, "--session", "--address=unix:path="+busSocket,
		"--nofork", "--nopidfile", "--syslog-only")
	cmd.Env = append(os.Environ(),
		"LD_PRELOAD=libnss_wrapper.so",
		"NSS_WRAPPER_PASSWD="+filepath.Join(nssDir, "passwd"),
		"NSS_WRAPPER_GROUP="+filepath.Join(nssDir, "group"),
	)
	cmd.Stdout = os.Stderr
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start dbus-daemon: %w", err)
	}
	if !waitForSocket(busSocket, busWait) {
		return fmt.Errorf("dbus-daemon did not start within %s", busWait)
	}
	return nil
}
