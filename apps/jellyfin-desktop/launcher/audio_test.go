package main

import (
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"unsafe"
)

// makeELD builds an ELD as the HDA codec reports it.
func makeELD(name string, sads ...[3]byte) []byte {
	b := make([]byte, 20)
	b[0] = 2 << 3 // ELD version 2
	b[4] = 3<<5 | byte(len(name))
	b[5] = byte(len(sads))<<4 | 0<<2 // HDMI
	b[7] = 0x01                      // FL/FR
	b = append(b, name...)
	for _, s := range sads {
		b = append(b, s[:]...)
	}
	for len(b)%4 != 0 {
		b = append(b, 0)
	}
	b[2] = byte((len(b) - 4) / 4)
	return b
}

// sad builds a short audio descriptor.
func sad(format, channels byte) [3]byte {
	return [3]byte{format<<3 | (channels - 1), 0x07, 0x07}
}

// The sinks on the two kiosks, from /proc/asound/card0/eld#*.
var (
	marantzELD  = makeELD("marantz-AVR", sad(1, 2), sad(2, 6), sad(10, 8), sad(12, 8))
	philipsELD  = makeELD("Philips FTV", sad(1, 2), sad(2, 6), sad(7, 2))
	surroundELD = makeELD("AVR", sad(1, 8), sad(11, 8))
)

func TestParseELD(t *testing.T) {
	tests := []struct {
		name string
		eld  []byte
		want sinkCaps
		ok   bool
	}{
		{"marantz", marantzELD, sinkCaps{"marantz-AVR", 2, map[string]bool{"ac3": true, "eac3": true, "truehd": true}}, true},
		{"philips", philipsELD, sinkCaps{"Philips FTV", 2, map[string]bool{"ac3": true, "dts": true}}, true},
		{"7.1 lpcm", surroundELD, sinkCaps{"AVR", 8, map[string]bool{"dts-hd": true}}, true},
		{"no sads", makeELD("Monitor"), sinkCaps{"Monitor", 2, map[string]bool{}}, true},
		{"empty", make([]byte, 64), sinkCaps{}, false},
		{"short", []byte{0x10, 0, 1, 0}, sinkCaps{}, false},
		{"nil", nil, sinkCaps{}, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, ok := parseELD(tt.eld)
			if ok != tt.ok || !reflect.DeepEqual(got, tt.want) {
				t.Errorf("parseELD() = %+v, %v; want %+v, %v", got, ok, tt.want, tt.ok)
			}
		})
	}
}

func TestParseELDTruncated(t *testing.T) {
	// A SAD count past the end of the data must not panic.
	b := makeELD("TV", sad(1, 2))
	b[5] = 9 << 4
	if _, ok := parseELD(b); !ok {
		t.Error("parseELD() = false; want true")
	}
	b = makeELD("TV")
	b[4] = 31 // name past the end
	if _, ok := parseELD(b); ok {
		t.Error("parseELD() = true; want false")
	}
}

// writeTestFile writes data to path and creates its directory.
func writeTestFile(t *testing.T, path, data string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(data), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestListHDMIJacks(t *testing.T) {
	sys := t.TempDir()
	// The jack input devices of HDA Intel PCH, as on the kiosk nodes, in
	// an order that is not the PCM order.
	for ev, pcm := range map[string]string{"event10": "8", "event11": "3", "event12": "9", "event13": "7"} {
		dev := filepath.Join(sys, ev, "device")
		writeTestFile(t, filepath.Join(dev, "name"), "HDA Intel PCH HDMI/DP,pcm="+pcm+"\n")
		writeTestFile(t, filepath.Join(dev, "device", "id"), "PCH\n")
		writeTestFile(t, filepath.Join(dev, "device", "number"), "0\n")
	}
	// Devices that are not HDMI jacks.
	writeTestFile(t, filepath.Join(sys, "event0", "device", "name"), "Power Button\n")
	writeTestFile(t, filepath.Join(sys, "event14", "device", "name"), "HDA Intel PCH Headphone\n")
	writeTestFile(t, filepath.Join(sys, "mice", "device", "name"), "HDMI/DP,pcm=1\n")

	got, err := listHDMIJacks(sys)
	if err != nil {
		t.Fatal(err)
	}
	want := []hdmiJack{
		{"PCH", 0, 3, 0},
		{"PCH", 0, 7, 1},
		{"PCH", 0, 8, 2},
		{"PCH", 0, 9, 3},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("listHDMIJacks() = %+v; want %+v", got, want)
	}
}

type probeResult struct {
	connected bool
	eld       []byte
	err       error
}

func fakeProbe(results map[int]probeResult) probe {
	return func(j hdmiJack) (bool, []byte, error) {
		r := results[j.pcm]
		return r.connected, r.eld, r.err
	}
}

var pchJacks = []hdmiJack{{"PCH", 0, 3, 0}, {"PCH", 0, 7, 1}, {"PCH", 0, 8, 2}, {"PCH", 0, 9, 3}}

func TestChooseHDMIOutput(t *testing.T) {
	ioErr := errors.New("io error")
	tests := []struct {
		name      string
		results   map[int]probeResult
		preferred []string
		wantDev   string
		wantELD   bool
		ok        bool
		wantErr   bool
	}{
		{"nothing connected", map[int]probeResult{}, nil, "", false, false, false},
		{"sink on the second output", map[int]probeResult{7: {true, philipsELD, nil}}, nil, "alsa/hdmi:CARD=PCH,DEV=1", true, true, false},
		{"sink with audio wins over a monitor without",
			map[int]probeResult{3: {true, nil, nil}, 8: {true, marantzELD, nil}}, nil, "alsa/hdmi:CARD=PCH,DEV=2", true, true, false},
		{"connected without an ELD", map[int]probeResult{9: {true, nil, nil}}, nil, "alsa/hdmi:CARD=PCH,DEV=3", false, true, false},
		{"error on one output", map[int]probeResult{3: {false, nil, ioErr}, 7: {true, marantzELD, nil}}, nil, "alsa/hdmi:CARD=PCH,DEV=1", true, true, false},
		{"error and nothing connected", map[int]probeResult{3: {false, nil, ioErr}}, nil, "", false, false, true},
		{"preferred amplifier on the second sink",
			map[int]probeResult{3: {true, philipsELD, nil}, 7: {true, marantzELD, nil}}, []string{"Marantz"}, "alsa/hdmi:CARD=PCH,DEV=1", true, true, false},
		{"preferred names in order",
			map[int]probeResult{3: {true, philipsELD, nil}, 7: {true, marantzELD, nil}}, []string{"denon", " philips "}, "alsa/hdmi:CARD=PCH,DEV=0", true, true, false},
		{"preferred sink not connected",
			map[int]probeResult{8: {true, philipsELD, nil}}, []string{"marantz"}, "alsa/hdmi:CARD=PCH,DEV=2", true, true, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			c, ok, err := chooseHDMIOutput(pchJacks, fakeProbe(tt.results), tt.preferred)
			if ok != tt.ok || (err != nil) != tt.wantErr {
				t.Fatalf("chooseHDMIOutput() ok = %v, err = %v; want %v, error %v", ok, err, tt.ok, tt.wantErr)
			}
			if !ok {
				return
			}
			if c.jack.device() != tt.wantDev || c.eld != tt.wantELD {
				t.Errorf("chooseHDMIOutput() = %s, eld %v; want %s, eld %v", c.jack.device(), c.eld, tt.wantDev, tt.wantELD)
			}
		})
	}
}

func TestAudioSettings(t *testing.T) {
	jack := hdmiJack{"PCH", 0, 3, 0}
	tests := []struct {
		name string
		eld  []byte
		want map[string]any
	}{
		{"marantz", marantzELD, map[string]any{
			"device": "auto", "devicetype": "hdmi", "channels": "2.0",
			"passthrough.ac3": true, "passthrough.eac3": true, "passthrough.truehd": true,
			"passthrough.dts": false, "passthrough.dts-hd": false,
		}},
		{"philips", philipsELD, map[string]any{
			"device": "auto", "devicetype": "hdmi", "channels": "2.0",
			"passthrough.ac3": true, "passthrough.dts": true,
			"passthrough.eac3": false, "passthrough.dts-hd": false, "passthrough.truehd": false,
		}},
		{"7.1 lpcm", surroundELD, map[string]any{
			"device": "auto", "devicetype": "hdmi", "channels": "7.1,5.1,2.0",
			"passthrough.dts-hd": true,
			"passthrough.ac3":    false, "passthrough.dts": false, "passthrough.eac3": false, "passthrough.truehd": false,
		}},
		{"5.1 lpcm only", makeELD("TV", sad(1, 6)), map[string]any{
			"device": "auto", "devicetype": "basic", "channels": "5.1,2.0",
			"passthrough.ac3": false, "passthrough.dts": false, "passthrough.eac3": false,
			"passthrough.dts-hd": false, "passthrough.truehd": false,
		}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			caps, ok := parseELD(tt.eld)
			if !ok {
				t.Fatal("parseELD() = false")
			}
			got := audioSettings(audioChoice{jack: jack, caps: caps, eld: true})
			if !reflect.DeepEqual(got, tt.want) {
				t.Errorf("audioSettings() = %v; want %v", got, tt.want)
			}
		})
	}
}

// The ioctl number holds the struct size, so the struct must match the
// kernel's struct snd_ctl_elem_value on 64-bit Linux.
func TestCtlElemValueLayout(t *testing.T) {
	var v ctlElemValue
	if got := unsafe.Sizeof(v); got != 1224 {
		t.Errorf("sizeof(ctlElemValue) = %d; want 1224", got)
	}
	if got := unsafe.Offsetof(v.value); got != 72 {
		t.Errorf("offsetof(value) = %d; want 72", got)
	}
	if sndrvCtlIoctlElemRead != 0xc4c85512 {
		t.Errorf("SNDRV_CTL_IOCTL_ELEM_READ = %#x; want 0xc4c85512", sndrvCtlIoctlElemRead)
	}
}

func TestAsoundrc(t *testing.T) {
	caps, _ := parseELD(marantzELD)
	got := asoundrc(audioChoice{jack: hdmiJack{"PCH", 0, 8, 2}, caps: caps, eld: true})
	for _, want := range []string{
		`pcm.!default {`,
		`strings [ "hdmi:CARD=PCH,DEV=2,AES0=" $AES0 ",AES1=" $AES1 ",AES2=" $AES2 ",AES3=" $AES3 ]`,
		`description "marantz-AVR (HDMI)"`,
	} {
		if !strings.Contains(got, want) {
			t.Errorf("asoundrc() has no %q:\n%s", want, got)
		}
	}
	// A name with quotes, or no name, still gives a valid string.
	got = asoundrc(audioChoice{jack: hdmiJack{"PCH", 0, 3, 0}, caps: sinkCaps{name: "TV \"55\"\\\n"}})
	if !strings.Contains(got, `description "TV 55 (HDMI)"`) {
		t.Errorf("asoundrc() did not clean the name:\n%s", got)
	}
	got = asoundrc(audioChoice{jack: hdmiJack{"PCH", 0, 7, 1}})
	if !strings.Contains(got, `description "HDMI 1 (HDMI)"`) {
		t.Errorf("asoundrc() without a name:\n%s", got)
	}
}

// TestDetectAudioLive runs the detection on this machine's sound cards and
// writes the asoundrc to ASOUNDRC_DIR, for a check with aplay:
// LAUNCHER_LIVE_AUDIO=1 ASOUNDRC_DIR=/tmp/x go test -run Live -v
func TestDetectAudioLive(t *testing.T) {
	if os.Getenv("LAUNCHER_LIVE_AUDIO") != "1" {
		t.Skip("set LAUNCHER_LIVE_AUDIO=1 to read the real sound cards")
	}
	c, ok, err := detectAudio("/sys/class/input", "/dev/snd", nil)
	if err != nil || !ok {
		t.Fatalf("detectAudio() = %v, %v", ok, err)
	}
	t.Logf("settings %v", audioSettings(c))
	if dir := os.Getenv("ASOUNDRC_DIR"); dir != "" {
		if err := writeFile(filepath.Join(dir, ".asoundrc"), []byte(asoundrc(c))); err != nil {
			t.Fatal(err)
		}
	}
}
