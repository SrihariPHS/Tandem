package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

// AU is one encoded picture in Annex-B form; keyframes carry SPS/PPS.
type AU struct {
	Data []byte
	Key  bool
	PTS  int64 // capture wall clock, microseconds
}

var startCode = []byte{0, 0, 0, 1}

// assembler groups a raw H.264 NAL stream into access units.
type assembler struct {
	au     [][]byte
	hasVCL bool
	sps    []byte
	pps    []byte
	emit   func(AU)
}

func (a *assembler) nal(n []byte) {
	if len(n) == 0 {
		return
	}
	t := n[0] & 0x1f
	vcl := t == 1 || t == 5
	// A new picture starts at a non-VCL NAL after slices, or at a slice whose
	// first_mb_in_slice is 0 (ue(v) 0 encodes as a single leading 1 bit).
	if a.hasVCL && (!vcl || (len(n) > 1 && n[1]&0x80 != 0)) {
		a.flush()
	}
	switch t {
	case 7:
		a.sps = append([]byte(nil), n...)
	case 8:
		a.pps = append([]byte(nil), n...)
	case 9: // access unit delimiter carries nothing a decoder needs here
		return
	}
	a.au = append(a.au, n)
	if vcl {
		a.hasVCL = true
	}
}

func (a *assembler) flush() {
	if !a.hasVCL {
		return
	}
	key, hasSPS := false, false
	for _, n := range a.au {
		switch n[0] & 0x1f {
		case 5:
			key = true
		case 7:
			hasSPS = true
		}
	}
	var out bytes.Buffer
	if key && !hasSPS && a.sps != nil && a.pps != nil {
		out.Write(startCode)
		out.Write(a.sps)
		out.Write(startCode)
		out.Write(a.pps)
	}
	for _, n := range a.au {
		out.Write(startCode)
		out.Write(n)
	}
	a.au, a.hasVCL = nil, false
	a.emit(AU{Data: out.Bytes(), Key: key, PTS: time.Now().UnixMicro()})
}

// readAnnexB feeds NALs from r into a. A NAL is complete when the next start
// code arrives, or when the pipe goes quiet (encoders write whole packets).
// shortcut: the quiet-pipe rule can split a NAL if the encoder stalls >8 ms
// mid-write; the next keyframe repairs it. Upgrade to a framed muxer if seen.
func readAnnexB(r io.Reader, a *assembler) error {
	chunks := make(chan []byte, 64)
	errc := make(chan error, 1)
	go func() {
		for {
			buf := make([]byte, 256*1024)
			n, err := r.Read(buf)
			if n > 0 {
				chunks <- buf[:n]
			}
			if err != nil {
				errc <- err
				close(chunks)
				return
			}
		}
	}()
	var pending []byte
	quiet := time.NewTimer(time.Hour)
	drain := func(final bool) {
		for {
			first := bytes.Index(pending, []byte{0, 0, 1})
			if first < 0 {
				if len(pending) > 3 {
					pending = pending[len(pending)-3:]
				}
				return
			}
			next := bytes.Index(pending[first+3:], []byte{0, 0, 1})
			if next < 0 {
				if final {
					a.nal(bytes.TrimRight(pending[first+3:], "\x00"))
					pending = nil
					a.flush()
				}
				return
			}
			end := first + 3 + next
			a.nal(bytes.TrimRight(pending[first+3:end], "\x00"))
			pending = pending[end:]
		}
	}
	for {
		select {
		case c, ok := <-chunks:
			if !ok {
				drain(true)
				return <-errc
			}
			pending = append(pending, c...)
			drain(false)
			quiet.Reset(8 * time.Millisecond)
		case <-quiet.C:
			drain(true)
		}
	}
}

// captureCommand picks the screen grabber for this OS and session. maxWidth
// keeps big displays affordable to encode on small CPUs.
func captureCommand(ctx context.Context, maxWidth int) (*exec.Cmd, error) {
	x264 := []string{"-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency",
		"-g", "60", "-pix_fmt", "yuv420p", "-profile:v", "baseline", "-bf", "0"}
	scale := fmt.Sprintf("scale='min(%d,iw)':-2", maxWidth)
	switch runtime.GOOS {
	case "linux":
		if os.Getenv("WAYLAND_DISPLAY") != "" {
			if p, err := exec.LookPath("wf-recorder"); err == nil {
				return exec.CommandContext(ctx, p, "-y", "-c", "libx264", "-m", "h264", "-x", "yuv420p", "-b", "0",
					"-p", "preset=ultrafast", "-p", "tune=zerolatency", "-p", "g=60",
					"-F", scale, "-f", "pipe:1"), nil
			}
			return nil, errors.New("install wf-recorder to share a Wayland screen")
		}
		if d := os.Getenv("DISPLAY"); d != "" {
			ff, err := findFFmpeg()
			if err != nil {
				return nil, err
			}
			args := append([]string{"-loglevel", "error", "-f", "x11grab", "-framerate", "30", "-i", d, "-vf", scale}, x264...)
			return exec.CommandContext(ctx, ff, append(args, "-f", "h264", "pipe:1")...), nil
		}
		return nil, errors.New("no graphical session found (WAYLAND_DISPLAY or DISPLAY)")
	case "windows":
		ff, err := findFFmpeg()
		if err != nil {
			return nil, err
		}
		args := append([]string{"-loglevel", "error", "-f", "gdigrab", "-framerate", "30", "-draw_mouse", "1", "-i", "desktop", "-vf", scale}, x264...)
		return exec.CommandContext(ctx, ff, append(args, "-f", "h264", "pipe:1")...), nil
	}
	return nil, errors.New("screen sharing on this system is handled by the Tandem app")
}

func findFFmpeg() (string, error) {
	if exe, err := os.Executable(); err == nil {
		for _, name := range []string{"ffmpeg", "ffmpeg.exe"} {
			p := filepath.Join(filepath.Dir(exe), name)
			if _, err := os.Stat(p); err == nil {
				return p, nil
			}
		}
	}
	if p, err := exec.LookPath("ffmpeg"); err == nil {
		return p, nil
	}
	// winget's links folder, which a process started before the install
	// does not have on its PATH yet.
	if runtime.GOOS == "windows" {
		p := filepath.Join(os.Getenv("LOCALAPPDATA"), "Microsoft", "WinGet", "Links", "ffmpeg.exe")
		if _, err := os.Stat(p); err == nil {
			return p, nil
		}
	}
	if runtime.GOOS == "windows" {
		return "", errors.New("install ffmpeg (winget install Gyan.FFmpeg), then restart Tandem")
	}
	return "", errors.New("install ffmpeg to share this screen")
}

// lastLine keeps the tail of a capture process's stderr for error messages.
type lastLine struct{ b []byte }

func (l *lastLine) Write(p []byte) (int, error) {
	l.b = append(l.b, p...)
	if len(l.b) > 4096 {
		l.b = l.b[len(l.b)-4096:]
	}
	return len(p), nil
}
func (l *lastLine) String() string {
	lines := strings.Split(strings.TrimSpace(string(l.b)), "\n")
	return strings.TrimSpace(lines[len(lines)-1])
}
