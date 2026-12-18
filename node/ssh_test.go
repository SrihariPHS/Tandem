package main

import (
	"io"
	"net"
	"testing"
)

func TestSSHReadiness(t *testing.T) {
	for banner, want := range map[string]bool{"SSH-2.0-example\r\n": true, "HTTP/1.1 200 OK\r\n": false, "": false} {
		l, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		go func() {
			c, err := l.Accept()
			if err == nil {
				io.WriteString(c, banner)
				c.Close()
			}
		}()
		got := sshReady(l.Addr().String())
		l.Close()
		if got != want {
			t.Error(banner)
		}
	}
}
