package main

import (
	"bytes"
	"cmp"
	"context"
	"encoding/binary"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"unsafe"
)

// configureAudio finds the HDMI output for audio, makes it the ALSA default
// in home/.asoundrc and returns the jellyfin-desktop audio settings for its
// sink. It returns nil if there is no HDMI sink or a step fails: the
// settings then stay as they are. preferred holds lower-case sink names.
func configureAudio(ctx context.Context, sysInput, devSnd, home string, preferred []string) map[string]any {
	_, span := tracer.Start(ctx, "audio.detect")
	defer span.End()
	jacks, err := listHDMIJacks(sysInput)
	var c *audioChoice
	if err == nil {
		c, err = chooseHDMIOutput(jacks, alsaProbe(devSnd), preferred)
	}
	recordSink(c)
	switch {
	case err != nil:
		spanError(span, err)
		log.Printf("audio: %v, keeping the audio settings", err)
		return nil
	case c == nil:
		log.Printf("audio: no HDMI sink connected, keeping the audio settings")
		return nil
	}
	span.SetAttributes(sinkAttributes(c)...)
	if len(preferred) > 0 && !c.preferred {
		log.Printf("audio: no connected sink matches JELLYFIN_AUDIO_SINK, using the first one")
	}
	if c.caps == nil {
		log.Printf("audio: %s on %s reports no ELD, using stereo", c.name(), c.jack.pcmName())
	} else {
		log.Printf("audio: %s on %s, %d channels, passthrough %v",
			c.name(), c.jack.pcmName(), c.caps.channels, c.caps.codecs)
	}

	// ALSA reads ~/.asoundrc. Without it, "default" is not the HDMI
	// output, so the settings stay as they are.
	rc := filepath.Join(home, ".asoundrc")
	if err := writeFile(rc, []byte(asoundrc(c))); err != nil {
		spanError(span, err)
		log.Printf("audio: %v, keeping the audio settings", err)
		return nil
	}
	return audioSettings(c.caps)
}

// hdmiJack is one HDMI/DP audio output of a sound card.
type hdmiJack struct {
	cardID  string // ALSA card id, for example PCH
	cardNum int    // ALSA card number, for example 0
	pcm     int    // PCM device number, for example 3
	dev     int    // index in the ALSA "hdmi" device, for example 0
}

// pcmName is the ALSA name of the output, for example hdmi:CARD=PCH,DEV=0.
func (j hdmiJack) pcmName() string {
	return fmt.Sprintf("hdmi:CARD=%s,DEV=%d", j.cardID, j.dev)
}

var hdmiJackName = regexp.MustCompile(`HDMI/DP,pcm=(\d+)$`)

// listHDMIJacks finds the HDMI/DP outputs from their jack input devices in
// sysfs (sysInput is /sys/class/input). The kernel creates one input device
// per HDMI PCM, named "<card name> HDMI/DP,pcm=<N>", with the sound card as
// its parent.
//
// The ALSA "hdmi" device numbers a card's HDMI PCMs in PCM order (alsa-lib
// cards/HDA-Intel.conf: DEV=0, 1, 2 and 3 are PCM 3, 7, 8 and 9), so the
// index in the sorted list is the DEV number.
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
		m := hdmiJackName.FindStringSubmatch(readAttr(filepath.Join(dev, "name")))
		if m == nil {
			continue
		}
		pcm, _ := strconv.Atoi(m[1])
		id := readAttr(filepath.Join(dev, "device", "id"))
		num, err := strconv.Atoi(readAttr(filepath.Join(dev, "device", "number")))
		if id == "" || err != nil {
			continue
		}
		jacks = append(jacks, hdmiJack{cardID: id, cardNum: num, pcm: pcm})
	}
	slices.SortFunc(jacks, func(a, b hdmiJack) int {
		return cmp.Or(cmp.Compare(a.cardNum, b.cardNum), cmp.Compare(a.pcm, b.pcm))
	})
	for i := range jacks {
		if i > 0 && jacks[i].cardNum == jacks[i-1].cardNum {
			jacks[i].dev = jacks[i-1].dev + 1
		}
	}
	return jacks, nil
}

// readAttr returns the trimmed content of a sysfs attribute, or "".
func readAttr(path string) string {
	b, _ := os.ReadFile(path)
	return strings.TrimSpace(string(b))
}

// sinkCaps is what an HDMI sink (a TV or a receiver) can play, from its ELD.
type sinkCaps struct {
	name     string   // monitor name, for example "marantz-AVR"
	channels int      // most LPCM channels, 0 if it lists none
	codecs   []string // compressed formats, as jellyfin-desktop names them
}

// codecs maps the CEA-861 audio format codes to the passthrough keys of
// jellyfin-desktop, in the order of its settings.
var codecs = []struct {
	format byte
	key    string
}{
	{2, "ac3"},
	{7, "dts"},
	{10, "eac3"},
	{11, "dts-hd"},
	{12, "truehd"}, // MLP
}

// parseELD reads the sink's audio formats from an ELD (EDID-Like Data, the
// audio part of the EDID, as the HDA codec reports it). It returns nil for
// an empty ELD, which means no sink, or a sink without audio.
//
// Layout: a 4-byte header with the baseline length in dwords at byte 2,
// then the baseline block: byte 4 bits 0-4 the monitor name length, byte 5
// bits 4-7 the number of short audio descriptors (SADs), the monitor name
// at byte 20 and then the SADs, 3 bytes each. SAD byte 0 has the format
// code in bits 3-6 and the channel count minus one in bits 0-2.
func parseELD(eld []byte) *sinkCaps {
	if len(eld) < 20 || eld[2] == 0 {
		return nil
	}
	eld = eld[:min(len(eld), 4+4*int(eld[2]))]
	mnl := int(eld[4] & 0x1f)
	if 20+mnl > len(eld) {
		return nil
	}
	caps := &sinkCaps{name: strings.TrimRight(string(eld[20:20+mnl]), "\x00")}
	formats := map[byte]bool{}
	for i := range int(eld[5] >> 4) {
		off := 20 + mnl + 3*i
		if off+3 > len(eld) {
			break
		}
		format := (eld[off] >> 3) & 0x0f
		formats[format] = true
		if format == 1 { // LPCM
			caps.channels = max(caps.channels, int(eld[off]&0x07)+1)
		}
	}
	for _, c := range codecs {
		if formats[c.format] {
			caps.codecs = append(caps.codecs, c.key)
		}
	}
	return caps
}

// audioChoice is the output to use and the sink on it.
type audioChoice struct {
	jack      hdmiJack
	caps      *sinkCaps // nil: connected, but no ELD
	preferred bool      // the sink matches a preferred name
}

// name is the sink's name, or the output's if the sink has none.
func (c *audioChoice) name() string {
	if c.caps != nil && c.caps.name != "" {
		return c.caps.name
	}
	return "HDMI " + strconv.Itoa(c.jack.dev)
}

// probe tells whether something is connected to the jack, and returns the
// raw ELD control of its PCM (nil if there is none).
type probe func(hdmiJack) (connected bool, eld []byte, err error)

// chooseHDMIOutput picks the HDMI output for audio:
//  1. the first sink whose name contains a preferred name (lower case), in
//     the order of the list
//  2. else the first sink that reports audio in its ELD
//  3. else the first connected output, without caps
//
// It returns nil if nothing is connected. A probe error counts only if no
// output is found.
func chooseHDMIOutput(jacks []hdmiJack, p probe, preferred []string) (*audioChoice, error) {
	var firstErr error
	var sinks []*audioChoice
	var connected *audioChoice
	for _, j := range jacks {
		ok, eld, err := p(j)
		if err != nil {
			firstErr = cmp.Or(firstErr, err)
			continue
		}
		if caps := parseELD(eld); caps != nil {
			sinks = append(sinks, &audioChoice{jack: j, caps: caps})
			if len(preferred) == 0 {
				break
			}
		} else if ok && connected == nil {
			connected = &audioChoice{jack: j}
		}
	}
	for _, want := range preferred {
		for _, c := range sinks {
			if strings.Contains(strings.ToLower(c.caps.name), want) {
				c.preferred = true
				return c, nil
			}
		}
	}
	switch {
	case len(sinks) > 0:
		return sinks[0], nil
	case connected != nil:
		return connected, nil
	}
	return nil, firstErr
}

// audioSettings returns the jellyfin-desktop audio settings for a sink
// (nil caps: stereo, no passthrough). The device is "auto", which is ALSA
// default, and asoundrc points that at the chosen output.
func audioSettings(caps *sinkCaps) map[string]any {
	if caps == nil {
		caps = &sinkCaps{}
	}
	s := map[string]any{"device": "auto", "devicetype": "basic"}
	// Not "auto": the client also sends this setting to the server as
	// MaxAudioChannels (2 for "2.0", 6 for anything else), so "auto" would
	// make the server transcode to 5.1 for a stereo sink.
	switch {
	case caps.channels >= 8:
		s["channels"] = "7.1,5.1,2.0"
	case caps.channels >= 6:
		s["channels"] = "5.1,2.0"
	default:
		s["channels"] = "2.0"
	}
	if len(caps.codecs) > 0 {
		s["devicetype"] = "hdmi"
	}
	for _, c := range codecs {
		s["passthrough."+c.key] = slices.Contains(caps.codecs, c.key)
	}
	return s
}

// asoundrc returns an ALSA configuration that makes "default" the chosen
// HDMI output, with the sink's name as its description. For passthrough,
// mpv opens "default:AES0=...,AES3=...": the AES (IEC 958 channel status)
// arguments go on to the hdmi device. The defaults are those of hdmi.conf.
func asoundrc(c *audioChoice) string {
	desc := strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || r == '"' || r == '\\' {
			return -1
		}
		return r
	}, c.name())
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
		strings [ "%s,AES0=" $AES0 ",AES1=" $AES1 ",AES2=" $AES2 ",AES3=" $AES3 ]
	}
	hint {
		show on
		description "%s (HDMI)"
	}
}
`, c.jack.pcmName(), desc)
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

// readControl reads the control with the given interface, device and name
// from an open card control device.
func readControl(f *os.File, iface int32, device int, name string) (*ctlElemValue, error) {
	v := &ctlElemValue{}
	v.id.iface = iface
	v.id.device = uint32(device)
	copy(v.id.name[:], name)
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), sndrvCtlIoctlElemRead, uintptr(unsafe.Pointer(v)))
	if errno != 0 {
		return nil, fmt.Errorf("read %q: %w", name, errno)
	}
	return v, nil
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
		jack, err := readControl(f, ctlElemIfaceCard, 0, fmt.Sprintf("HDMI/DP,pcm=%d Jack", j.pcm))
		if err != nil {
			return false, nil, err
		}
		connected := binary.NativeEndian.Uint64(jack.value[:8]) != 0
		eld, err := readControl(f, ctlElemIfacePCM, j.pcm, "ELD")
		if err != nil {
			return connected, nil, nil // no ELD control: the jack only
		}
		return connected, bytes.Clone(eld.value[:]), nil
	}
}
