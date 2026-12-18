package main

import (
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"

	"github.com/skip2/go-qrcode"
)

// Builds a node can hand to new devices: one command installs, joins the
// household key and starts on sign-in.
var downloadNames = map[string]bool{
	"tandem-node-linux-arm64": true, "tandem-node-linux-amd64": true,
	"tandem-node-windows-arm64.exe": true, "tandem-node-darwin-amd64": true,
	"tandem-node-windows-amd64.exe": true, "tandem-node-darwin-arm64": true,
}

func downloadsDir() string {
	var dirs []string
	if exe, err := os.Executable(); err == nil {
		exe, _ = filepath.EvalSymlinks(exe)
		dirs = append(dirs, filepath.Join(filepath.Dir(exe), "../Resources/downloads"), filepath.Join(filepath.Dir(exe), "downloads"))
	}
	if runtime.GOOS == "windows" {
		dirs = append(dirs, filepath.Join(os.Getenv("LOCALAPPDATA"), "Tandem", "downloads"))
	} else {
		home, _ := os.UserHomeDir()
		dirs = append(dirs, filepath.Join(home, ".local/share/tandem/downloads"))
	}
	for _, d := range dirs {
		if _, err := os.Stat(filepath.Join(d, "tandem-node-linux-amd64")); err == nil {
			return d
		}
	}
	return ""
}

// origin is the address new devices should download from: the LAN address
// even when the page was opened on localhost.
func (s *Server) origin(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.Host)
	if err != nil {
		host = r.Host
	}
	if h := strings.Trim(host, "[]"); h == "localhost" || h == "127.0.0.1" || h == "::1" {
		host = lanAddr()
	}
	return "http://" + net.JoinHostPort(strings.Trim(host, "[]"), strconv.Itoa(s.webPort))
}

func (s *Server) installRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /download/{name}", s.guard(func(w http.ResponseWriter, r *http.Request) {
		name, dir := r.PathValue("name"), downloadsDir()
		if !downloadNames[name] || dir == "" {
			http.Error(w, "This device has no installers. Get tandem-node from the Tandem Mac app.", http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Disposition", "attachment; filename=\""+strings.Replace(strings.Replace(name, "-darwin-arm64", "", 1), "-windows-amd64", "", 1)+"\"")
		http.ServeFile(w, r, filepath.Join(dir, name))
	}))
	mux.HandleFunc("GET /install.sh", s.guard(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/x-shellscript")
		fmt.Fprintf(w, installSh, shq(s.origin(r)), shq(s.cfg.Key))
	}))
	mux.HandleFunc("GET /install.ps1", s.guard(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		fmt.Fprintf(w, installPs1, psq(s.origin(r)), psq(s.cfg.Key))
	}))
	// QR for the phone link: scan with the camera, land in Tandem signed in.
	mux.HandleFunc("GET /api/phone-qr.png", s.guard(func(w http.ResponseWriter, r *http.Request) {
		png, err := qrcode.Encode(s.origin(r)+"/#k="+s.cfg.Key, qrcode.Medium, 512)
		if err != nil {
			http.Error(w, err.Error(), 500)
			return
		}
		w.Header().Set("Content-Type", "image/png")
		w.Header().Set("Cache-Control", "no-store")
		w.Write(png)
	}))
	mux.HandleFunc("GET /api/install", s.guard(func(w http.ResponseWriter, r *http.Request) {
		o := s.origin(r)
		k := s.cfg.Key
		writeJSON(w, map[string]any{
			"available": downloadsDir() != "",
			"unix":      fmt.Sprintf("curl -fsSL -H 'X-Tandem-Key: %s' %s/install.sh | sh", shq(k), o),
			"windows":   fmt.Sprintf("irm %s/install.ps1 -Headers @{'X-Tandem-Key'='%s'} | iex", o, psq(k)),
			"phone":     o + "/#k=" + k,
		})
	}))
}

const installSh = `#!/bin/sh
# Tandem installer: downloads tandem-node, joins your household and starts it on sign-in.
set -e
ORIGIN='%s'
KEY='%s'
case "$(uname -s)" in Linux) os=linux ;; Darwin) os=darwin ;; *) echo "Unsupported system"; exit 1 ;; esac
case "$(uname -m)" in aarch64|arm64) arch=arm64 ;; x86_64|amd64) arch=amd64 ;; *) echo "Unsupported CPU $(uname -m)"; exit 1 ;; esac
mkdir -p "$HOME/.local/bin"
echo "Downloading tandem-node for $os/$arch…"
curl -fsSL -H "X-Tandem-Key: $KEY" -o "$HOME/.local/bin/tandem-node.new" "$ORIGIN/download/tandem-node-$os-$arch"
chmod +x "$HOME/.local/bin/tandem-node.new"
mv "$HOME/.local/bin/tandem-node.new" "$HOME/.local/bin/tandem-node"
"$HOME/.local/bin/tandem-node" join "$KEY" >/dev/null
"$HOME/.local/bin/tandem-node" install
if [ "$os" = linux ]; then
  if ! id -nG | tr ' ' '\n' | grep -qx input; then
    echo "To control this computer remotely, allow input once:  sudo usermod -aG input $USER  (then sign out and in)"
  fi
  if command -v ufw >/dev/null && sudo -n true 2>/dev/null && sudo -n ufw status | grep -q "Status: active"; then
    for net in 192.168.0.0/16 10.0.0.0/8 172.16.0.0/12; do
      sudo -n ufw allow from $net to any port 48474:48475,48480 proto tcp comment tandem >/dev/null
      sudo -n ufw allow from $net to any port 48479 proto udp comment tandem-discovery >/dev/null
    done
    echo "Opened Tandem's ports to your local network in ufw."
  elif command -v ufw >/dev/null; then
    echo "If ufw is on, open Tandem to your network:  sudo ufw allow from 192.168.0.0/16 to any port 48474:48480 proto tcp && sudo ufw allow from 192.168.0.0/16 to any port 48479 proto udp"
  fi
  if [ -n "$WAYLAND_DISPLAY" ] && ! command -v wf-recorder >/dev/null; then echo "To share this screen, install wf-recorder."; fi
  if [ -z "$WAYLAND_DISPLAY" ] && ! command -v ffmpeg >/dev/null; then echo "To share this screen, install ffmpeg."; fi
fi
echo "Done. This computer now appears in Tandem on your other devices."
`

const installPs1 = `# Tandem installer for Windows: downloads tandem-node, joins your household, starts on sign-in.
$ErrorActionPreference = 'Stop'
$origin = '%s'
$key = '%s'
$dir = Join-Path $env:LOCALAPPDATA 'Tandem'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$exe = Join-Path $dir 'tandem-node.exe'
$arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') { 'arm64' } else { 'amd64' }
Write-Host 'Downloading tandem-node for Windows...'
Get-Process tandem-node -ErrorAction SilentlyContinue | Stop-Process -Force
Invoke-WebRequest -UseBasicParsing -Headers @{'X-Tandem-Key'=$key} -Uri "$origin/download/tandem-node-windows-$arch.exe" -OutFile $exe
& $exe join $key | Out-Null
& $exe install
if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) {
  if (Get-Command winget -ErrorAction SilentlyContinue) {
    Write-Host 'Installing ffmpeg (needed to share this screen)...'
    winget install --id Gyan.FFmpeg -e --silent --accept-source-agreements --accept-package-agreements | Out-Null
  } else {
    Write-Host 'To share this screen, install ffmpeg from https://www.gyan.dev/ffmpeg/builds/ and put ffmpeg.exe next to tandem-node.exe'
  }
}
Get-Process tandem-node -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Process $exe -WindowStyle Hidden
Write-Host 'If Windows asks, allow tandem-node on private networks. This PC now appears in Tandem on your other devices.'
`

// shq and psq escape a value for a single-quoted sh or PowerShell string.
func shq(v string) string { return strings.ReplaceAll(v, "'", `'\''`) }
func psq(v string) string { return strings.ReplaceAll(v, "'", "''") }
