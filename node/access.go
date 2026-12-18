package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// Optional second gate in front of both web and raw screen sockets. Only a
// local user can edit it. Household authentication is still required.
type accessPolicy struct {
	Restricted bool              `json:"restricted"`
	Allowed    map[string]string `json:"allowed"` // saved node ID -> Tailscale IP
}

func accessPath() string { return filepath.Join(filepath.Dir(configPath()), "access.json") }
func readPolicy(path string) (accessPolicy, error) {
	p := accessPolicy{Allowed: map[string]string{}}
	b, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return p, nil
	}
	if err != nil {
		return p, err
	}
	var saved struct {
		Restricted *bool             `json:"restricted"`
		Allowed    map[string]string `json:"allowed"`
	}
	if json.Unmarshal(b, &saved) != nil || saved.Restricted == nil || saved.Allowed == nil {
		return p, errors.New("invalid access policy")
	}
	return accessPolicy{*saved.Restricted, saved.Allowed}, nil
}

var tailRange = netip.MustParsePrefix("100.64.0.0/10")

func (p accessPolicy) allows(ip netip.Addr) bool {
	ip = ip.Unmap()
	if ip.IsLoopback() {
		return true
	}
	if !p.Restricted {
		return true
	}
	if !tailRange.Contains(ip) {
		return false
	}
	for _, addr := range p.Allowed {
		if ip.String() == addr {
			return true
		}
	}
	return false
}
func accessCommand(cfg *Config, args []string) error {
	path := accessPath()
	p, err := readPolicy(path)
	if err != nil {
		return err
	}
	switch {
	case len(args) == 0:
		return json.NewEncoder(os.Stdout).Encode(p)
	case len(args) == 1 && args[0] == "restrict":
		p.Restricted = true
	case len(args) == 1 && args[0] == "household":
		p.Restricted = false
	case len(args) == 2 && args[0] == "revoke":
		if !p.Restricted {
			return errors.New("household mode is active; use access restrict first")
		}
		if _, ok := p.Allowed[args[1]]; !ok {
			return errors.New("no matching grant")
		}
		delete(p.Allowed, args[1])
	case len(args) == 2 && args[0] == "allow":
		var addr string
		for _, peer := range cfg.Peers {
			if peer.NodeID == args[1] && peer.NodeID != "" {
				addr = peer.Addr
			}
		}
		ip, err := netip.ParseAddr(addr)
		if err != nil || !tailRange.Contains(ip) {
			return errors.New("link a Tailscale computer first, then use its nodeID")
		}
		for id, a := range p.Allowed {
			if a == addr && id != args[1] {
				return errors.New("address already granted to another device")
			}
		}
		p.Allowed[args[1]] = addr
		p.Restricted = true
	default:
		return fmt.Errorf("usage: tandem-node access [restrict|household|allow NODE_ID|revoke NODE_ID]")
	}
	data, err := json.Marshal(p)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".access-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	if err = os.Rename(f.Name(), path); err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(p)
}

type guardedListener struct {
	net.Listener
	path string
}
type guardedConn struct {
	net.Conn
	once sync.Once
	done chan struct{}
}

func (c *guardedConn) Close() error {
	c.once.Do(func() { close(c.done) })
	return c.Conn.Close()
}
func (l guardedListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		a, err := netip.ParseAddrPort(c.RemoteAddr().String())
		if err != nil {
			c.Close()
			continue
		}
		ip := a.Addr().Unmap()
		if ip.IsLoopback() {
			return c, nil
		}
		if !privateAddr(c.RemoteAddr()) {
			c.Close()
			continue
		}
		allowed := func() bool { p, e := readPolicy(l.path); return e == nil && p.allows(ip) }
		if !allowed() {
			c.Close()
			continue
		}
		if tcp, ok := c.(*net.TCPConn); ok {
			tcp.SetNoDelay(true)
		}
		g := &guardedConn{Conn: c, done: make(chan struct{})}
		// No timers while idle. Recheck live sockets, including upgraded WebSockets.
		go func() {
			ticker := time.NewTicker(time.Second)
			defer ticker.Stop()
			for {
				select {
				case <-g.done:
					return
				case <-ticker.C:
					if !allowed() {
						g.Close()
						return
					}
				}
			}
		}()
		return g, nil
	}
}
