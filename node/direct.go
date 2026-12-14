package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/url"
	"strings"
)

// Broadcast discovery cannot cross routed networks. Verify the nominated
// endpoint before remembering it, and send only signed requests to its web port.
func (s *Server) identify(ctx context.Context, address string) (Manual, error) {
	ip := net.ParseIP(address)
	if ip == nil || ip.IsLoopback() || !privateAddr(&net.TCPAddr{IP: ip, Port: 48480}) {
		return Manual{}, errors.New("Enter a private LAN or Tailscale IP address.")
	}
	addr := ip.String()
	if err := provePeer(ctx, s.cfg.Key, net.JoinHostPort(addr, "48480")); err != nil {
		return Manual{}, err
	}
	ds, err := s.peerDevices(ctx, Beacon{Addr: addr, Web: 48480})
	if err != nil || len(ds) == 0 || !ds[0].Self || !strings.HasPrefix(ds[0].ID, "screen:") {
		return Manual{}, errors.New("No Tandem computer answered at this address.")
	}
	d := ds[0]
	id := strings.TrimPrefix(d.ID, "screen:")
	if id == "" || id == s.cfg.ID {
		return Manual{}, errors.New("Enter another computer’s address.")
	}
	return Manual{NodeID: id, OS: d.OS, Name: d.Name, Addr: addr}, nil
}

func (s *Server) savedPeers() []Manual {
	s.cfgMu.Lock()
	defer s.cfgMu.Unlock()
	return append([]Manual(nil), s.cfg.Peers...)
}

func (s *Server) updatePeers(w http.ResponseWriter, addr string, add *Manual) {
	s.cfgMu.Lock()
	defer s.cfgMu.Unlock()
	next := *s.cfg
	next.Peers = nil
	for _, m := range s.cfg.Peers {
		if m.Addr == addr || (add != nil && add.NodeID != "" && add.NodeID == m.NodeID) {
			continue
		}
		next.Peers = append(next.Peers, m)
	}
	if add != nil {
		next.Peers = append(next.Peers, *add)
	}
	if err := next.Save(); err != nil {
		http.Error(w, "Could not save devices.", 500)
		return
	}
	s.cfg.Peers = next.Peers
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) directStream(id, target string) *proxyStream {
	for _, m := range s.savedPeers() {
		if id != "" && m.NodeID == id {
			addr := net.JoinHostPort(m.Addr, "48480")
			return &proxyStream{url: "ws://" + addr + "/ws/view?target=" + url.QueryEscape(target), key: s.cfg.Key, addr: addr}
		}
	}
	return nil
}
