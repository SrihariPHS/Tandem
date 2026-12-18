package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"time"
)

// Agent output excludes credentials, cookies and installer URLs. Do not
// forward credentials through HTTP redirects or rely on a LAN beacon for trust.
func agentCommand(cfg *Config, args []string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	addr := "127.0.0.1:48480"
	client := http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	if args[0] == "check" || args[0] == "link" {
		if len(args) != 2 {
			return errors.New("usage: tandem-node check|link NAME")
		}
		ips, err := net.DefaultResolver.LookupIPAddr(ctx, args[1])
		if err != nil {
			return err
		}
		s := Server{cfg: cfg}
		for _, ip := range ips {
			peer, e := s.identify(ctx, ip.IP.String())
			if e == nil {
				if args[0] == "link" {
					if err := provePeer(ctx, cfg.Key, addr); err != nil {
						return errors.New("cannot verify local node")
					}
					body, _ := json.Marshal(map[string]any{"addr": peer.Addr, "direct": true})
					req, err := http.NewRequestWithContext(ctx, "POST", "http://"+addr+"/api/peers", bytes.NewReader(body))
					if err != nil {
						return err
					}
					req.Header.Set("X-Tandem-Auth", nodeAuth(cfg.Key, addr))
					req.Header.Set("Content-Type", "application/json")
					resp, err := client.Do(req)
					if err != nil {
						return err
					}
					resp.Body.Close()
					if resp.StatusCode != 204 {
						return fmt.Errorf("could not save device: HTTP %d", resp.StatusCode)
					}
				}
				return json.NewEncoder(os.Stdout).Encode(peer)
			}
			err = e
		}
		return fmt.Errorf("peer verification failed: %v", err)
	}
	path := "/api/devices"
	if args[0] == "status" {
		path += "?local=1"
	}
	req, err := http.NewRequestWithContext(ctx, "GET", "http://"+addr+path, nil)
	if err != nil {
		return err
	}
	req.Header.Set("X-Tandem-Auth", nodeAuth(cfg.Key, addr))
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("local node returned HTTP %d", resp.StatusCode)
	}
	var devices []Device
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&devices); err != nil {
		return err
	}
	if len(devices) == 0 || !devices[0].Self || devices[0].ID != "screen:"+cfg.ID {
		return errors.New("unexpected local node identity")
	}
	return json.NewEncoder(os.Stdout).Encode(devices)
}
