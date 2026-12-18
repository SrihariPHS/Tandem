// tandem-node: one small program per computer that makes every Tandem device
// reachable from every other one. It shares this screen (Linux, Windows),
// mirrors phones plugged in over USB, finds other devices on the network,
// and serves the Tandem web app at http://localhost:48480.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

// version is set at build time (scripts/build.sh).
var version = "dev"

const usage = `Tandem node: see and control your computers and phone from any of them.

  tandem-node               start (web app at http://localhost:48480)
  tandem-node ssh           check SSH on port 22 (setup opens Mac settings or enables installed sshd on Linux/Windows)
  tandem-node access        show per-device policy (allow NODE_ID, revoke NODE_ID, restrict, household)
  tandem-node status        local readiness as JSON
  tandem-node devices       all devices as JSON
  tandem-node link NAME     verify and remember a computer via the local node
  tandem-node check NAME    verify a private peer by name or IP without saving it
  tandem-node key           show this household's key and a join link
  tandem-node join KEY      use the key from your other devices
  tandem-node install       start automatically when you sign in
  tandem-node uninstall     stop starting automatically

Options for start: -web 48480 -port 48474 -name "Desk PC" -no-share
`

func main() {
	log.SetFlags(log.Ltime)
	cfg, err := loadConfig()
	if err != nil {
		fail("Could not read %s: %v", configPath(), err)
	}
	args := os.Args[1:]
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		switch args[0] {
		case "ssh":
			if err := sshCommand(args[1:]); err != nil {
				fail("%v", err)
			}
		case "access":
			if err := accessCommand(cfg, args[1:]); err != nil {
				fail("%v", err)
			}
		case "status", "devices", "check", "link":
			if err := agentCommand(cfg, args); err != nil {
				fail("%v", err)
			}
		case "key":
			fmt.Printf("Key: %s\nOn another device:  tandem-node join %s\nIn a browser:       http://%s:48480/#k=%s\n",
				cfg.Key, cfg.Key, lanAddr(), cfg.Key)
		case "join":
			if len(args) < 2 || len(strings.TrimSpace(args[1])) < 12 {
				fail("Usage: tandem-node join KEY (at least 12 characters)")
			}
			cfg.Key = strings.TrimSpace(args[1])
			if err := cfg.Save(); err != nil {
				fail("%v", err)
			}
			fmt.Println("Joined. Restart tandem-node to use the new key.")
		case "install":
			if err := install(); err != nil {
				fail("%v", err)
			}
		case "uninstall":
			if err := uninstall(); err != nil {
				fail("%v", err)
			}
		case "version":
			fmt.Println("tandem-node", version)
		case "help", "-h", "--help":
			fmt.Print(usage)
		default:
			fmt.Print(usage)
			os.Exit(2)
		}
		return
	}
	fs := flag.NewFlagSet("tandem-node", flag.ExitOnError)
	fs.Usage = func() { fmt.Print(usage) }
	webPort := fs.Int("web", 48480, "web app port")
	hostPort := fs.Int("port", 48474, "screen sharing port (and the next one)")
	name := fs.String("name", "", "name shown on other devices")
	noShare := fs.Bool("no-share", false, "do not share this screen")
	fs.Parse(args)
	if *name != "" {
		cfg.Name = *name
		cfg.Save()
	}
	serve(cfg, *webPort, *hostPort, !*noShare)
}

func serve(cfg *Config, webPort, hostPort int, share bool) {
	s := &Server{cfg: cfg, phones: NewPhones(), webPort: webPort}
	switch {
	case !share:
		s.hostError = "Screen sharing is turned off on this computer."
	case runtime.GOOS == "darwin":
		// Macs share through the Tandem app or MiniCastHost; point others at it.
		s.probe = macHostPort
	default:
		if _, err := captureCommand(context.Background(), 1920); err != nil {
			s.hostError = err.Error()
			break
		}
		inj, err := newInjector()
		if err != nil {
			log.Printf("Control disabled: %v", err)
		}
		h := &Host{Key: []byte(cfg.Key), Inject: inj, MaxWidth: 1920}
		h.Capture = func(ctx context.Context) (*exec.Cmd, error) { return captureCommand(ctx, h.MaxWidth) }
		if err := h.Listen(hostPort); err != nil {
			s.hostError = fmt.Sprintf("Port %d is busy: %v", hostPort, err)
			break
		}
		s.host, s.hostPort = h, hostPort
		log.Printf("Sharing this screen on ports %d and %d", hostPort, hostPort+1)
	}
	s.disc = &Discovery{self: func() Beacon {
		port, _ := s.cachedHosting()
		return Beacon{Tandem: 1, ID: cfg.ID, Name: cfg.Name, OS: osName(), Web: webPort, Host: port, Hint: keyHint(cfg.Key)}
	}}
	if err := s.disc.Start(); err != nil {
		log.Printf("Discovery off (port %d busy): %v", beaconPort, err)
	}
	ln, err := net.Listen("tcp", fmt.Sprintf(":%d", webPort))
	if err != nil {
		fail("Port %d is busy. Is tandem-node already running?", webPort)
	}
	log.Printf("Tandem is ready: open http://localhost:%d", webPort)
	srv := &http.Server{Handler: s.Routes(), ReadHeaderTimeout: 10 * time.Second}
	log.Fatal(srv.Serve(guardedListener{ln, accessPath()}))
}

// MiniCast replaces its control client on accept, before authentication.
// A periodic TCP probe would disconnect the viewer every five seconds.
func macHostPort() (int, string) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/usr/sbin/lsof", "-nP", "-a", "-u", fmt.Sprint(os.Getuid()),
		"-iTCP:47474-47475", "-iTCP:48474-48475", "-sTCP:LISTEN", "-Fpcn").Output()
	if err != nil && len(out) == 0 {
		if e, ok := err.(*exec.ExitError); !ok || e.ExitCode() != 1 {
			return 0, "Could not check screen sharing on this Mac."
		}
	}
	return macListeners(string(out))
}

func macListeners(list string) (int, string) {
	// Both sockets must belong to the same host. Never send the household
	// key to an unrelated listener or a USB-only Tandem session.
	var name string
	var control, video, native bool
	for _, line := range strings.Split(list, "\n") {
		switch {
		case strings.HasPrefix(line, "p"):
			name, control, video = "", false, false
		case strings.HasPrefix(line, "c"):
			name = line[1:]
		case name == "MiniCastHost":
			control = control || line == "n*:47474"
			video = video || line == "n*:47475"
			if control && video {
				return 47474, ""
			}
		case name == "Tandem" && line == "n*:48474":
			native = true
		}
	}
	if native {
		return 0, "Open View a Mac in Tandem and use the session token shown by the sharing Mac."
	}
	return 0, "Start MiniCastHost for browser access, or share directly in Tandem."
}

// lanAddr is this machine's address on the local network: a private IPv4 on
// a real broadcast interface (VPN tunnels and container bridges skipped).
func lanAddr() string {
	ifaces, _ := net.Interfaces()
	for _, ifc := range ifaces {
		name := ifc.Name
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagBroadcast == 0 || ifc.Flags&net.FlagLoopback != 0 {
			continue
		}
		skip := false
		for _, p := range []string{"docker", "br-", "veth", "bridge", "vmnet", "vboxnet", "virbr", "utun", "tun", "tap"} {
			if strings.HasPrefix(name, p) {
				skip = true
			}
		}
		if skip {
			continue
		}
		addrs, _ := ifc.Addrs()
		for _, a := range addrs {
			if n, ok := a.(*net.IPNet); ok && n.IP.To4() != nil && n.IP.IsPrivate() {
				return n.IP.String()
			}
		}
	}
	return "localhost"
}

func fail(format string, a ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", a...)
	os.Exit(1)
}

func install() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	exe, _ = filepath.EvalSymlinks(exe)
	home, _ := os.UserHomeDir()
	switch runtime.GOOS {
	case "darwin":
		p := filepath.Join(home, "Library/LaunchAgents/com.srihari.tandem-node.plist")
		plist := fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.srihari.tandem-node</string>
<key>ProgramArguments</key><array><string>%s</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
<key>StandardErrorPath</key><string>%s/Library/Logs/tandem-node.log</string>
</dict></plist>
`, exe, home)
		os.MkdirAll(filepath.Dir(p), 0o755)
		if err := os.WriteFile(p, []byte(plist), 0o644); err != nil {
			return err
		}
		exec.Command("launchctl", "bootout", fmt.Sprintf("gui/%d", os.Getuid()), p).Run()
		if out, err := exec.Command("launchctl", "bootstrap", fmt.Sprintf("gui/%d", os.Getuid()), p).CombinedOutput(); err != nil {
			return fmt.Errorf("launchctl: %s", out)
		}
	case "linux":
		p := filepath.Join(home, ".config/systemd/user/tandem-node.service")
		unit := fmt.Sprintf(`[Unit]
Description=Tandem node
After=graphical-session.target
PartOf=graphical-session.target

[Service]
ExecStart=%s
Restart=on-failure
RestartSec=3

[Install]
WantedBy=graphical-session.target
`, exe)
		os.MkdirAll(filepath.Dir(p), 0o755)
		if err := os.WriteFile(p, []byte(unit), 0o644); err != nil {
			return err
		}
		for _, args := range [][]string{{"daemon-reload"}, {"enable", "tandem-node"}, {"restart", "tandem-node"}} {
			if out, err := exec.Command("systemctl", append([]string{"--user"}, args...)...).CombinedOutput(); err != nil {
				return fmt.Errorf("systemctl %s: %s", args[0], out)
			}
		}
	case "windows":
		if out, err := exec.Command("reg", "add", `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, "/v", "Tandem", "/t", "REG_SZ", "/d", `"`+exe+`"`, "/f").CombinedOutput(); err != nil {
			return fmt.Errorf("reg: %s", out)
		}
		exec.Command(exe).Start()
	default:
		return fmt.Errorf("not supported on %s", runtime.GOOS)
	}
	fmt.Println("Tandem will start when you sign in. Open http://localhost:48480")
	return nil
}

func uninstall() error {
	home, _ := os.UserHomeDir()
	switch runtime.GOOS {
	case "darwin":
		p := filepath.Join(home, "Library/LaunchAgents/com.srihari.tandem-node.plist")
		exec.Command("launchctl", "bootout", fmt.Sprintf("gui/%d", os.Getuid()), p).Run()
		return os.Remove(p)
	case "linux":
		exec.Command("systemctl", "--user", "disable", "--now", "tandem-node").Run()
		return os.Remove(filepath.Join(home, ".config/systemd/user/tandem-node.service"))
	case "windows":
		return exec.Command("reg", "delete", `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, "/v", "Tandem", "/f").Run()
	}
	return nil
}
