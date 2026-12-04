package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func readJSON(t *testing.T, path string) map[string]any {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var v map[string]any
	if err := json.Unmarshal(b, &v); err != nil {
		t.Fatalf("%s: %v", path, err)
	}
	return v
}

func TestProfileSettingsPathNew(t *testing.T) {
	dir := t.TempDir()
	path, err := profileSettingsPath(dir)
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(dir, "profiles", "kiosk", "jellyfin-desktop.conf"); path != want {
		t.Errorf("path = %s; want %s", path, want)
	}
	if got := readJSON(t, filepath.Join(dir, "profiles.json"))["defaultProfile"]; got != "kiosk" {
		t.Errorf("defaultProfile = %v; want kiosk", got)
	}
	if got := readJSON(t, filepath.Join(dir, "profiles", "kiosk", "profile.json"))["name"]; got != "Kiosk" {
		t.Errorf("profile name = %v; want Kiosk", got)
	}
}

func TestProfileSettingsPathExisting(t *testing.T) {
	dir := t.TempDir()
	writeTestFile(t, filepath.Join(dir, "profiles.json"), `{"defaultProfile": "a1b2"}`)
	writeTestFile(t, filepath.Join(dir, "profiles", "a1b2", "profile.json"), `{"name": "Living room"}`)
	path, err := profileSettingsPath(dir)
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(dir, "profiles", "a1b2", "jellyfin-desktop.conf"); path != want {
		t.Errorf("path = %s; want %s", path, want)
	}
	if got := readJSON(t, filepath.Join(dir, "profiles.json"))["defaultProfile"]; got != "a1b2" {
		t.Errorf("defaultProfile = %v; want a1b2", got)
	}
}

func TestProfileSettingsPathMissingProfile(t *testing.T) {
	dir := t.TempDir()
	writeTestFile(t, filepath.Join(dir, "profiles.json"), `{"defaultProfile": "gone"}`)
	path, err := profileSettingsPath(dir)
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(dir, "profiles", "kiosk", "jellyfin-desktop.conf"); path != want {
		t.Errorf("path = %s; want %s", path, want)
	}
}

func TestSetSettingsNew(t *testing.T) {
	path := filepath.Join(t.TempDir(), "jellyfin-desktop.conf")
	if err := setSettings(path, map[string]map[string]any{"main": {"userWebClient": "https://jf"}}); err != nil {
		t.Fatal(err)
	}
	doc := readJSON(t, path)
	if doc["version"] != float64(settingsVersion) {
		t.Errorf("version = %v; want %d", doc["version"], settingsVersion)
	}
	if got := doc["sections"].(map[string]any)["main"].(map[string]any)["userWebClient"]; got != "https://jf" {
		t.Errorf("userWebClient = %v", got)
	}
}

func TestSetSettingsKeepsOtherKeys(t *testing.T) {
	path := filepath.Join(t.TempDir(), "jellyfin-desktop.conf")
	writeTestFile(t, path, `{
    "sections": {
        "audio": {"device": "auto", "normalize": false},
        "video": {"refreshrate.auto_switch": true}
    },
    "version": 6
}`)
	err := setSettings(path, map[string]map[string]any{
		"audio": {"device": "alsa/hdmi:CARD=PCH,DEV=0", "passthrough.ac3": true},
	})
	if err != nil {
		t.Fatal(err)
	}
	doc := readJSON(t, path)
	if doc["version"] != float64(6) {
		t.Errorf("version = %v; want 6, the file's own", doc["version"])
	}
	sections := doc["sections"].(map[string]any)
	audio := sections["audio"].(map[string]any)
	if audio["device"] != "alsa/hdmi:CARD=PCH,DEV=0" || audio["passthrough.ac3"] != true {
		t.Errorf("audio = %v", audio)
	}
	if audio["normalize"] != false {
		t.Errorf("audio.normalize = %v; want false, kept", audio["normalize"])
	}
	if sections["video"].(map[string]any)["refreshrate.auto_switch"] != true {
		t.Errorf("video section not kept: %v", sections["video"])
	}
	if _, err := os.Stat(path + ".tmp"); !os.IsNotExist(err) {
		t.Errorf("temporary file left: %v", err)
	}
}

func TestSetSettingsBrokenFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "jellyfin-desktop.conf")
	writeTestFile(t, path, `{not json`)
	if err := setSettings(path, map[string]map[string]any{"main": {"a": "b"}}); err == nil {
		t.Error("setSettings() on a broken file = nil; want an error")
	}
	if b, _ := os.ReadFile(path); string(b) != `{not json` {
		t.Errorf("broken file changed to %q", b)
	}
}
