package main

import (
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"unsafe"
)

// hdmiJack is one HDMI/DP audio output of a sound card.
type hdmiJack struct {
	cardID  string // ALSA card id, for example PCH
	cardNum int    // ALSA card number, for example 0
	pcm     int    // PCM device number, for example 3
	dev     int    // index in the ALSA "hdmi" device, for example 0
}

func (j hdmiJack) device() string {
	return fmt.Sprintf("alsa/hdmi:CARD=%s,DEV=%d", j.cardID, j.dev)
}

var hdmiJackName = regexp.MustCompile(`HDMI/DP,pcm=(\d+)$`)

// listHDMIJacks finds the HDMI/DP outputs from their jack input devices in
// sysfs (sysInput is /sys/class/input). The kernel creates one input device
// per HDMI PCM, named "<card name> HDMI/DP,pcm=<N>", with the sound card as
// its parent. ALSA numbers a card's HDMI devices in PCM order: on HDA
// Intel, PCM 3, 7, 8 and 9 are hdmi DEV=0, 1, 2 and 3.
func listHDMIJacks(sysInput string) ([]hdmiJack, error) {
	entries, err := os.ReadDir(sysInput)
	if err != nil {
		return nil, err
	}
	var jacks []hdmiJack
	for _, e := range entries {
		if !strings.HasPrefix(e.Name(), "event") {
			continue
		}
		dev := filepath.Join(sysInput, e.Name(), "device")
		name, err := os.ReadFile(filepath.Join(dev, "name"))
		if err != nil {
			continue
		}
		m := hdmiJackName.FindStringSubmatch(strings.TrimSpace(string(name)))
		if m == nil {
			continue
		}
		pcm, _ := strconv.Atoi(m[1])
		id, err1 := os.ReadFile(filepath.Join(dev, "device", "id"))
		num, err2 := os.ReadFile(filepath.Join(dev, "device", "number"))
		if err1 != nil || err2 != nil {
			continue
		}
		n, err := strconv.Atoi(strings.TrimSpace(string(num)))
		if err != nil {
			continue
		}
		jacks = append(jacks, hdmiJack{cardID: strings.TrimSpace(string(id)), cardNum: n, pcm: pcm})
	}
	sort.Slice(jacks, func(i, j int) bool {
		if jacks[i].cardNum != jacks[j].cardNum {
			return jacks[i].cardNum < jacks[j].cardNum
		}
		return jacks[i].pcm < jacks[j].pcm
	})
	next := map[int]int{}
	for i := range jacks {
		jacks[i].dev = next[jacks[i].cardNum]
		next[jacks[i].cardNum]++
	}
	return jacks, nil
}

// sinkCaps is what an HDMI sink (a TV or a receiver) can play, from its ELD.
type sinkCaps struct {
	name     string          // monitor name, for example "marantz-AVR"
	channels int             // most LPCM channels
	codecs   map[string]bool // compressed formats, as jellyfin-desktop names them
}

// CEA-861 audio format codes and the jellyfin-desktop passthrough keys.
var sadCodecs = map[byte]string{
	2:  "ac3",
	7:  "dts",
	10: "eac3",
	11: "dts-hd",
	12: "truehd", // MLP
}

// passthroughCodecs are all passthrough keys of jellyfin-desktop.
var passthroughCodecs = []string{"ac3", "dts", "eac3", "dts-hd", "truehd"}

// parseELD reads the sink's audio formats from an ELD (EDID-Like Data, the
// audio part of the EDID, as the HDA codec reports it). It reports false
// for an empty ELD, which means no sink, or a sink without audio.
//
// Layout: a 4-byte header with the baseline length in dwords at byte 2,
// then the baseline block: byte 4 bits 0-4 the monitor name length, byte 5
// bits 4-7 the number of short audio descriptors (SADs), the monitor name
// at byte 20 and then the SADs, 3 bytes each. SAD byte 0 has the format
// code in bits 3-6 and the channel count minus one in bits 0-2.
func parseELD(eld []byte) (sinkCaps, bool) {
	if len(eld) < 20 || eld[2] == 0 {
		return sinkCaps{}, false
	}
	mnl := int(eld[4] & 0x1f)
	sads := int(eld[5] >> 4)
	if 20+mnl > len(eld) {
		return sinkCaps{}, false
	}
	caps := sinkCaps{
		name:   strings.TrimRight(string(eld[20:20+mnl]), "\x00"),
		codecs: map[string]bool{},
	}
	for i := 0; i < sads; i++ {
		off := 20 + mnl + 3*i
		if off+3 > len(eld) {
			break
		}
		format := (eld[off] >> 3) & 0x0f
		channels := int(eld[off]&0x07) + 1
		if format == 1 && channels > caps.channels {
			caps.channels = channels
		}
		if codec, ok := sadCodecs[format]; ok {
			caps.codecs[codec] = true
		}
	}
	if caps.channels == 0 {
		caps.channels = 2 // every HDMI audio sink plays stereo LPCM
	}
	return caps, true
}

// probe tells whether something is connected to the jack, and returns the
// sink's ELD.
type probe func(hdmiJack) (connected bool, eld []byte, err error)

// audioChoice is the output to use and the sink on it.
type audioChoice struct {
	jack hdmiJack
	caps sinkCaps
	eld  bool // caps come from the ELD
}

// chooseHDMIOutput picks the HDMI output for audio. With preferred sink
// names, it returns the first output whose sink name contains one of them
// (case ignored), in the order of the list. Otherwise, or if no sink
// matches, it returns the first output whose sink reports audio in its ELD.
// If no sink does, it returns the first connected output, with stereo only.
// It reports false if nothing is connected.
func chooseHDMIOutput(jacks []hdmiJack, p probe, preferred []string) (audioChoice, bool, error) {
	var firstErr error
	var sinks []audioChoice
	var fallback *audioChoice
	for _, j := range jacks {
		connected, eld, err := p(j)
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		if caps, ok := parseELD(eld); ok {
			sinks = append(sinks, audioChoice{jack: j, caps: caps, eld: true})
		} else if connected && fallback == nil {
			fallback = &audioChoice{jack: j, caps: sinkCaps{channels: 2, codecs: map[string]bool{}}}
		}
	}
	for _, want := range preferred {
		want = strings.ToLower(strings.TrimSpace(want))
		if want == "" {
			continue
		}
		for _, c := range sinks {
			if strings.Contains(strings.ToLower(c.caps.name), want) {
				return c, true, nil
			}
		}
	}
	if len(sinks) > 0 {
		return sinks[0], true, nil
	}
	if fallback != nil {
		return *fallback, true, nil
	}
	return audioChoice{}, false, firstErr
}

// audioSettings returns the jellyfin-desktop audio settings for the choice:
// the "auto" device (ALSA default, which asoundrc points at the output),
// the most PCM channels the sink takes, and passthrough of every compressed
// format the sink decodes.
func audioSettings(c audioChoice) map[string]any {
	s := map[string]any{"device": "auto"}
	switch {
	case c.caps.channels >= 8:
		s["channels"] = "7.1,5.1,2.0"
	case c.caps.channels >= 6:
		s["channels"] = "5.1,2.0"
	default:
		s["channels"] = "2.0"
	}
	s["devicetype"] = "basic"
	for _, codec := range passthroughCodecs {
		on := c.caps.codecs[codec]
		if on {
			s["devicetype"] = "hdmi"
		}
		s["passthrough."+codec] = on
	}
	return s
}

// asoundrc returns an ALSA configuration that makes "default" the chosen
// HDMI output, with the sink's name as its description. For passthrough,
// mpv opens "default:AES0=...,AES3=...": the AES (IEC 958 channel status)
// arguments go on to the hdmi device. The defaults are those of hdmi.conf.
func asoundrc(c audioChoice) string {
	name := c.caps.name
	if name == "" {
		name = "HDMI " + strconv.Itoa(c.jack.dev)
	}
	desc := strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || r == '"' || r == '\\' {
			return -1
		}
		return r
	}, name) + " (HDMI)"
	return fmt.Sprintf(`# Written by the jellyfin-desktop launcher at every start.
pcm.!default {
	@args [ AES0 AES1 AES2 AES3 ]
	@args.AES0 { type integer default 0x04 }
	@args.AES1 { type integer default 0x82 }
	@args.AES2 { type integer default 0x00 }
	@args.AES3 { type integer default 0x02 }
	type empty
	slave.pcm {
		@func concat
		strings [ "hdmi:CARD=%s,DEV=%d,AES0=" $AES0 ",AES1=" $AES1 ",AES2=" $AES2 ",AES3=" $AES3 ]
	}
	hint {
		show on
		description "%s"
	}
}
`, c.jack.cardID, c.jack.dev, desc)
}

// ALSA control ABI (include/uapi/sound/asound.h), 64-bit layout.
const (
	ctlElemIfaceCard = 0
	ctlElemIfacePCM  = 3
	ctlNameLen       = 44
)

type ctlElemID struct {
	numid     uint32
	iface     int32
	device    uint32
	subdevice uint32
	name      [ctlNameLen]byte
	index     uint32
}

type ctlElemValue struct {
	id       ctlElemID
	indirect uint32
	_        uint32     // padding: the value union is 8-byte aligned
	value    [1024]byte // union value: integer.value[0] or bytes.data
	tstamp   [2]int64   // struct timespec
	reserved [128 - 16]byte
}

// sndrvCtlIoctlElemRead is _IOWR('U', 0x12, struct snd_ctl_elem_value).
var sndrvCtlIoctlElemRead = uintptr(3<<30 | uint32(unsafe.Sizeof(ctlElemValue{}))<<16 | 'U'<<8 | 0x12)

// readControl reads an ALSA control of the card into v.
func readControl(f *os.File, v *ctlElemValue) error {
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), sndrvCtlIoctlElemRead, uintptr(unsafe.Pointer(v)))
	if errno != 0 {
		return errno
	}
	return nil
}

// alsaProbe reads the jack control "HDMI/DP,pcm=<N> Jack" and the ELD
// control of the PCM from the card's control device in devSnd (/dev/snd).
// The control device belongs to the audio group, so this works without
// root.
func alsaProbe(devSnd string) probe {
	return func(j hdmiJack) (bool, []byte, error) {
		f, err := os.Open(filepath.Join(devSnd, fmt.Sprintf("controlC%d", j.cardNum)))
		if err != nil {
			return false, nil, err
		}
		defer f.Close()

		var jack ctlElemValue
		jack.id.iface = ctlElemIfaceCard
		copy(jack.id.name[:], fmt.Sprintf("HDMI/DP,pcm=%d Jack", j.pcm))
		if err := readControl(f, &jack); err != nil {
			return false, nil, fmt.Errorf("read the jack of pcm %d: %w", j.pcm, err)
		}
		connected := binary.NativeEndian.Uint64(jack.value[:8]) != 0

		var eld ctlElemValue
		eld.id.iface = ctlElemIfacePCM
		eld.id.device = uint32(j.pcm)
		copy(eld.id.name[:], "ELD")
		if err := readControl(f, &eld); err != nil {
			// No ELD control: use the jack only.
			return connected, nil, nil
		}
		size := 4 + 4*int(eld.value[2])
		if eld.value[2] == 0 || size > len(eld.value) {
			return connected, nil, nil
		}
		return connected, append([]byte(nil), eld.value[:size]...), nil
	}
}
