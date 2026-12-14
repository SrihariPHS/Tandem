package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"math"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestParseInputMatchesSwiftRules(t *testing.T) {
	f := func(v float32) []byte {
		b := make([]byte, 4)
		binary.BigEndian.PutUint32(b, math.Float32bits(v))
		return b
	}
	cat := func(parts ...[]byte) []byte { return bytes.Join(parts, nil) }
	cases := []struct {
		t  byte
		p  []byte
		ok bool
	}{
		{msgMouseMove, cat(f(0.5), f(1)), true},
		{msgMouseMove, cat(f(1.01), f(0)), false},
		{msgMouseMove, cat(f(float32(math.NaN())), f(0)), false},
		{msgMouseDown, cat([]byte{1}, f(0.2), f(0.3), []byte{2}), true},
		{msgMouseDown, cat([]byte{3}, f(0.2), f(0.3), []byte{1}), false},
		{msgScroll, cat(f(-120), f(40)), true},
		{msgScroll, cat(f(20000), f(0)), false},
		{msgKeyDown, []byte{0, 0, 0, 0, 0, 0, 0, 1, 'a'}, true},
		{msgKeyDown, []byte{1, 0, 0, 0, 0, 0, 0, 0}, false}, // code 256
		{msgKeyDown, []byte{0, 0, 0, 0, 0, 0, 0, 2, 'a'}, false},
		{msgKeyUp, []byte{0, 36, 0, 0, 0, 0}, true},
		{msgNav, []byte{6}, true},
		{msgNav, []byte{7}, false},
		{msgText, nil, false},
	}
	for i, c := range cases {
		if _, ok := parseInput(c.t, c.p); ok != c.ok {
			t.Errorf("case %d (type %#x): ok=%v want %v", i, c.t, ok, c.ok)
		}
	}
}

func TestCharKeyUsesUSLayout(t *testing.T) {
	for r, want := range map[rune]struct {
		code  uint16
		shift bool
	}{'a': {0, false}, 'Q': {12, true}, '1': {18, false}, '!': {18, true}, '/': {44, false}, '?': {44, true},
		' ': {49, false}, '\n': {36, false}, '~': {50, true}, '"': {39, true}, '5': {23, false}, '%': {23, true}} {
		code, shift, ok := charKey(r)
		if !ok || code != want.code || shift != want.shift {
			t.Errorf("%q: got %d,%v,%v want %d,%v", r, code, shift, ok, want.code, want.shift)
		}
		if _, ok := macKeys[code]; !ok {
			t.Errorf("%q maps to code %d with no evdev/VK entry", r, code)
		}
	}
	if _, _, ok := charKey('é'); ok {
		t.Error("non-ASCII must fall back to unicode typing")
	}
}

func sampleAUs(t *testing.T) []AU {
	f, err := os.Open("testdata/sample.h264")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	var aus []AU
	readAnnexB(f, &assembler{emit: func(a AU) { aus = append(aus, a) }})
	return aus
}

func TestAssemblerSplitsPicturesAndKeyframesCarrySPS(t *testing.T) {
	aus := sampleAUs(t)
	if len(aus) != 60 {
		t.Fatalf("got %d access units, want 60 (ffprobe count)", len(aus))
	}
	keys := 0
	for i, a := range aus {
		types := map[byte]bool{}
		for _, n := range splitAnnexB(a.Data) {
			types[n[0]&0x1f] = true
		}
		if a.Key {
			keys++
			if !types[7] || !types[8] || !types[5] {
				t.Errorf("keyframe %d lacks SPS/PPS/IDR: %v", i, types)
			}
		} else if types[5] {
			t.Errorf("AU %d has an IDR but is not marked key", i)
		}
	}
	if keys != 2 || !aus[0].Key {
		t.Errorf("want 2 keyframes starting the stream, got %d (first key=%v)", keys, aus[0].Key)
	}
}

// End to end: a host serving the sample, a MiniCast client, and the web
// bridge delivering the same frames to a WebSocket viewer.
func TestHostAndWebBridgeEndToEnd(t *testing.T) {
	key := "household-key-0123456789"
	h := &Host{Key: []byte(key), Capture: func(ctx context.Context) (*exec.Cmd, error) {
		return exec.CommandContext(ctx, "sh", "-c", "while true; do cat testdata/sample.h264; sleep 0.3; done"), nil
	}}
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	port := ln.Addr().(*net.TCPAddr).Port
	ln.Close()
	if err := h.Listen(port); err != nil {
		t.Skip("ports busy:", err)
	}

	// Wrong key is refused.
	c, err := net.Dial("tcp", net.JoinHostPort("127.0.0.1", itoa(port)))
	if err != nil {
		t.Fatal(err)
	}
	writeMsg(c, msgAuth, []byte("wrong"))
	if typ, _, _ := readMsg(bufio.NewReader(c), 64); typ != msgAuthFail {
		t.Fatalf("wrong key: got %#x", typ)
	}
	c.Close()

	cfg := &Config{ID: "me", Name: "Test", Key: key}
	s := &Server{cfg: cfg, phones: &Phones{sessions: map[string]*phoneSession{}}, host: h, hostPort: port, disc: &Discovery{peers: map[string]*Beacon{}}}
	srv := httptest.NewServer(s.Routes())
	defer srv.Close()

	// No key: refused. Rebinding-style Host header: refused.
	if r, _ := http.Get(srv.URL + "/api/devices"); r.StatusCode != 401 {
		t.Errorf("unauthenticated devices: %d", r.StatusCode)
	}
	req, _ := http.NewRequest("GET", srv.URL+"/", nil)
	req.Host = "evil.example.com"
	if r, _ := http.DefaultClient.Do(req); r.StatusCode != 403 {
		t.Errorf("foreign Host header: %d", r.StatusCode)
	}
	req, _ = http.NewRequest("GET", srv.URL+"/api/devices", nil)
	req.Header.Set("X-Tandem-Key", key)
	r, err := http.DefaultClient.Do(req)
	if err != nil || r.StatusCode != 200 {
		t.Fatalf("devices with key: %v %v", err, r)
	}
	var devs []Device
	json.NewDecoder(r.Body).Decode(&devs)
	if len(devs) != 1 || devs[0].ID != "screen:me" || devs[0].Status != "" {
		t.Fatalf("devices: %+v", devs)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, strings.Replace(srv.URL, "http", "ws", 1)+"/ws/view?target=screen:me",
		&websocket.DialOptions{HTTPHeader: http.Header{"X-Tandem-Key": {key}}})
	if err != nil {
		t.Fatal(err)
	}
	defer ws.CloseNow()
	ws.SetReadLimit(32 << 20)
	typ, data, err := ws.Read(ctx)
	if err != nil || typ != websocket.MessageText || !strings.Contains(string(data), `"ready"`) {
		t.Fatalf("first message: %v %s", err, data)
	}
	frames, keys := 0, 0
	for frames < 60 {
		typ, data, err := ws.Read(ctx)
		if err != nil {
			t.Fatalf("after %d frames: %v", frames, err)
		}
		if typ != websocket.MessageBinary || len(data) < 10 {
			continue
		}
		if frames == 0 && data[0] != msgFrameKey {
			t.Fatal("stream must start with a keyframe")
		}
		if data[0] == msgFrameKey {
			keys++
		}
		frames++
	}
	if keys < 1 {
		t.Errorf("no keyframes through the bridge")
	}

	// Input from the browser reaches the host's injector.
	inj := &recorder{}
	h.Inject = inj
	move := make([]byte, 9)
	move[0] = msgMouseMove
	binary.BigEndian.PutUint32(move[1:], math.Float32bits(0.25))
	binary.BigEndian.PutUint32(move[5:], math.Float32bits(0.75))
	ws.Write(ctx, websocket.MessageBinary, move)
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) && inj.count() == 0 {
		time.Sleep(20 * time.Millisecond)
	}
	if got := inj.last(); got.Kind != msgMouseMove || got.X != 0.25 || got.Y != 0.75 {
		t.Errorf("injected %+v", got)
	}
}

type recorder struct {
	mu  sync.Mutex
	got []Input
}

func (r *recorder) Inject(in Input) { r.mu.Lock(); r.got = append(r.got, in); r.mu.Unlock() }
func (r *recorder) Release()        {}
func (r *recorder) Close()          {}
func (r *recorder) count() int      { r.mu.Lock(); defer r.mu.Unlock(); return len(r.got) }
func (r *recorder) last() Input {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.got) == 0 {
		return Input{}
	}
	return r.got[len(r.got)-1]
}

func itoa(n int) string { return strconv.Itoa(n) }

func TestNodeAuthIsBoundToAddressAndTime(t *testing.T) {
	key := "household-key-0123456789"
	a := &net.TCPAddr{IP: net.ParseIP("192.168.1.10"), Port: 48480}
	b := &net.TCPAddr{IP: net.ParseIP("192.168.1.66"), Port: 48480}
	sig := nodeAuth(key, a.String())
	if !checkNodeAuth(key, sig, a) {
		t.Fatal("valid signature rejected")
	}
	if checkNodeAuth(key, sig, b) {
		t.Error("signature replayed to another address was accepted")
	}
	if checkNodeAuth("other-key-0123456789", sig, a) {
		t.Error("signature accepted under a different key")
	}
	old := "1000." + mac(key, "node", "1000", a.String())
	if checkNodeAuth(key, old, a) {
		t.Error("expired signature accepted")
	}
}

func TestProvePeerNeedsTheKey(t *testing.T) {
	key := "household-key-0123456789"
	mk := func(k string) *httptest.Server {
		s := &Server{cfg: &Config{ID: "p", Name: "Peer", Key: k}, phones: &Phones{sessions: map[string]*phoneSession{}},
			disc: &Discovery{peers: map[string]*Beacon{}}}
		return httptest.NewServer(s.Routes())
	}
	good, bad := mk(key), mk("impostor-key-0123456789")
	defer good.Close()
	defer bad.Close()
	if err := provePeer(context.Background(), key, strings.TrimPrefix(good.URL, "http://")); err != nil {
		t.Errorf("real peer failed to prove: %v", err)
	}
	if err := provePeer(context.Background(), key, strings.TrimPrefix(bad.URL, "http://")); err == nil {
		t.Error("impostor proved without the key")
	}
}

func TestSerialValidation(t *testing.T) {
	for _, s := range []string{"ZY22DEMO01", "192.168.1.5:5555", "emulator-5554"} {
		if !validSerial(s) {
			t.Errorf("%q rejected", s)
		}
	}
	for _, s := range []string{"", "a@b", "x%2540y", "a/b", strings.Repeat("a", 65)} {
		if validSerial(s) {
			t.Errorf("%q accepted", s)
		}
	}
}
