package main

import (
	"bufio"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"embed"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

//go:embed web
var webFiles embed.FS

type Server struct {
	cfg       *Config
	cfgMu     sync.Mutex
	phones    *Phones
	disc      *Discovery
	host      *Host // nil when this machine does not share its screen here
	hostMu    sync.Mutex
	probe     func() (int, string)
	checked   time.Time
	hostPort  int // MiniCast port others use to view this machine (0: none)
	hostError string
	webPort   int
}

func (s *Server) session() string {
	m := hmac.New(sha256.New, []byte(s.cfg.Key))
	m.Write([]byte("tandem-web-session"))
	return hex.EncodeToString(m.Sum(nil))
}

// allowed: private network, a sane Host header (blocks DNS rebinding), and the
// household key (cookie from /api/login, or a header for node-to-node calls).
func (s *Server) allowed(r *http.Request) (ok bool, loopback bool) {
	ap, err := netip.ParseAddrPort(r.RemoteAddr)
	if err != nil {
		return false, false
	}
	remote := ap.Addr().Unmap()
	if !privateAddr(net.TCPAddrFromAddrPort(netip.AddrPortFrom(remote, ap.Port()))) || !saneHost(r.Host) {
		return false, false
	}
	loopback = remote.IsLoopback()
	if a := r.Header.Get("X-Tandem-Auth"); a != "" {
		local, _ := r.Context().Value(http.LocalAddrContextKey).(net.Addr)
		return checkNodeAuth(s.cfg.Key, a, local), loopback
	}
	if k := r.Header.Get("X-Tandem-Key"); k != "" {
		return tokenMatches([]byte(k), []byte(s.cfg.Key)), loopback
	}
	if c, err := r.Cookie("tandem"); err == nil && hmac.Equal([]byte(c.Value), []byte(s.session())) {
		return true, loopback
	}
	return false, loopback
}

func saneHost(host string) bool {
	h := host
	if hp, _, err := net.SplitHostPort(host); err == nil {
		h = hp
	}
	h = strings.ToLower(strings.Trim(h, "[]"))
	if _, err := netip.ParseAddr(h); err == nil {
		return true
	}
	me, _ := os.Hostname()
	return h == "localhost" || !strings.Contains(h, ".") || strings.HasSuffix(h, ".local") ||
		strings.HasSuffix(h, ".ts.net") || strings.EqualFold(h, me)
}

func (s *Server) Routes() http.Handler {
	mux := http.NewServeMux()
	static, _ := fs.Sub(webFiles, "web")
	files := http.FileServer(http.FS(static))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if !saneHost(r.Host) {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		// Your own machine is trusted: open straight in, no key prompt.
		if _, loopback := s.allowed(r); loopback && r.URL.Path == "/" {
			s.setCookie(w)
		}
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; media-src 'self' blob:; connect-src 'self'; frame-ancestors 'none'")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		files.ServeHTTP(w, r)
	})
	mux.HandleFunc("POST /api/login", func(w http.ResponseWriter, r *http.Request) {
		var body struct{ Key string }
		json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body)
		if !saneHost(r.Host) || !tokenMatches([]byte(strings.TrimSpace(body.Key)), []byte(s.cfg.Key)) {
			time.Sleep(400 * time.Millisecond)
			http.Error(w, "That key does not match this device.", http.StatusUnauthorized)
			return
		}
		s.setCookie(w)
		w.WriteHeader(http.StatusNoContent)
	})
	mux.HandleFunc("GET /api/devices", s.guard(s.devices))
	mux.HandleFunc("GET /api/info", s.guard(func(w http.ResponseWriter, r *http.Request) {
		port, herr := s.hosting()
		writeJSON(w, map[string]any{"id": s.cfg.ID, "name": s.cfg.Name, "os": osName(), "key": s.cfg.Key, "addr": lanAddr(),
			"web": s.webPort, "host": port, "hostError": herr, "phoneSetup": s.phones.Ready()})
	}))
	mux.HandleFunc("POST /api/peers", s.guard(func(w http.ResponseWriter, r *http.Request) {
		var input struct {
			Addr   string
			Direct bool
		}
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&input) != nil || strings.TrimSpace(input.Addr) == "" {
			http.Error(w, "Enter a device address.", 400)
			return
		}
		m := Manual{Addr: strings.TrimSpace(input.Addr)}
		if input.Direct {
			var err error
			m, err = s.identify(r.Context(), m.Addr)
			if err != nil {
				http.Error(w, err.Error(), 400)
				return
			}
		} else {
			if _, _, err := net.SplitHostPort(m.Addr); err != nil {
				m.Addr = net.JoinHostPort(m.Addr, "47474")
			}
			m.Name, _, _ = net.SplitHostPort(m.Addr)
		}
		s.updatePeers(w, m.Addr, &m)
	}))
	mux.HandleFunc("DELETE /api/peers", s.guard(func(w http.ResponseWriter, r *http.Request) {
		addr := r.URL.Query().Get("addr")
		s.updatePeers(w, addr, nil)
	}))
	mux.HandleFunc("GET /ws/view", s.guard(s.view))
	mux.HandleFunc("GET /api/prove", s.guard(s.prove))
	s.installRoutes(mux)
	return mux
}

func (s *Server) setCookie(w http.ResponseWriter) {
	http.SetCookie(w, &http.Cookie{Name: "tandem", Value: s.session(), Path: "/", HttpOnly: true,
		SameSite: http.SameSiteStrictMode, MaxAge: 400 * 24 * 3600})
}

func (s *Server) guard(h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if ok, _ := s.allowed(r); !ok {
			http.Error(w, "Enter your Tandem key.", http.StatusUnauthorized)
			return
		}
		h(w, r)
	}
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(v)
}

// Device is one thing you can open: a computer screen or a phone.
type Device struct {
	ID     string `json:"id"`
	Kind   string `json:"kind"` // screen | phone
	Name   string `json:"name"`
	OS     string `json:"os"`
	Via    string `json:"via,omitempty"` // the computer a phone is plugged into
	Self   bool   `json:"self,omitempty"`
	Status string `json:"status,omitempty"` // empty when ready
	Manual string `json:"manual,omitempty"`
}

func (s *Server) localDevices() []Device {
	var out []Device
	me := Device{ID: "screen:" + s.cfg.ID, Kind: "screen", Name: s.cfg.Name, OS: osName(), Self: true}
	if port, herr := s.hosting(); port == 0 {
		me.Status = herr
	}
	out = append(out, me)
	for _, p := range s.phones.List() {
		out = append(out, Device{ID: "phone:" + p.Serial, Kind: "phone", Name: p.Name, OS: "android", Via: s.cfg.Name})
	}
	return out
}

func (s *Server) devices(w http.ResponseWriter, r *http.Request) {
	if r.URL.Query().Get("local") == "1" {
		writeJSON(w, s.localDevices())
		return
	}
	// Discover only while a client is actually listing devices.
	cold := s.disc.query()
	all := s.localDevices()
	if cold {
		select {
		case <-r.Context().Done():
			return
		case <-time.After(180 * time.Millisecond):
		}
	}
	var mu sync.Mutex
	var wg sync.WaitGroup
	hint := keyHint(s.cfg.Key)
	peers := s.savedPeers()
	beacons := s.disc.List()
	pinned := map[string]string{}
	for _, m := range peers {
		if m.NodeID == "" {
			all = append(all, Device{ID: "host:" + m.Addr, Kind: "screen", Name: m.Name, OS: "mac", Manual: m.Addr})
			continue
		}
		pinned[m.NodeID] = m.Addr
		beacons = append(beacons, Beacon{ID: m.NodeID, Name: m.Name, OS: m.OS, Addr: m.Addr, Web: 48480, Hint: hint})
	}
	for _, b := range beacons {
		manual := pinned[b.ID]
		if manual != "" && (manual != b.Addr || !b.Seen.IsZero()) {
			continue
		}
		b := b
		if b.Hint != hint {
			mu.Lock()
			all = append(all, Device{ID: "screen:" + b.ID, Kind: "screen", Name: b.Name, OS: b.OS,
				Status: "Uses a different key. Run: tandem-node join <your key>"})
			mu.Unlock()
			continue
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			devs, err := s.peerDevices(r.Context(), b)
			mu.Lock()
			defer mu.Unlock()
			if err != nil || (manual != "" && (len(devs) == 0 || devs[0].ID != "screen:"+b.ID)) {
				all = append(all, Device{Manual: manual, ID: "screen:" + b.ID, Kind: "screen", Name: b.Name, OS: b.OS, Status: "Not responding"})
				return
			}
			for _, d := range devs {
				d.Self = false
				if d.Kind == "screen" {
					d.Manual = manual
				}
				if d.Kind == "phone" {
					d.ID += "@" + b.ID
				}
				all = append(all, d)
			}
		}()
	}
	wg.Wait()
	writeJSON(w, all)
}

func (s *Server) peerDevices(ctx context.Context, b Beacon) ([]Device, error) {
	ctx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	addr := net.JoinHostPort(b.Addr, strconv.Itoa(b.Web))
	req, _ := http.NewRequestWithContext(ctx, "GET", "http://"+addr+"/api/devices?local=1", nil)
	req.Header.Set("X-Tandem-Auth", nodeAuth(s.cfg.Key, addr))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, errors.New(resp.Status)
	}
	var devs []Device
	return devs, json.NewDecoder(resp.Body).Decode(&devs)
}

// Stream is a source the browser can watch and control.
type Stream interface {
	Run(ctx context.Context, out chan<- wsMsg) error
	Input(t byte, payload []byte)
}

type wsMsg struct {
	text bool
	data []byte
}

func status(kind string, fields map[string]any) wsMsg {
	if fields == nil {
		fields = map[string]any{}
	}
	fields["t"] = kind
	b, _ := json.Marshal(fields)
	return wsMsg{text: true, data: b}
}

func (s *Server) view(w http.ResponseWriter, r *http.Request) {
	target := r.URL.Query().Get("target")
	if r.Header.Get("X-Tandem-Auth") != "" && target != "screen:"+s.cfg.ID && !(strings.HasPrefix(target, "phone:") && validSerial(strings.TrimPrefix(target, "phone:"))) {
		http.Error(w, "Forwarded sessions must terminate here.", http.StatusForbidden)
		return
	}
	stream, err := s.resolve(target)
	c, aerr := websocket.Accept(w, r, nil)
	if aerr != nil {
		return
	}
	defer c.CloseNow()
	c.SetReadLimit(64 << 10)
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	if err != nil {
		writeWS(ctx, c, status("error", map[string]any{"message": err.Error()}))
		c.Close(websocket.StatusNormalClosure, "")
		return
	}
	out := make(chan wsMsg, 16)
	go func() {
		defer cancel()
		for {
			typ, data, err := c.Read(ctx)
			if err != nil {
				return
			}
			if typ == websocket.MessageBinary && len(data) > 0 {
				stream.Input(data[0], data[1:])
			}
		}
	}()
	errc := make(chan error, 1)
	go func() { errc <- stream.Run(ctx, out) }()
	for {
		select {
		case m := <-out:
			if writeWS(ctx, c, m) != nil {
				return
			}
		case err := <-errc:
			msg := "Disconnected"
			if err != nil && ctx.Err() == nil {
				msg = err.Error()
			}
			writeWS(context.Background(), c, status("error", map[string]any{"message": msg}))
			c.Close(websocket.StatusNormalClosure, "")
			return
		case <-ctx.Done():
			return
		}
	}
}

func writeWS(ctx context.Context, c *websocket.Conn, m wsMsg) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if m.text {
		return c.Write(ctx, websocket.MessageText, m.data)
	}
	return c.Write(ctx, websocket.MessageBinary, m.data)
}

func (s *Server) resolve(target string) (Stream, error) {
	kind, rest, _ := strings.Cut(target, ":")
	switch kind {
	case "phone":
		serial, node, remote := strings.Cut(rest, "@")
		if remote {
			if validSerial(serial) {
				if stream := s.directStream(node, "phone:"+serial); stream != nil {
					return stream, nil
				}
			}
			b, ok := s.disc.Find(node)
			if !ok {
				return nil, errors.New("That computer went offline.")
			}
			if !validSerial(serial) {
				return nil, errors.New("Unknown device")
			}
			addr := net.JoinHostPort(b.Addr, strconv.Itoa(b.Web))
			return &proxyStream{url: "ws://" + addr + "/ws/view?target=" + url.QueryEscape("phone:"+serial), key: s.cfg.Key, addr: addr}, nil
		}
		if !validSerial(serial) {
			return nil, errors.New("Unknown device")
		}
		return &phoneStream{phones: s.phones, serial: serial}, nil
	case "screen":
		if rest == s.cfg.ID {
			port, herr := s.hosting()
			if port == 0 {
				return nil, errors.New(herr)
			}
			return &hostStream{addr: net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), key: s.cfg.Key, node: s.host != nil}, nil
		}
		if stream := s.directStream(rest, target); stream != nil {
			return stream, nil
		}
		b, ok := s.disc.Find(rest)
		if !ok {
			return nil, errors.New("That computer went offline.")
		}
		if b.Host == 0 && b.Web > 0 && b.Web <= 65535 {
			// Passive nodes may not have probed their screen yet. Let the peer
			// resolve its own host on demand, without exposing a screen key.
			addr := net.JoinHostPort(b.Addr, strconv.Itoa(b.Web))
			return &proxyStream{url: "ws://" + addr + "/ws/view?target=" + url.QueryEscape(target), key: s.cfg.Key, addr: addr}, nil
		}
		if b.Host == 0 {
			return nil, errors.New("Screen sharing is unavailable.")
		}
		return &hostStream{addr: net.JoinHostPort(b.Addr, strconv.Itoa(b.Host)), key: s.cfg.Key, node: b.OS != "mac",
			prove: net.JoinHostPort(b.Addr, strconv.Itoa(b.Web))}, nil
	case "host":
		s.cfgMu.Lock()
		defer s.cfgMu.Unlock()
		for _, m := range s.cfg.Peers {
			if m.NodeID == "" && m.Addr == rest {
				return &hostStream{addr: m.Addr, key: s.cfg.Key}, nil
			}
		}
	}
	return nil, errors.New("Unknown device")
}

// hostStream bridges a MiniCast screen host (Mac app, MiniCastHost or a node).
type hostStream struct {
	addr, key string
	node      bool   // the host understands Tandem text/nav messages
	prove     string // discovered peers must prove the key before we send it
	mu        sync.Mutex
	control   net.Conn
}

func (h *hostStream) dial(ctx context.Context, port int) (net.Conn, *bufio.Reader, []byte, error) {
	host, _, _ := net.SplitHostPort(h.addr)
	d := net.Dialer{Timeout: 4 * time.Second}
	c, err := d.DialContext(ctx, "tcp", net.JoinHostPort(host, strconv.Itoa(port)))
	if err != nil {
		return nil, nil, nil, fmt.Errorf("Can't reach %s. Is it awake and sharing?", host)
	}
	c.(*net.TCPConn).SetNoDelay(true)
	writeMsg(c, msgAuth, []byte(h.key))
	r := bufio.NewReaderSize(c, 1<<20)
	c.SetReadDeadline(time.Now().Add(6 * time.Second))
	t, p, err := readMsg(r, 4096)
	c.SetReadDeadline(time.Time{})
	if err != nil || t != msgAuthOK {
		c.Close()
		if t == msgAuthFail {
			return nil, nil, nil, errors.New("That computer rejected the key, or someone else is already viewing it.")
		}
		return nil, nil, nil, errors.New("That computer did not answer.")
	}
	return c, r, p, nil
}

func (h *hostStream) Run(ctx context.Context, out chan<- wsMsg) error {
	if h.prove != "" {
		if err := provePeer(ctx, h.key, h.prove); err == errUnreachable {
			return errors.New("Can't reach that computer right now. Try again in a moment.")
		} else if err != nil {
			return errors.New("That computer could not confirm it is one of yours, so Tandem did not connect.")
		}
	}
	_, portStr, _ := net.SplitHostPort(h.addr)
	port, _ := strconv.Atoi(portStr)
	ctrl, ctrlR, _, err := h.dial(ctx, port)
	if err != nil {
		return err
	}
	defer ctrl.Close()
	go func() { // watch the control link; the host closes it when done
		for {
			if _, _, err := readMsg(ctrlR, 4096); err != nil {
				ctrl.Close()
				return
			}
		}
	}()
	video, r, _, err := h.dial(ctx, port+1)
	if err != nil {
		return err
	}
	defer video.Close()
	go func() { <-ctx.Done(); video.Close(); ctrl.Close() }()
	h.mu.Lock()
	h.control = ctrl
	h.mu.Unlock()
	select {
	case out <- status("ready", map[string]any{"kind": "screen", "text": h.node}):
	case <-ctx.Done():
		return nil
	}
	for {
		t, p, err := readMsg(r, 32<<20)
		if err != nil {
			return errors.New("The screen stopped sharing.")
		}
		if (t == msgFrameKey || t == msgFrameDelta) && len(p) > 8 {
			select {
			case out <- wsMsg{data: append([]byte{t}, p...)}:
			case <-ctx.Done():
				return nil
			}
		}
	}
}

func (h *hostStream) Input(t byte, p []byte) {
	h.mu.Lock()
	c := h.control
	h.mu.Unlock()
	if c == nil {
		return
	}
	if t == msgKeyframeReq {
		writeMsg(c, t, nil)
		return
	}
	in, ok := parseInput(t, p)
	if !ok || t == msgNav {
		return
	}
	if t == msgText && !h.node {
		// Mac hosts type the unicode string carried by a key event.
		for _, r := range in.Text {
			code, shift, _ := charKey(r)
			var flags uint32
			if shift {
				flags = flagShift
			}
			text := []byte(string(r))
			down := make([]byte, 8+len(text))
			binary.BigEndian.PutUint16(down, code)
			binary.BigEndian.PutUint32(down[2:], flags)
			binary.BigEndian.PutUint16(down[6:], uint16(len(text)))
			copy(down[8:], text)
			writeMsg(c, msgKeyDown, down)
			writeMsg(c, msgKeyUp, down[:6])
		}
		return
	}
	writeMsg(c, t, p)
}

// phoneStream watches a phone plugged into this machine.
type phoneStream struct {
	phones  *Phones
	serial  string
	session *phoneSession
	mu      sync.Mutex
}

func (p *phoneStream) Run(ctx context.Context, out chan<- wsMsg) error {
	sess, v, leave, err := p.phones.Subscribe(p.serial, 1600)
	if err != nil {
		return err
	}
	defer leave()
	p.mu.Lock()
	p.session = sess
	p.mu.Unlock()
	for {
		select {
		case <-ctx.Done():
			return nil
		case size := <-v.sizes:
			select {
			case out <- status("ready", map[string]any{"kind": "phone", "w": size[0], "h": size[1], "text": true}):
			case <-ctx.Done():
				return nil
			}
		case au, ok := <-v.frames:
			if !ok {
				if v.err != nil {
					return v.err
				}
				return errors.New("The remote device disconnected.")
			}
			msg := make([]byte, 9+len(au.Data))
			msg[0] = msgFrameDelta
			if au.Key {
				msg[0] = msgFrameKey
			}
			binary.BigEndian.PutUint64(msg[1:], uint64(au.PTS))
			copy(msg[9:], au.Data)
			select {
			case out <- wsMsg{data: msg}:
			case <-ctx.Done():
				return nil
			}
		}
	}
}

func (p *phoneStream) Input(t byte, payload []byte) {
	p.mu.Lock()
	s := p.session
	p.mu.Unlock()
	if s == nil {
		return
	}
	if t == msgKeyframeReq {
		s.Input(Input{Kind: t})
		return
	}
	if in, ok := parseInput(t, payload); ok {
		s.Input(in)
	}
}

// proxyStream relays another node's stream (a phone plugged in elsewhere).
type proxyStream struct {
	url, key, addr string
	mu             sync.Mutex
	conn           *websocket.Conn
}

func (p *proxyStream) Run(ctx context.Context, out chan<- wsMsg) error {
	dctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	c, _, err := websocket.Dial(dctx, p.url, &websocket.DialOptions{HTTPHeader: http.Header{"X-Tandem-Auth": {nodeAuth(p.key, p.addr)}}})
	if err != nil {
		return errors.New("Can’t reach the paired computer.")
	}
	defer c.CloseNow()
	c.SetReadLimit(32 << 20)
	p.mu.Lock()
	p.conn = c
	p.mu.Unlock()
	for {
		typ, data, err := c.Read(ctx)
		if err != nil {
			return errors.New("The remote device disconnected.")
		}
		select {
		case out <- wsMsg{text: typ == websocket.MessageText, data: data}:
		case <-ctx.Done():
			return nil
		}
	}
}

func (p *proxyStream) Input(t byte, payload []byte) {
	p.mu.Lock()
	c := p.conn
	p.mu.Unlock()
	if c != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		c.Write(ctx, websocket.MessageBinary, append([]byte{t}, payload...))
	}
}

func (s *Server) hosting() (int, string) {
	s.hostMu.Lock()
	defer s.hostMu.Unlock()
	if s.probe != nil && time.Since(s.checked) >= 4*time.Second {
		s.hostPort, s.hostError = s.probe()
		s.checked = time.Now()
	}
	return s.hostPort, s.hostError
}

func (s *Server) cachedHosting() (int, string) {
	s.hostMu.Lock()
	defer s.hostMu.Unlock()
	return s.hostPort, s.hostError
}

func (s *Server) setHosting(port int, err string) {
	s.hostMu.Lock()
	s.hostPort, s.hostError = port, err
	s.hostMu.Unlock()
}

// validSerial accepts adb serials (USB ids, host:port for wireless).
func validSerial(s string) bool {
	if s == "" || len(s) > 64 {
		return false
	}
	for _, c := range s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || strings.ContainsRune(".:-_[]", c)) {
			return false
		}
	}
	return true
}
