package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"
)

func TestDirectAddressBoundary(t *testing.T) {
	s := Server{cfg: &Config{}}
	for _, addr := range []string{"", "localhost", "127.0.0.1", "::1", "8.8.8.8", "192.168.1.1:80", "169.254.1.1"} {
		if _, err := s.identify(context.Background(), addr); err == nil {
			t.Fatal("invalid address accepted")
		}
	}
}
func TestSavedPeers(t *testing.T) {
	dir := t.TempDir()
	for _, k := range []string{"HOME", "XDG_CONFIG_HOME", "AppData"} {
		t.Setenv(k, dir)
	}
	if rel, e := filepath.Rel(dir, configPath()); e != nil || !filepath.IsLocal(rel) {
		t.Fatal("config outside test directory")
	}
	s := Server{cfg: &Config{}}
	m := Manual{Addr: "192.168.1.5", NodeID: "sample"}
	var wg sync.WaitGroup
	for i := 0; i < 10; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			w := httptest.NewRecorder()
			s.updatePeers(w, m.Addr, &m)
			if w.Code != http.StatusNoContent {
				t.Error(w.Code)
			}
		}()
	}
	wg.Wait()
	if len(s.savedPeers()) != 1 {
		t.Fatal("duplicate")
	}
	if _, e := os.Stat(configPath()); e != nil {
		t.Fatal(e)
	}
	if x := s.directStream("sample", "phone:serial"); x == nil || x.addr != "192.168.1.5:48480" {
		t.Fatal("missing route")
	}
	s.updatePeers(httptest.NewRecorder(), m.Addr, nil)
	if s.directStream("sample", "screen:sample") != nil {
		t.Fatal("route survived removal")
	}
}

func TestMacListenerDiscovery(t *testing.T) {
	for _, tc := range []struct {
		list string
		port int
	}{
		{"p1\ncMiniCastHost\nf3\nn*:47474\nf5\nn*:47475\n", 47474},
		{"p1\ncMiniCastHost\nn*:47474\np2\ncMiniCastHost\nn*:47475", 0},
		{"p1\ncOther\nn*:47474\nn*:47475", 0},
		{"p1\ncTandem\nn127.0.0.1:48474\nn127.0.0.1:48475", 0},
		{"p1\ncTandem\nn*:48474\nn*:48475", 0},
		{"", 0},
	} {
		port, detail := macListeners(tc.list)
		if port != tc.port || (port == 0) != (detail != "") {
			t.Errorf("listeners %q: %d, %q", tc.list, port, detail)
		}
	}
}
