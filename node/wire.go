package main

// MiniCast wire protocol, byte-compatible with Sources/MacStream/Wire.swift.
// Every message on both TCP connections: [type u8][length u32 BE][payload].

import (
	"bufio"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"io"
	"math"
	"net"
	"net/netip"
)

const (
	msgFrameKey    = 0x01
	msgFrameDelta  = 0x02
	msgAuth        = 0x10
	msgAuthOK      = 0x11
	msgAuthFail    = 0x12
	msgMouseMove   = 0x20
	msgMouseDown   = 0x21
	msgMouseUp     = 0x22
	msgScroll      = 0x23
	msgKeyDown     = 0x24
	msgKeyUp       = 0x25
	msgKeyframeReq = 0x28
	// Tandem-only (browser and phone): not sent to Mac hosts.
	msgText = 0x30 // utf8 text to type
	msgNav  = 0x31 // u8: 0 back, 1 home, 2 recents, 3 power, 4 vol down, 5 vol up, 6 rotate
)

var errOversized = errors.New("frame too large")

func writeMsg(w io.Writer, t byte, payload []byte) error {
	buf := make([]byte, 5+len(payload))
	buf[0] = t
	binary.BigEndian.PutUint32(buf[1:5], uint32(len(payload)))
	copy(buf[5:], payload)
	_, err := w.Write(buf)
	return err
}

func readMsg(r *bufio.Reader, max int) (byte, []byte, error) {
	var head [5]byte
	if _, err := io.ReadFull(r, head[:]); err != nil {
		return 0, nil, err
	}
	n := binary.BigEndian.Uint32(head[1:])
	if int64(n) > int64(max) {
		return 0, nil, errOversized
	}
	payload := make([]byte, n)
	_, err := io.ReadFull(r, payload)
	return head[0], payload, err
}

func tokenMatches(got, want []byte) bool {
	return len(want) > 0 && subtle.ConstantTimeCompare(got, want) == 1
}

// privateAddr mirrors StreamWire.allows: loopback, RFC1918, Tailscale CGNAT, ULA.
func privateAddr(addr net.Addr) bool {
	ap, err := netip.ParseAddrPort(addr.String())
	if err != nil {
		return false
	}
	a := ap.Addr().Unmap()
	if a.IsLoopback() || a.IsPrivate() {
		return true
	}
	return netip.MustParsePrefix("100.64.0.0/10").Contains(a)
}

// Input is a validated remote input event (same rules as RemoteInput in Swift).
type Input struct {
	Kind   byte // msgMouseMove ... msgKeyUp, msgText, msgNav
	Button byte
	X, Y   float32 // normalized 0...1 (scroll: deltas in points)
	Clicks byte
	Code   uint16
	Flags  uint32
	Text   string
}

func f32(b []byte) float32 { return math.Float32frombits(binary.BigEndian.Uint32(b)) }

func parseInput(t byte, p []byte) (Input, bool) {
	in := Input{Kind: t}
	unit := func(v float32) bool { return v >= 0 && v <= 1 }
	switch t {
	case msgMouseMove:
		if len(p) != 8 {
			return in, false
		}
		in.X, in.Y = f32(p), f32(p[4:])
		return in, unit(in.X) && unit(in.Y)
	case msgMouseDown, msgMouseUp:
		if len(p) != 10 {
			return in, false
		}
		in.Button, in.X, in.Y, in.Clicks = p[0], f32(p[1:]), f32(p[5:]), min(p[9], 3)
		return in, in.Button <= 2 && unit(in.X) && unit(in.Y)
	case msgScroll:
		if len(p) != 8 {
			return in, false
		}
		in.X, in.Y = f32(p), f32(p[4:])
		ok := func(v float32) bool { return !math.IsNaN(float64(v)) && math.Abs(float64(v)) <= 10000 }
		return in, ok(in.X) && ok(in.Y)
	case msgKeyDown:
		if len(p) < 8 {
			return in, false
		}
		in.Code, in.Flags = binary.BigEndian.Uint16(p), binary.BigEndian.Uint32(p[2:])
		n := int(binary.BigEndian.Uint16(p[6:]))
		if in.Code >= 256 || n != len(p)-8 || n > 1024 {
			return in, false
		}
		in.Text = string(p[8:])
		return in, true
	case msgKeyUp:
		if len(p) != 6 {
			return in, false
		}
		in.Code, in.Flags = binary.BigEndian.Uint16(p), binary.BigEndian.Uint32(p[2:])
		return in, in.Code < 256
	case msgText:
		if len(p) == 0 || len(p) > 4096 {
			return in, false
		}
		in.Text = string(p)
		return in, true
	case msgNav:
		if len(p) != 1 || p[0] > 6 {
			return in, false
		}
		in.Code = uint16(p[0])
		return in, true
	}
	return in, false
}

// Mac modifier bits as sent by NSEvent.ModifierFlags (and by the web viewer).
const (
	flagShift   = 1 << 17
	flagControl = 1 << 18
	flagOption  = 1 << 19
	flagCommand = 1 << 20
)

// splitAnnexB returns NAL units (without start codes).
func splitAnnexB(b []byte) [][]byte {
	var nals [][]byte
	start := -1
	for i := 0; i+2 < len(b); {
		if b[i] == 0 && b[i+1] == 0 && b[i+2] == 1 {
			if start >= 0 {
				end := i
				if end > start && b[end-1] == 0 {
					end--
				}
				nals = append(nals, b[start:end])
			}
			i += 3
			start = i
			continue
		}
		i++
	}
	if start >= 0 && start < len(b) {
		nals = append(nals, b[start:])
	}
	return nals
}
