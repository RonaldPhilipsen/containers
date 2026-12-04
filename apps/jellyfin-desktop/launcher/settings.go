package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
)

// settingsVersion is the settings file version of jellyfin-desktop 2.1. It
// is used only for a new file: an existing file keeps its own version,
// because the client resets a file whose version it does not expect.
const settingsVersion = 7

// profileSettingsPath returns the settings file of the default profile under
// dataDir (~/.local/share/jellyfin-desktop). If there is no default profile,
// it creates the profile "kiosk" and makes it the default.
func profileSettingsPath(dataDir string) (string, error) {
	id := ""
	if b, err := os.ReadFile(filepath.Join(dataDir, "profiles.json")); err == nil {
		var p struct {
			DefaultProfile string `json:"defaultProfile"`
		}
		if json.Unmarshal(b, &p) == nil {
			id = p.DefaultProfile
		}
	}
	if id != "" {
		if fi, err := os.Stat(filepath.Join(dataDir, "profiles", id)); err == nil && fi.IsDir() {
			return filepath.Join(dataDir, "profiles", id, "jellyfin-desktop.conf"), nil
		}
	}

	id = "kiosk"
	dir := filepath.Join(dataDir, "profiles", id)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	if err := writeJSON(filepath.Join(dir, "profile.json"), map[string]any{"name": "Kiosk"}); err != nil {
		return "", err
	}
	if err := writeJSON(filepath.Join(dataDir, "profiles.json"), map[string]any{"defaultProfile": id}); err != nil {
		return "", err
	}
	return filepath.Join(dir, "jellyfin-desktop.conf"), nil
}

// setSettings sets section.key = value for every entry in values, in the
// settings file at path. It keeps every other key and the file's version.
// A missing file gets the version of jellyfin-desktop 2.1.
func setSettings(path string, values map[string]map[string]any) error {
	doc := map[string]any{}
	if b, err := os.ReadFile(path); err == nil && len(b) > 0 {
		if err := json.Unmarshal(b, &doc); err != nil {
			return fmt.Errorf("parse %s: %w", path, err)
		}
	} else if err != nil && !os.IsNotExist(err) {
		return err
	}
	if _, ok := doc["version"]; !ok {
		doc["version"] = settingsVersion
	}
	sections, _ := doc["sections"].(map[string]any)
	if sections == nil {
		sections = map[string]any{}
		doc["sections"] = sections
	}
	for section, kv := range values {
		sec, _ := sections[section].(map[string]any)
		if sec == nil {
			sec = map[string]any{}
			sections[section] = sec
		}
		for k, v := range kv {
			sec[k] = v
		}
	}
	return writeJSON(path, doc)
}

// writeJSON writes v to path as indented JSON.
func writeJSON(path string, v any) error {
	b, err := json.MarshalIndent(v, "", "    ")
	if err != nil {
		return err
	}
	return writeFile(path, append(b, '\n'))
}

// writeFile writes data to path through a temporary file and a rename, so
// a crash never leaves a half-written file.
func writeFile(path string, data []byte) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
