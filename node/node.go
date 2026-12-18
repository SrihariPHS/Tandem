package main

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"
)

// Config is the node's saved state: one household key shared by every
// Tandem device (the same key MiniCast uses), plus manually added devices.
type Config struct {
	ID    string   `json:"id"`
	Name  string   `json:"name"`
	Key   string   `json:"key"`
	Peers []Manual `json:"peers,omitempty"`
}

type Manual struct {
	NodeID string `json:"nodeID,omitempty"`
	OS     string `json:"os,omitempty"`
	Name   string `json:"name"`
	Addr   string `json:"addr"` // host:port of a MiniCast/Tandem screen host
}

func configPath() string {
	dir, _ := os.UserConfigDir()
	return filepath.Join(dir, "tandem", "node.json")
}

func loadConfig() (*Config, error) {
	c := &Config{}
	if b, err := os.ReadFile(configPath()); err == nil {
		if err := json.Unmarshal(b, c); err != nil {
			return nil, err
		}
		if c.ID != "" && c.Name != "" && c.Key != "" {
			return c, nil
		}
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	if c.ID == "" {
		c.ID = randomToken(6)
	}
	if c.Name == "" {
		c.Name = friendlyName()
	}
	if c.Key == "" {
		c.Key = miniCastKey()
	}
	if c.Key == "" {
		c.Key = randomToken(24)
	}
	return c, c.Save()
}

func (c *Config) Save() error {
	b, _ := json.MarshalIndent(c, "", "  ")
	os.MkdirAll(filepath.Dir(configPath()), 0o700)
	return os.WriteFile(configPath(), b, 0o600)
}

// miniCastKey adopts the key MiniCast already uses on this Mac, so existing
// Macs and new devices join one household without re-pairing.
func miniCastKey() string {
	home, _ := os.UserHomeDir()
	b, err := os.ReadFile(filepath.Join(home, "Library/Application Support/MiniCast/token.txt"))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

func randomToken(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return strings.TrimRight(base64.RawURLEncoding.EncodeToString(b), "=")
}

func friendlyName() string {
	if runtime.GOOS == "darwin" {
		if b, err := os.ReadFile("/Library/Preferences/SystemConfiguration/preferences.plist"); err == nil {
			s := string(b)
			if i := strings.Index(s, "<key>ComputerName</key>"); i >= 0 {
				rest := s[i:]
				if a := strings.Index(rest, "<string>"); a >= 0 {
					if z := strings.Index(rest[a:], "</string>"); z > 0 {
						return htmlUnescape(rest[a+8 : a+z])
					}
				}
			}
		}
	}
	h, _ := os.Hostname()
	return strings.TrimSuffix(h, ".local")
}

func htmlUnescape(s string) string {
	return strings.NewReplacer("&amp;", "&", "&lt;", "<", "&gt;", ">", "&apos;", "'", "&quot;", "\"").Replace(s)
}

func keyHint(key string) string {
	m := hmac.New(sha256.New, []byte(key))
	m.Write([]byte("tandem-key-hint"))
	return hex.EncodeToString(m.Sum(nil))[:10]
}

func osName() string {
	switch runtime.GOOS {
	case "darwin":
		return "mac"
	default:
		return runtime.GOOS
	}
}

// Beacon is broadcast on the LAN so nodes find each other with no setup.
type Beacon struct {
	Query  bool      `json:"query,omitempty"`
	Tandem int       `json:"tandem"`
	ID     string    `json:"id"`
	Name   string    `json:"name"`
	OS     string    `json:"os"`
	Web    int       `json:"web"`
	Host   int       `json:"host"` // screen host port, 0 when this machine does not share
	Hint   string    `json:"hint"`
	Addr   string    `json:"-"`
	Seen   time.Time `json:"-"`
}

const beaconPort = 48479

type Discovery struct {
	mu       sync.Mutex
	peers    map[string]*Beacon
	answered time.Time
	queried  time.Time
	conn     *net.UDPConn
	self     func() Beacon
}

func (d *Discovery) Start() error {
	d.peers = map[string]*Beacon{}
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{Port: beaconPort})
	if err != nil {
		return err
	}
	d.conn = conn
	go func() {
		buf := make([]byte, 2048)
		for {
			n, from, err := conn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			var b Beacon
			if json.Unmarshal(buf[:n], &b) != nil || b.Tandem != 1 || b.ID == "" || b.ID == d.self().ID {
				continue
			}
			if !privateAddr(from) || b.Web < 1 || b.Web > 65535 || b.Host < 0 || b.Host >= 65535 {
				continue
			}
			b.Addr, b.Seen = from.IP.String(), time.Now()
			if b.OS != "mac" && b.OS != "linux" && b.OS != "windows" {
				b.OS = "linux"
			}
			if len(b.Name) > 64 {
				b.Name = b.Name[:64]
			}
			d.mu.Lock()
			for id, p := range d.peers { // prune here too, so a flood cannot grow the map
				if time.Since(p.Seen) > 12*time.Second {
					delete(d.peers, id)
				}
			}
			_, known := d.peers[b.ID]
			if known || len(d.peers) < 64 {
				d.peers[b.ID] = &b
			}
			answer := (b.Query || !known) && time.Since(d.answered) > time.Second
			if answer {
				d.answered = time.Now()
			}
			d.mu.Unlock()
			if answer {
				d.send(conn, false)
			}
		}
	}()
	d.send(conn, false)
	return nil
}

// One query per visible refresh, shared across concurrent clients. Replies
// never carry the query bit, so two sleeping peers cannot keep each other awake.
func (d *Discovery) query() bool {
	d.mu.Lock()
	age := time.Since(d.queried)
	if d.conn == nil || age < 3*time.Second {
		d.mu.Unlock()
		return false
	}
	d.queried = time.Now()
	d.mu.Unlock()
	d.send(d.conn, true)
	return age > 10*time.Second
}
func (d *Discovery) send(conn *net.UDPConn, query bool) {
	b := d.self()
	b.Query = query
	msg, _ := json.Marshal(b)
	for _, dst := range broadcastAddrs() {
		conn.WriteToUDP(msg, &net.UDPAddr{IP: dst, Port: beaconPort})
	}
}

// broadcastAddrs lists each private IPv4 network's broadcast address.
func broadcastAddrs() []net.IP {
	out := []net.IP{net.IPv4bcast}
	ifaces, _ := net.Interfaces()
	for _, ifc := range ifaces {
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagBroadcast == 0 {
			continue
		}
		addrs, _ := ifc.Addrs()
		for _, a := range addrs {
			n, ok := a.(*net.IPNet)
			if !ok || n.IP.To4() == nil || !n.IP.IsPrivate() {
				continue
			}
			ip := n.IP.To4()
			b := make(net.IP, 4)
			for i := range b {
				b[i] = ip[i] | ^n.Mask[i]
			}
			out = append(out, b)
		}
	}
	return out
}

func (d *Discovery) List() []Beacon {
	d.mu.Lock()
	defer d.mu.Unlock()
	var out []Beacon
	for id, b := range d.peers {
		if time.Since(b.Seen) > 12*time.Second {
			delete(d.peers, id)
			continue
		}
		out = append(out, *b)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func (d *Discovery) Find(id string) (Beacon, bool) {
	for _, b := range d.List() {
		if b.ID == id {
			return b, true
		}
	}
	return Beacon{}, false
}
