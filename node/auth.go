package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// Node-to-node requests never carry the raw key: an address learned from
// discovery could be anyone on the network. Instead each request carries a
// short-lived signature bound to the exact address it was sent to, so a
// captured one cannot be replayed to another device.
func mac(key string, parts ...string) string {
	m := hmac.New(sha256.New, []byte(key))
	m.Write([]byte(strings.Join(parts, "|")))
	return hex.EncodeToString(m.Sum(nil))
}

var (
	errUnreachable = errors.New("unreachable")
	errNotProven   = errors.New("not proven")
)

func nodeAuth(key, addr string) string {
	ts := strconv.FormatInt(time.Now().Unix(), 10)
	return ts + "." + mac(key, "node", ts, addr)
}

// checkNodeAuth verifies a signature against the address the request reached.
func checkNodeAuth(key, header string, local net.Addr) bool {
	ts, sig, ok := strings.Cut(header, ".")
	n, err := strconv.ParseInt(ts, 10, 64)
	if !ok || err != nil || local == nil {
		return false
	}
	if d := time.Now().Unix() - n; d > 120 || d < -120 {
		return false
	}
	return hmac.Equal([]byte(sig), []byte(mac(key, "node", ts, local.String())))
}

// provePeer checks that addr (host:webPort) really holds the household key
// before a screen host there is sent the raw key (the MiniCast protocol
// needs it). The answer is bound to our nonce and to the address the peer
// sees itself at, so relaying our challenge to a real device does not help.
func provePeer(ctx context.Context, key, addr string) error {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	nonce := randomToken(16)
	req, _ := http.NewRequestWithContext(ctx, "GET", "http://"+addr+"/api/prove?n="+nonce, nil)
	req.Header.Set("X-Tandem-Auth", nodeAuth(key, addr))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return errUnreachable
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 256))
	if resp.StatusCode != 200 || !hmac.Equal(body, []byte(mac(key, "prove", nonce, addr))) {
		return errNotProven
	}
	return nil
}

func (s *Server) prove(w http.ResponseWriter, r *http.Request) {
	local, _ := r.Context().Value(http.LocalAddrContextKey).(net.Addr)
	n := r.URL.Query().Get("n")
	if local == nil || len(n) < 16 || len(n) > 64 {
		http.Error(w, "bad request", 400)
		return
	}
	fmt.Fprint(w, mac(s.cfg.Key, "prove", n, local.String()))
}
