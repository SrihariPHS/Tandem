package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"net"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"
)

// Inspect the local SSH banner only. Never attempt a login or supply credentials.
func sshReady(address string) bool {
	conn, err := net.DialTimeout("tcp", address, time.Second)
	if err != nil {
		return false
	}
	defer conn.Close()
	conn.SetReadDeadline(time.Now().Add(time.Second))
	banner, err := bufio.NewReaderSize(conn, 256).ReadSlice('\n')
	return err == nil && strings.HasPrefix(string(banner), "SSH-")
}
func sshCommand(args []string) error {
	if len(args) == 0 || len(args) == 1 && args[0] == "status" {
		return json.NewEncoder(os.Stdout).Encode(map[string]any{"os": runtime.GOOS, "localSSH": sshReady("127.0.0.1:22") || sshReady("[::1]:22"), "port": 22})
	}
	if len(args) != 1 || args[0] != "setup" {
		return errors.New("usage: tandem-node ssh [status|setup]")
	}
	// This explicit local action leaves authentication and permission prompts
	// to the OS. No key changes, password collection or firewall changes.
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "darwin":
		cmd = exec.Command("/usr/bin/open", "x-apple.systempreferences:com.apple.Sharing-Settings.extension?RemoteLogin")
	case "linux":
		var unit string
		for _, name := range []string{"ssh.service", "sshd.service"} {
			state, err := exec.Command("systemctl", "show", "-p", "LoadState", "--value", name).Output()
			if err == nil && strings.TrimSpace(string(state)) == "loaded" {
				unit = name
				break
			}
		}
		if unit == "" {
			return errors.New("install OpenSSH server and start systemd before setup")
		}
		cmd = exec.Command("systemctl", "enable", "--now", unit)
	case "windows":
		cmd = exec.Command("powershell.exe", "-NoProfile", "-Command", `$ErrorActionPreference='Stop'; Get-Service sshd | Out-Null; Start-Service sshd; Set-Service sshd -StartupType Automatic`)
	default:
		return errors.New("unsupported operating system")
	}
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	return cmd.Run()
}
