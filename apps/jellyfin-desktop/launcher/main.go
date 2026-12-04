// Command launcher starts Jellyfin Desktop in an image without a shell.
//
// It waits for the compositor's Wayland socket, writes the server address
// and the HDMI audio output into the default profile, starts a private
// D-Bus session bus, and then replaces itself with jellyfin-desktop, so
// that the client runs as PID 1 and gets SIGTERM directly.
//
// Environment:
//
//	QT_QPA_PLATFORM      if "wayland", wait for the Wayland socket
//	WAYLAND_WAIT         "0" skips the wait (the smoke test uses it)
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
package main

import (
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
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

	if os.Getenv("QT_QPA_PLATFORM") == "wayland" && os.Getenv("WAYLAND_WAIT") != "0" {
		socket, err := waylandSocket(os.Getenv("XDG_RUNTIME_DIR"), os.Getenv("WAYLAND_DISPLAY"))
		if err != nil {
			log.Fatal(err)
		}
		waitForSocket(socket, 0)
	}

	configure()

	if err := startBus(); err != nil {
		log.Printf("%v, continuing without a session bus", err)
	} else {
		os.Setenv("DBUS_SESSION_BUS_ADDRESS", "unix:path="+busSocket)
	}

	argv := append([]string{client}, os.Args[1:]...)
	err := syscall.Exec(client, argv, os.Environ())
	log.Fatalf("exec %s: %v", client, err)
}

// configure writes the server address and the detected audio output into
// the default profile. A failure is logged: the client starts anyway.
func configure() {
	values := map[string]map[string]any{}
	if url := os.Getenv("JELLYFIN_SERVER_URL"); url != "" {
		values["main"] = map[string]any{"userWebClient": url}
		log.Printf("server: %s", url)
	}
	if os.Getenv("JELLYFIN_AUDIO") == "hdmi" {
		var preferred []string
		if v := os.Getenv("JELLYFIN_AUDIO_SINK"); v != "" {
			preferred = strings.Split(v, ",")
		}
		if c, ok, err := detectAudio("/sys/class/input", "/dev/snd", preferred); err != nil {
			log.Printf("audio: %v, keeping the audio settings", err)
		} else if ok {
			// ALSA reads ~/.asoundrc. Without it, "default" is not
			// the HDMI output, so the settings stay as they are.
			rc := filepath.Join(os.Getenv("HOME"), ".asoundrc")
			if err := writeFile(rc, []byte(asoundrc(c))); err != nil {
				log.Printf("audio: write %s: %v, keeping the audio settings", rc, err)
			} else {
				values["audio"] = audioSettings(c)
			}
		}
	}
	if len(values) == 0 {
		return
	}
	path, err := profileSettingsPath(dataDir())
	if err == nil {
		err = setSettings(path, values)
	}
	if err != nil {
		log.Printf("write the settings: %v", err)
	}
}

// detectAudio finds the HDMI output with a sink connected now. It reports
// false if there is none.
func detectAudio(sysInput, devSnd string, preferred []string) (audioChoice, bool, error) {
	jacks, err := listHDMIJacks(sysInput)
	if err != nil {
		return audioChoice{}, false, err
	}
	if len(jacks) == 0 {
		return audioChoice{}, false, fmt.Errorf("no HDMI audio outputs")
	}
	c, ok, err := chooseHDMIOutput(jacks, alsaProbe(devSnd), preferred)
	if !ok {
		if err != nil {
			return audioChoice{}, false, err
		}
		log.Printf("audio: no HDMI sink connected, keeping the audio settings")
		return audioChoice{}, false, nil
	}
	if len(preferred) > 0 && !matchesAny(c.caps.name, preferred) {
		log.Printf("audio: no connected sink matches JELLYFIN_AUDIO_SINK=%s, using the first one", strings.Join(preferred, ","))
	}
	if c.eld {
		log.Printf("audio: %s on %s (pcm %d), %d channels, passthrough %v",
			c.caps.name, c.jack.device(), c.jack.pcm, c.caps.channels, sortedKeys(c.caps.codecs))
	} else {
		log.Printf("audio: %s (pcm %d) is connected but reports no ELD, using stereo",
			c.jack.device(), c.jack.pcm)
	}
	return c, true, nil
}

// matchesAny reports whether name contains one of the names, case ignored.
func matchesAny(name string, names []string) bool {
	for _, n := range names {
		n = strings.ToLower(strings.TrimSpace(n))
		if n != "" && strings.Contains(strings.ToLower(name), n) {
			return true
		}
	}
	return false
}

func sortedKeys(m map[string]bool) []string {
	var keys []string
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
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
// current uid. Only dbus-daemon gets the preload. The daemon stays a child
// of the client after the exec.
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
