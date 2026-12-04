package main

import (
	"context"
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
	b[5] = byte(len(sads)) << 4 // HDMI
	b[7] = 0x01                 // FL/FR
	b = append(b, name...)
	for _, s := range sads {
		b = append(b, s[:]...)
	}
	for len(b)%4 != 0 {
		b = append(b, 0)
	}
	b[2] = byte((len(b) - 4) / 4)
	// The ELD control is 512 bytes, zero after the ELD.
	return append(b, make([]byte, 512-len(b))...)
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
		want *sinkCaps
	}{
		{"marantz", marantzELD, &sinkCaps{"marantz-AVR", 2, []string{"ac3", "eac3", "truehd"}}},
		{"philips", philipsELD, &sinkCaps{"Philips FTV", 2, []string{"ac3", "dts"}}},
		{"7.1 lpcm", surroundELD, &sinkCaps{"AVR", 8, []string{"dts-hd"}}},
		{"no sads", makeELD("Monitor"), &sinkCaps{"Monitor", 0, nil}},
		{"empty", make([]byte, 512), nil},
		{"short", []byte{0x10, 0, 1, 0}, nil},
		{"nil", nil, nil},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := parseELD(tt.eld); !reflect.DeepEqual(got, tt.want) {
				t.Errorf("parseELD() = %+v; want %+v", got, tt.want)
			}
		})
	}
}

func TestParseELDTruncated(t *testing.T) {
	// A SAD count past the baseline must not read the zeros after it.
	b := makeELD("TV", sad(1, 2))
	b[5] = 9 << 4
	if got := parseELD(b); got == nil || got.channels != 2 || got.codecs != nil {
		t.Errorf("parseELD() = %+v; want stereo, no codecs", got)
	}
	b = makeELD("TV")
	b[4] = 31 // name past the baseline
	if got := parseELD(b); got != nil {
		t.Errorf("parseELD() = %+v; want nil", got)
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
	// an order that is not the PCM order, and one of a second card.
	jack := func(ev, pcm, id, num string) {
		dev := filepath.Join(sys, ev, "device")
		writeTestFile(t, filepath.Join(dev, "name"), "HDA Intel "+id+" HDMI/DP,pcm="+pcm+"\n")
		writeTestFile(t, filepath.Join(dev, "device", "id"), id+"\n")
		writeTestFile(t, filepath.Join(dev, "device", "number"), num+"\n")
	}
	jack("event10", "8", "PCH", "0")
	jack("event11", "3", "PCH", "0")
	jack("event12", "9", "PCH", "0")
	jack("event13", "7", "PCH", "0")
	jack("event20", "3", "NVidia", "1")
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
		{"NVidia", 1, 3, 0},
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

var pchJacks = []hdmiJack{{"PCH", 0, 3, 0}, {"PCH", 0, 7, 1}, {"PCH", 0, 8, 2}, {"PCH", 0, 9, 3}}

func TestChooseHDMIOutput(t *testing.T) {
	ioErr := errors.New("io error")
	tests := []struct {
		name      string
		results   map[int]probeResult // by PCM
		preferred []string
		wantDev   int  // -1: nothing chosen
		matched   bool // a preferred name matched
		wantErr   bool
	}{
		{"nothing connected", nil, nil, -1, false, false},
		{"sink on the second output", map[int]probeResult{7: {true, philipsELD, nil}}, nil, 1, false, false},
		{"sink with audio before a monitor without",
			map[int]probeResult{3: {true, nil, nil}, 8: {true, marantzELD, nil}}, nil, 2, false, false},
		{"connected without an ELD", map[int]probeResult{9: {true, nil, nil}}, nil, 3, false, false},
		{"error on one output", map[int]probeResult{3: {false, nil, ioErr}, 7: {true, marantzELD, nil}}, nil, 1, false, false},
		{"error and nothing connected", map[int]probeResult{3: {false, nil, ioErr}}, nil, -1, false, true},
		{"preferred amplifier on the second output",
			map[int]probeResult{3: {true, philipsELD, nil}, 7: {true, marantzELD, nil}}, []string{"marantz"}, 1, true, false},
		{"preferred names in order",
			map[int]probeResult{3: {true, philipsELD, nil}, 7: {true, marantzELD, nil}}, []string{"denon", "philips"}, 0, true, false},
		{"preferred sink not connected",
			map[int]probeResult{8: {true, philipsELD, nil}}, []string{"marantz"}, 2, false, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			p := func(j hdmiJack) (bool, []byte, error) {
				r := tt.results[j.pcm]
				return r.connected, r.eld, r.err
			}
			c, err := chooseHDMIOutput(pchJacks, p, tt.preferred)
			if (err != nil) != tt.wantErr {
				t.Fatalf("chooseHDMIOutput() error = %v; want error %v", err, tt.wantErr)
			}
			dev := -1
			if c != nil {
				dev = c.jack.dev
			}
			if dev != tt.wantDev {
				t.Errorf("chooseHDMIOutput() = DEV %d; want DEV %d", dev, tt.wantDev)
			}
			if c != nil && c.preferred != tt.matched {
				t.Errorf("chooseHDMIOutput().preferred = %v; want %v", c.preferred, tt.matched)
			}
		})
	}
}

func TestAudioSettings(t *testing.T) {
	tests := []struct {
		name       string
		eld        []byte
		channels   string
		devicetype string
		on         []string // passthrough codecs that are on
	}{
		{"marantz", marantzELD, "2.0", "hdmi", []string{"ac3", "eac3", "truehd"}},
		{"philips", philipsELD, "2.0", "hdmi", []string{"ac3", "dts"}},
		{"7.1 lpcm", surroundELD, "7.1,5.1,2.0", "hdmi", []string{"dts-hd"}},
		{"5.1 lpcm only", makeELD("TV", sad(1, 6)), "5.1,2.0", "basic", nil},
		{"no ELD", nil, "2.0", "basic", nil},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			want := map[string]any{"device": "auto", "channels": tt.channels, "devicetype": tt.devicetype}
			for _, c := range codecs {
				want["passthrough."+c.key] = false
			}
			for _, key := range tt.on {
				want["passthrough."+key] = true
			}
			if got := audioSettings(parseELD(tt.eld)); !reflect.DeepEqual(got, want) {
				t.Errorf("audioSettings() = %v; want %v", got, want)
			}
		})
	}
}

func TestAsoundrc(t *testing.T) {
	got := asoundrc(&audioChoice{jack: hdmiJack{"PCH", 0, 8, 2}, caps: parseELD(marantzELD)})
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
	got = asoundrc(&audioChoice{jack: hdmiJack{"PCH", 0, 3, 0}, caps: &sinkCaps{name: "TV \"55\"\\\n"}})
	if !strings.Contains(got, `description "TV 55 (HDMI)"`) {
		t.Errorf("asoundrc() did not clean the name:\n%s", got)
	}
	got = asoundrc(&audioChoice{jack: hdmiJack{"PCH", 0, 7, 1}})
	if !strings.Contains(got, `description "HDMI 1 (HDMI)"`) {
		t.Errorf("asoundrc() without a name:\n%s", got)
	}
}

func TestSinkNames(t *testing.T) {
	got := sinkNames(" Marantz, ,DENON ,")
	if want := []string{"marantz", "denon"}; !reflect.DeepEqual(got, want) {
		t.Errorf("sinkNames() = %q; want %q", got, want)
	}
	if got := sinkNames(""); got != nil {
		t.Errorf("sinkNames(\"\") = %q; want nil", got)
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

// TestConfigureAudioLive runs the detection on this machine's sound cards
// and writes the asoundrc to a temporary directory:
// LAUNCHER_LIVE_AUDIO=1 JELLYFIN_AUDIO_SINK=<name> go test -run Live -v
func TestConfigureAudioLive(t *testing.T) {
	if os.Getenv("LAUNCHER_LIVE_AUDIO") != "1" {
		t.Skip("set LAUNCHER_LIVE_AUDIO=1 to read the real sound cards")
	}
	home := t.TempDir()
	s := configureAudio(context.Background(), "/sys/class/input", "/dev/snd", home, sinkNames(os.Getenv("JELLYFIN_AUDIO_SINK")))
	if s == nil {
		t.Fatal("configureAudio() = nil")
	}
	rc, _ := os.ReadFile(filepath.Join(home, ".asoundrc"))
	t.Logf("settings %v\n%s", s, rc)
}
