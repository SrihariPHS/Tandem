package main

import (
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestRestrictedAccess(t *testing.T) {
	p := accessPolicy{true, map[string]string{"mini": "100.64.1.2"}}
	for addr, want := range map[string]bool{"127.0.0.1": true, "::1": true, "::ffff:100.64.1.2": true, "100.64.1.2": true, "100.64.1.3": false, "192.168.2.1": false} {
		if p.allows(netip.MustParseAddr(addr)) != want {
			t.Error(addr)
		}
	}
	delete(p.Allowed, "mini")
	if p.allows(netip.MustParseAddr("100.64.1.2")) {
		t.Error("revoked peer admitted")
	}
}
func TestPolicyFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "access.json")
	p, err := readPolicy(path)
	if err != nil || p.Restricted {
		t.Fatal("migration changed existing access")
	}
	for _, bad := range []string{"null", "{}", `{"allowed":{}}`, "broken"} {
		if err := os.WriteFile(path, []byte(bad), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := readPolicy(path); err == nil {
			t.Fatal("accepted invalid policy")
		}
	}
}

type testRemote struct{ net.Conn }

func (testRemote) RemoteAddr() net.Addr {
	return &net.TCPAddr{IP: net.ParseIP("100.64.1.2"), Port: 4242}
}

type testListener struct {
	net.Listener
	c net.Conn
}

func (l testListener) Accept() (net.Conn, error) { return testRemote{l.c}, nil }
func TestRevokeClosesLiveConnection(t *testing.T) {
	path := filepath.Join(t.TempDir(), "access.json")
	save := func(data string) {
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
	}
	save(`{"restricted":true,"allowed":{"desk":"100.64.1.2"}}`)
	a, b := net.Pipe()
	defer b.Close()
	listener := guardedListener{testListener{nil, a}, path}
	c, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	save(`{"restricted":true,"allowed":{}}`)
	b.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, err = b.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("revocation did not close session: %v", err)
	}
}
