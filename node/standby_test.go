package main

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"testing"
	"time"
)

func TestStandbyProbe(t *testing.T) {
	calls := 0
	s := Server{probe: func() (int, string) { calls++; return 47474, "" }}
	for range 10 {
		s.cachedHosting()
	}
	if calls != 0 {
		t.Fatal("beacon woke screen probe")
	}
	var wg sync.WaitGroup
	for range 16 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if p, _ := s.hosting(); p != 47474 {
				t.Error(p)
			}
		}()
	}
	wg.Wait()
	if calls != 1 {
		t.Fatal(calls)
	}
	s.checked = time.Now().Add(-time.Minute)
	s.hosting()
	if calls != 2 {
		t.Fatal("did not refresh")
	}
}
func TestDemandUSB(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell fixture")
	}
	dir := t.TempDir()
	tool := filepath.Join(dir, "adb")
	if err := os.WriteFile(tool, []byte("#!/bin/sh\necho x >> \"$0.calls\"\necho Devices\necho 'serial device model:Test_Phone'\n"), 0700); err != nil {
		t.Fatal(err)
	}
	p := Phones{adb: tool}
	for range 4 {
		list := p.List()
		if len(list) != 1 || list[0].Name != "Test Phone" {
			t.Fatal(list)
		}
	}
	b, err := os.ReadFile(tool + ".calls")
	if err != nil || string(b) != "x\n" {
		t.Fatal(string(b), err)
	}
}
func TestNoProxyLoop(t *testing.T) {
	s := Server{cfg: &Config{ID: "here"}}
	req := httptest.NewRequest("GET", "/ws/view?target=screen:other", nil)
	req.Header.Set("X-Tandem-Auth", "forwarded")
	w := httptest.NewRecorder()
	s.view(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatal(w.Code)
	}
}
func TestPassivePeerStream(t *testing.T) {
	d := &Discovery{peers: map[string]*Beacon{"other": {ID: "other", Addr: "192.168.1.12", Web: 48480, Seen: time.Now()}}}
	s := Server{cfg: &Config{ID: "here"}, disc: d}
	stream, err := s.resolve("screen:other")
	if _, ok := stream.(*proxyStream); err != nil || !ok {
		t.Fatal(err)
	}
}
