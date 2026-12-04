package main

import (
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// fakeDRM points drmDir at a temporary directory with the given connector
// states and returns a function that changes a state.
func fakeDRM(t *testing.T, states map[string]string) func(name, status string) {
	t.Helper()
	dir := t.TempDir()
	old, oldPoll := drmDir, displayPoll
	drmDir, displayPoll = dir, 10*time.Millisecond
	t.Cleanup(func() { drmDir, displayPoll = old, oldPoll })
	set := func(name, status string) {
		if err := os.MkdirAll(filepath.Join(dir, name), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, name, "status"), []byte(status+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	for name, status := range states {
		set(name, status)
	}
	return set
}

func TestDisplayState(t *testing.T) {
	tests := []struct {
		name                  string
		states                map[string]string
		connected, connectors bool
	}{
		{"no DRM", nil, false, false},
		{"TV on", map[string]string{"card1-HDMI-A-1": "connected", "card1-Writeback-1": "unknown"}, true, true},
		{"TV off", map[string]string{"card1-HDMI-A-1": "disconnected", "card1-Writeback-1": "unknown"}, false, true},
		{"second port", map[string]string{"card1-HDMI-A-1": "disconnected", "card1-HDMI-A-2": "connected"}, true, true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			fakeDRM(t, tt.states)
			if c, n := displayState(); c != tt.connected || n != tt.connectors {
				t.Errorf("displayState() = %v, %v; want %v, %v", c, n, tt.connected, tt.connectors)
			}
		})
	}
}

func TestWaitForDisplay(t *testing.T) {
	fakeDRM(t, map[string]string{"card1-HDMI-A-1": "connected"})
	if since := waitForDisplay(); !since.IsZero() {
		t.Errorf("waitForDisplay() with a display = %v; want the zero time", since)
	}

	fakeDRM(t, nil)
	if since := waitForDisplay(); !since.IsZero() {
		t.Errorf("waitForDisplay() without DRM = %v; want the zero time", since)
	}

	set := fakeDRM(t, map[string]string{"card1-HDMI-A-1": "disconnected"})
	done := make(chan time.Time)
	go func() { done <- waitForDisplay() }()
	select {
	case <-done:
		t.Fatal("waitForDisplay() returned without a display")
	case <-time.After(100 * time.Millisecond):
	}
	on := time.Now()
	set("card1-HDMI-A-1", "connected")
	select {
	case since := <-done:
		if since.IsZero() || since.After(on) {
			t.Errorf("waitForDisplay() = %v; want a time before the TV came on (%v)", since, on)
		}
	case <-time.After(time.Second):
		t.Fatal("waitForDisplay() did not see the display")
	}
}

func TestWaitForNewSocket(t *testing.T) {
	path := filepath.Join(t.TempDir(), "wayland-1")
	l, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	time.Sleep(20 * time.Millisecond)

	// The socket is older than the display: wait for the timeout.
	start := time.Now()
	waitForNewSocket(path, time.Now(), 200*time.Millisecond)
	if d := time.Since(start); d < 200*time.Millisecond {
		t.Errorf("returned after %v for an old socket; want the timeout", d)
	}

	// A socket created after the display: return at once.
	start = time.Now()
	waitForNewSocket(path, start.Add(-time.Second), 5*time.Second)
	if d := time.Since(start); d > time.Second {
		t.Errorf("returned after %v for a new socket; want at once", d)
	}
}
