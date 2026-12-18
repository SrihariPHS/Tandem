package main

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log"
	"math/rand"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// Phones mirrors Android devices attached to this machine over adb, using the
// scrcpy server (same protocol and options as the Mac app's PhoneStream).
type Phones struct {
	adb, server, version string
	mu                   sync.Mutex
	scanMu               sync.Mutex
	scanned              time.Time
	list                 []PhoneInfo
	sessions             map[string]*phoneSession
}

type PhoneInfo struct {
	Serial string `json:"serial"`
	Name   string `json:"name"`
}

func NewPhones() *Phones {
	p := &Phones{sessions: map[string]*phoneSession{}}
	p.adb = findTool("adb", []string{"~/Library/Android/sdk/platform-tools", "~/.local/bin", "/opt/homebrew/bin",
		"~/AppData/Local/Android/Sdk/platform-tools", "/usr/bin"})
	if scrcpy := findTool("scrcpy", []string{"~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"}); scrcpy != "" {
		real, _ := filepath.EvalSymlinks(scrcpy)
		dir := filepath.Dir(real)
		for _, cand := range []string{filepath.Join(dir, "scrcpy-server"), filepath.Join(dir, "../share/scrcpy/scrcpy-server"),
			"/usr/share/scrcpy/scrcpy-server", "/usr/local/share/scrcpy/scrcpy-server"} {
			if _, err := os.Stat(cand); err == nil {
				p.server = cand
				break
			}
		}
		if out, err := exec.Command(scrcpy, "--version").Output(); err == nil {
			if m := regexp.MustCompile(`scrcpy (\d+\.\d+(\.\d+)?)`).FindSubmatch(out); m != nil {
				p.version = string(m[1])
			}
		}
	}

	return p
}

func findTool(name string, dirs []string) string {
	exe := name
	if runtime.GOOS == "windows" {
		exe += ".exe"
	}
	if p, err := exec.LookPath(exe); err == nil {
		return p
	}
	home, _ := os.UserHomeDir()
	for _, d := range dirs {
		p := filepath.Join(strings.Replace(d, "~", home, 1), exe)
		if _, err := os.Stat(p); err == nil {
			return p
		}
	}
	return ""
}

func (p *Phones) Ready() string {
	switch {
	case p.adb == "":
		return "Install Android platform-tools (adb) to mirror a phone here."
	case p.server == "" || p.version == "":
		return "Install scrcpy to mirror a phone here."
	case !strings.HasPrefix(p.version, "5."):
		return "Tandem needs scrcpy 5 to mirror phones (found " + p.version + ")."
	}
	return ""
}

func (p *Phones) scan() {
	p.scanMu.Lock()
	defer p.scanMu.Unlock()
	if p.adb == "" || time.Since(p.scanned) < 3*time.Second {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, p.adb, "devices", "-l").Output()
	var list []PhoneInfo
	if err == nil {
		for _, line := range strings.Split(string(out), "\n")[1:] {
			f := strings.Fields(line)
			if len(f) < 2 || f[1] != "device" {
				continue
			}
			name := f[0]
			for _, kv := range f[2:] {
				if v, ok := strings.CutPrefix(kv, "model:"); ok {
					name = strings.ReplaceAll(v, "_", " ")
				}
			}
			list = append(list, PhoneInfo{Serial: f[0], Name: name})
		}
	}
	p.mu.Lock()
	p.list = list
	p.mu.Unlock()
	p.scanned = time.Now()
}

func (p *Phones) List() []PhoneInfo {
	p.scan()
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]PhoneInfo(nil), p.list...)
}

// Subscribe joins (or starts) the mirror for serial. Call the returned
// function to leave; the session stops a few seconds after the last viewer.
func (p *Phones) Subscribe(serial string, maxSize int) (*phoneSession, *phoneViewer, func(), error) {
	if msg := p.Ready(); msg != "" {
		return nil, nil, nil, errors.New(msg)
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	v := &phoneViewer{frames: make(chan AU, 8), sizes: make(chan [2]int, 4), needKey: true}
	s := p.sessions[serial]
	if s == nil || !s.join(v) {
		s = &phoneSession{phones: p, serial: serial, viewers: map[*phoneViewer]bool{}}
		p.sessions[serial] = s
		s.join(v)
		go s.run(maxSize)
	}
	return s, v, func() { s.leave(v) }, nil
}

type phoneViewer struct {
	frames  chan AU
	sizes   chan [2]int
	needKey bool
	err     error
}

type phoneSession struct {
	phones  *Phones
	serial  string
	mu      sync.Mutex
	viewers map[*phoneViewer]bool
	control net.Conn
	w, h    int
	down    bool
	cancel  context.CancelFunc
	ended   bool // stopping or stopped: new viewers start a fresh session
	idle    *time.Timer
}

// join adds a viewer; false when the session is shutting down.
func (s *phoneSession) join(v *phoneViewer) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ended {
		return false
	}
	if s.idle != nil {
		s.idle.Stop()
		s.idle = nil
	}
	s.viewers[v] = true
	if s.w > 0 {
		v.sizes <- [2]int{s.w, s.h}
		s.sendLocked([]byte{17}) // reset video: newcomer needs a keyframe
	}
	return true
}

func (s *phoneSession) leave(v *phoneViewer) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.viewers, v)
	if len(s.viewers) == 0 && s.idle == nil {
		s.idle = time.AfterFunc(4*time.Second, func() {
			s.mu.Lock()
			defer s.mu.Unlock()
			if len(s.viewers) == 0 && s.cancel != nil {
				s.ended = true
				s.cancel()
			}
		})
	}
}

func (s *phoneSession) adb(ctx context.Context, args ...string) (string, error) {
	out, err := exec.CommandContext(ctx, s.phones.adb, append([]string{"-s", s.serial}, args...)...).CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("adb %s: %s", args[0], strings.TrimSpace(string(out)))
	}
	return strings.TrimSpace(string(out)), nil
}

func (s *phoneSession) run(maxSize int) {
	ctx, cancel := context.WithCancel(context.Background())
	s.mu.Lock()
	s.cancel = cancel
	if s.ended { // stopped before it started
		cancel()
	}
	s.mu.Unlock()
	err := s.stream(ctx, maxSize)
	cancel()
	s.mu.Lock()
	s.ended = true
	if err != nil && ctx.Err() == nil {
		log.Printf("phone %s: %v", s.serial, err)
	}
	for v := range s.viewers {
		v.err = err
		close(v.frames)
	}
	s.viewers = map[*phoneViewer]bool{}
	s.mu.Unlock()
}

func (s *phoneSession) stream(ctx context.Context, maxSize int) error {
	scid := fmt.Sprintf("%08x", rand.Int31n(0x7fffffff)+1)
	remote := "/data/local/tmp/tandem-" + scid + ".jar"
	// Cleanup gets its own deadline when it runs, not when the session began.
	later := func(args ...string) {
		ctx, stop := context.WithTimeout(context.Background(), 10*time.Second)
		defer stop()
		s.adb(ctx, args...)
	}
	if _, err := s.adb(ctx, "push", s.phones.server, remote); err != nil {
		return err
	}
	defer later("shell", "rm", "-f", remote)
	port, err := s.adb(ctx, "forward", "tcp:0", "localabstract:scrcpy_"+scid)
	if err != nil {
		return err
	}
	defer later("forward", "--remove", "tcp:"+port)
	server := exec.CommandContext(ctx, s.phones.adb, "-s", s.serial, "shell", "CLASSPATH="+remote, "app_process", "/",
		"com.genymobile.scrcpy.Server", s.phones.version, "scid="+scid, "tunnel_forward=true", "audio=false",
		"power_on=true", "clipboard_autosync=false", fmt.Sprintf("max_size=%d", maxSize), "max_fps=60",
		"send_device_meta=false", "video_codec=h264")
	if err := server.Start(); err != nil {
		return err
	}
	defer func() { server.Process.Kill(); server.Wait() }()
	var video net.Conn
	for i := 0; i < 75 && video == nil; i++ {
		time.Sleep(80 * time.Millisecond)
		c, err := net.Dial("tcp", "127.0.0.1:"+port)
		if err != nil {
			continue
		}
		c.SetReadDeadline(time.Now().Add(2 * time.Second))
		var b [1]byte
		if _, err := io.ReadFull(c, b[:]); err == nil && b[0] == 0 {
			video = c
		} else {
			c.Close()
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
	}
	if video == nil {
		return errors.New("the phone could not start its video stream; unlock it and try again")
	}
	defer video.Close()
	control, err := net.Dial("tcp", "127.0.0.1:"+port)
	if err != nil {
		return err
	}
	defer control.Close()
	go io.Copy(io.Discard, control) // device messages (clipboard etc.) are unused
	s.mu.Lock()
	s.control = control
	s.mu.Unlock()
	go func() { <-ctx.Done(); video.Close(); control.Close() }()

	video.SetReadDeadline(time.Time{})
	r := bufio.NewReaderSize(video, 1<<20)
	codec := make([]byte, 4)
	if _, err := io.ReadFull(r, codec); err != nil || string(codec) != "h264" {
		return errors.New("unexpected video codec from the phone")
	}
	var config []byte
	head := make([]byte, 12)
	for {
		if _, err := io.ReadFull(r, head); err != nil {
			return err
		}
		bits := binary.BigEndian.Uint64(head)
		n := int(binary.BigEndian.Uint32(head[8:]))
		if bits>>63 == 1 { // session: new size (rotation, fold)
			w := int(bits & 0xffffffff)
			s.mu.Lock()
			s.w, s.h = w, n
			for v := range s.viewers {
				select {
				case v.sizes <- [2]int{w, n}:
				default:
				}
			}
			s.mu.Unlock()
			config = nil
			continue
		}
		if n <= 0 || n > 16<<20 {
			return errors.New("corrupt phone stream")
		}
		payload := make([]byte, n)
		if _, err := io.ReadFull(r, payload); err != nil {
			return err
		}
		if bits&(1<<62) != 0 {
			config = payload
			continue
		}
		key := bits&(1<<61) != 0
		if key {
			payload = append(append([]byte(nil), config...), payload...)
		}
		s.publish(AU{Data: payload, Key: key, PTS: int64(bits & (1<<61 - 1))})
	}
}

func (s *phoneSession) publish(au AU) {
	s.mu.Lock()
	defer s.mu.Unlock()
	behind := false
	for v := range s.viewers {
		if v.needKey && !au.Key {
			continue
		}
		select {
		case v.frames <- au:
			v.needKey = false
		default:
			v.needKey, behind = true, true
		}
	}
	if behind {
		s.sendLocked([]byte{17})
	}
}

func (s *phoneSession) sendLocked(b []byte) {
	if s.control != nil {
		s.control.SetWriteDeadline(time.Now().Add(2 * time.Second))
		s.control.Write(b)
	}
}

// Android key codes for the keys a desktop keyboard sends as codes, not text.
var androidKeys = map[uint16]uint32{36: 66, 76: 66, 51: 67, 117: 112, 48: 61, 53: 111,
	123: 21, 124: 22, 125: 20, 126: 19, 115: 122, 119: 123, 116: 92, 121: 93}

// Input maps a protocol event onto scrcpy control messages.
func (s *phoneSession) Input(in Input) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.w == 0 {
		return
	}
	pos := make([]byte, 12)
	binary.BigEndian.PutUint32(pos, uint32(in.X*float32(s.w-1)))
	binary.BigEndian.PutUint32(pos[4:], uint32(in.Y*float32(s.h-1)))
	binary.BigEndian.PutUint16(pos[8:], uint16(s.w))
	binary.BigEndian.PutUint16(pos[10:], uint16(s.h))
	touch := func(action byte) {
		m := []byte{2, action, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe} // pointer id -2: generic finger
		m = append(m, pos...)
		pressure := []byte{0xff, 0xff}
		if action == 1 {
			pressure = []byte{0, 0}
		}
		m = append(m, pressure...)
		s.sendLocked(append(m, make([]byte, 8)...)) // action button, buttons
	}
	key := func(code uint32) {
		m := make([]byte, 14)
		binary.BigEndian.PutUint32(m[2:], code)
		up := append([]byte(nil), m...)
		up[1] = 1
		s.sendLocked(append(m, up...))
	}
	switch in.Kind {
	case msgMouseDown:
		if in.Button == 1 {
			key(4) // right click is Back, as in scrcpy
			return
		}
		s.down = true
		touch(0)
	case msgMouseMove:
		if s.down {
			touch(2)
		}
	case msgMouseUp:
		if s.down {
			s.down = false
			touch(1)
		}
	case msgScroll:
		clamp := func(v float32) []byte {
			d := max(-1, min(1, v/18/16))
			b := make([]byte, 2)
			binary.BigEndian.PutUint16(b, uint16(int16(d*32767)))
			return b
		}
		m := append([]byte{3}, pos...)
		m = append(append(m, clamp(in.X)...), clamp(in.Y)...)
		s.sendLocked(append(m, 0, 0, 0, 0))
	case msgKeyDown:
		if in.Text != "" && in.Flags&(flagCommand|flagControl) == 0 && androidKeys[in.Code] == 0 {
			s.typeLocked(in.Text)
		} else if code := androidKeys[in.Code]; code != 0 {
			key(code)
		}
	case msgText:
		s.typeLocked(in.Text)
	case msgNav:
		if in.Code == 6 {
			s.sendLocked([]byte{11}) // rotate
			return
		}
		key([]uint32{4, 3, 187, 26, 25, 24}[in.Code])
	case msgKeyframeReq:
		s.sendLocked([]byte{17})
	}
}

// typeLocked sends text in pieces scrcpy accepts (300 bytes, whole runes).
func (s *phoneSession) typeLocked(text string) {
	for len(text) > 0 {
		n := min(len(text), 300)
		for n < len(text) && !utf8.RuneStart(text[n]) {
			n--
		}
		b := []byte(text[:n])
		text = text[n:]
		m := make([]byte, 5, 5+len(b))
		m[0] = 1
		binary.BigEndian.PutUint32(m[1:], uint32(len(b)))
		s.sendLocked(append(m, b...))
	}
}
