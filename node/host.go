package main

import (
	"bufio"
	"context"
	"encoding/binary"
	"fmt"
	"log"
	"net"
	"os/exec"
	"sync"
	"time"
)

// Injector posts remote input on this machine.
type Injector interface {
	Inject(Input)
	Release() // let go of held buttons and modifiers
	Close()
}

// CaptureFunc starts the screen encoder; the host owns its lifetime.
type CaptureFunc func(ctx context.Context) (*exec.Cmd, error)

// Host serves this screen over the MiniCast protocol (port, port+1) to the
// Mac app, other Tandem nodes and the web viewer. Unlike the Mac host it fans
// one capture out to several viewers.
type Host struct {
	Key      []byte
	Capture  CaptureFunc
	Inject   Injector
	MaxWidth int

	mu        sync.Mutex
	viewers   map[*viewer]bool
	controls  int
	cancel    context.CancelFunc
	restartAt time.Time
	Status    string
}

type viewer struct {
	frames  chan AU
	needKey bool
}

func (h *Host) Listen(port int) error {
	h.viewers = map[*viewer]bool{}
	h.Status = "Ready"
	for i, video := range []bool{false, true} {
		ln, err := net.Listen("tcp", fmt.Sprintf(":%d", port+i))
		if err != nil {
			return err
		}
		go func(ln net.Listener, video bool) {
			for {
				c, err := ln.Accept()
				if err != nil {
					return
				}
				if !privateAddr(c.RemoteAddr()) {
					c.Close()
					continue
				}
				go h.serve(c, video)
			}
		}(guardedListener{ln, accessPath()}, video)
	}
	return nil
}

func (h *Host) serve(c net.Conn, video bool) {
	defer c.Close()
	if tc, ok := c.(*net.TCPConn); ok {
		tc.SetNoDelay(true)
	}
	r := bufio.NewReader(c)
	c.SetReadDeadline(time.Now().Add(6 * time.Second))
	t, p, err := readMsg(r, 2048)
	if err != nil || t != msgAuth || !tokenMatches(p, h.Key) {
		writeMsg(c, msgAuthFail, []byte("Token rejected"))
		return
	}
	c.SetReadDeadline(time.Time{})
	if video {
		h.streamTo(c)
		return
	}
	h.mu.Lock()
	h.controls++
	h.mu.Unlock()
	// Size is unknown before the first frame; no client relies on it.
	writeMsg(c, msgAuthOK, []byte{0, 0, 0, 0, 30})
	defer func() {
		h.mu.Lock()
		h.controls--
		last := h.controls == 0
		h.mu.Unlock()
		if last && h.Inject != nil {
			h.Inject.Release()
		}
	}()
	for {
		t, p, err := readMsg(r, 4096)
		if err != nil {
			return
		}
		if t == msgKeyframeReq {
			h.requestKeyframe()
		} else if in, ok := parseInput(t, p); ok && h.Inject != nil {
			h.Inject.Inject(in)
		}
	}
}

func (h *Host) streamTo(c net.Conn) {
	v := &viewer{frames: make(chan AU, 8), needKey: true}
	h.mu.Lock()
	h.viewers[v] = true
	if h.cancel == nil {
		h.startLocked()
	} else {
		h.restartLocked() // a fresh encoder starts with a keyframe for the newcomer
	}
	h.mu.Unlock()
	writeMsg(c, msgAuthOK, nil)
	done := make(chan struct{})
	go func() { // detect the viewer hanging up
		buf := make([]byte, 64)
		for {
			if _, err := c.Read(buf); err != nil {
				close(done)
				return
			}
		}
	}()
	defer func() {
		h.mu.Lock()
		delete(h.viewers, v)
		if len(h.viewers) == 0 && h.cancel != nil {
			h.cancel()
			h.cancel = nil
		}
		h.mu.Unlock()
	}()
	for {
		select {
		case <-done:
			return
		case au := <-v.frames:
			payload := make([]byte, 8+len(au.Data))
			binary.BigEndian.PutUint64(payload, uint64(au.PTS))
			copy(payload[8:], au.Data)
			t := byte(msgFrameDelta)
			if au.Key {
				t = msgFrameKey
			}
			c.SetWriteDeadline(time.Now().Add(10 * time.Second))
			if writeMsg(c, t, payload) != nil {
				return
			}
		}
	}
}

func (h *Host) requestKeyframe() {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.cancel != nil && time.Since(h.restartAt) > 2*time.Second {
		h.restartLocked()
	}
}

func (h *Host) restartLocked() {
	if h.cancel != nil {
		h.cancel()
	}
	h.startLocked()
}

// startLocked runs the encoder until cancelled; must hold h.mu.
func (h *Host) startLocked() {
	ctx, cancel := context.WithCancel(context.Background())
	h.cancel = cancel
	h.restartAt = time.Now()
	go func() {
		err := h.run(ctx)
		h.mu.Lock()
		defer h.mu.Unlock()
		if ctx.Err() != nil {
			return
		}
		h.Status = "Capture stopped: " + err.Error()
		log.Print(h.Status)
		// Keep trying while someone is watching, without spinning.
		if len(h.viewers) > 0 {
			time.AfterFunc(2*time.Second, func() {
				h.mu.Lock()
				defer h.mu.Unlock()
				if ctx.Err() == nil && h.cancel != nil && len(h.viewers) > 0 {
					h.startLocked()
				}
			})
		}
	}()
}

func (h *Host) run(ctx context.Context) error {
	cmd, err := h.Capture(ctx)
	if err != nil {
		return err
	}
	stderr := &lastLine{}
	cmd.Stderr = stderr
	out, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	h.mu.Lock()
	h.Status = "Sharing"
	h.mu.Unlock()
	a := &assembler{emit: func(au AU) { h.publish(ctx, au) }}
	readAnnexB(out, a)
	err = cmd.Wait()
	if msg := stderr.String(); msg != "" {
		return fmt.Errorf("%s", msg)
	}
	if err == nil {
		err = fmt.Errorf("encoder exited")
	}
	return err
}

func (h *Host) publish(ctx context.Context, au AU) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if ctx.Err() != nil {
		return // a replaced encoder's leftovers must not interleave with the new stream
	}
	for v := range h.viewers {
		if v.needKey && !au.Key {
			continue
		}
		select {
		case v.frames <- au:
			v.needKey = false
		default:
			v.needKey = true // slow viewer: skip to the next keyframe
		}
	}
	// Force a keyframe only when nobody is being served; a single slow viewer
	// waits for the next natural one (at most 60 frames) instead of making
	// everyone's encoder restart.
	all := len(h.viewers) > 0
	for v := range h.viewers {
		all = all && v.needKey
	}
	if all && time.Since(h.restartAt) > 2*time.Second {
		h.restartLocked()
	}
}
