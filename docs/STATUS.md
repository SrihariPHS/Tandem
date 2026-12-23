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

"Real" means a real desktop. "Test screen" means the built-in synthetic display. CI means a disposable GitHub machine.

| | See and control it | Use it to control others |
|---|---|---|
| macOS | Real viewing on a Mac mini M4. Control only against the test screen: this Mac has not granted Accessibility | Chrome verified. Safari not yet |
| Windows | Compiles and lints in CI. Not yet run | Any modern browser, unverified |
| Linux X11 | Real capture and typing seen in CI; clicking and clipboard fixes await a run | Chrome verified in CI |
| Linux Wayland | Written, never run. The desktop asks for consent each time | Same as above |
| Android | Not possible yet | App written, not yet built |
| iPhone, iPad | iOS lets no app control it | App builds for the simulator, not yet opened |

No physical phone has been tested.

## Measured so far

Mac mini M4, viewer in Chrome on the same Mac, so radio time is excluded.

- Host file: 17.8 MB. Idle: 0% CPU, 12 to 14 MB.
- Tap to picture: 407 to 553 ms median. First pairing and picture: 0.4 to 1.5 s.
- Screen to eye: 46 to 89 ms median, 117 to 149 ms at the 95th percentile.
- While viewing: 3.3 to 4.1% CPU, 47 to 62 MB, hardware H.264, about 6 ms to encode a frame.
- The picture returns about 0.65 s after a restarted host answers.

These benchmark runs were held near 17 fps by macOS slowing timers in the shell that ran them. Figures at 60 fps are still owed.

Website: no axe violations at 1440 and 390 wide, no sideways scrolling from 320 to 1440, main content in 0.7 s on a throttled phone.

## Still to prove

- Bad networks (`e2e/network.mjs`), long sessions, sleep and wake, changing network, battery use.
- The desktop window on all three systems, both phone apps, and Safari.
- Signed installers, which need an Apple certificate and a Windows one.
