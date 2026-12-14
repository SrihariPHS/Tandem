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
