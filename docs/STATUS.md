# Rebuild status

Read this first when resuming. Update it whenever something is verified.

## Decisions

- **Language: Rust** for the host. Blood (v0.0.19, 22 December 2026) was assessed at Srihari's suggestion: its README calls it early pre-alpha, its cryptography is unaudited, its ownership checker has known gaps and Windows is experimental. Not suitable for software that controls computers.
- **Media: libwebrtc** through LiveKit's maintained crate (Apache-2.0). It gives capture, hardware H.264, congestion control and DTLS encryption on macOS, Windows and Linux.
- **Phones use a web interface**, so an iPhone needs nothing installed. Native shells wrap the same files.
- **Identity comes from Tailscale** (`tailscale whois`), plus a per-device token tied to the paired node.
- Port 48800 and a separate settings folder, so the old Tandem (48480, 47474, 48474) keeps running untouched.
- `main` keeps the previous version. Rolling back means not installing the new one.

## Learned the hard way

- When answering, WebRTC sends the first codec in the *viewer's* offer. The host reorders the offer so H.264 leads.
- Browsers claim H.264 level 3.1. Without lifting it, encoders limit 1080p.
- enigo maps absolute positions to the main monitor only on Windows, so pointer moves use `SendInput` directly.

## Host and viewer matrix

| | See and control it | Use it to control others |
|---|---|---|
| macOS | Verified viewing (Mac mini M4) | Any modern browser |
| Windows | Written, not yet built | Any modern browser |
| Linux X11 | Written, not yet built | Any modern browser |
| Linux Wayland | Written. The desktop asks for consent each time | Any modern browser |
| Android | Planned: view and control through Android's own consent screens | Browser, app planned |
| iPhone, iPad | View only at best: iOS lets no app control it | Safari, app planned |
