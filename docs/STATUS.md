# Rebuild status

Read this first when resuming. Update it whenever something is verified.

## Decisions

- **Language: Rust** for the host. Blood (v0.0.19, 22 December 2026) was assessed at Srihari's suggestion: its README calls it early pre-alpha, its cryptography is unaudited, its ownership checker has known gaps and Windows is experimental. Not suitable for software that controls computers.
- **Media: libwebrtc** through LiveKit's maintained crate (Apache-2.0). It gives capture, hardware H.264, congestion control and DTLS encryption on macOS, Windows and Linux.
- **Phones use a web interface**, so an iPhone needs nothing installed. Native shells wrap the same files.
- **Identity comes from Tailscale** (`tailscale whois`), plus a per-device token tied to the paired node.
- **Linked devices** keep one shared list with no server (`links.rs`). A list is taken only from a device already on it, as identified by Tailscale, and a computer also requires the same account. The newest decision wins, so unlinking reaches everyone. Being on the same Tailscale is never enough by itself: accounts often hold other people's machines. Android cannot ask Tailscale who is calling, so it relies on the address and learns its links when sharing starts.
- Port 48800 and a separate settings folder, so the old Tandem (48480, 47474, 48474) keeps running untouched.
- `main` keeps the previous version. Rolling back means not installing the new one.

## Learned the hard way

- When answering, WebRTC sends the first codec in the *viewer's* offer. The host reorders the offer so H.264 leads.
- Browsers claim H.264 level 3.1. Without lifting it, encoders limit 1080p.
- enigo maps absolute positions to the main monitor only on Windows, so pointer moves use `SendInput` directly.

- WebRTC on Android finds its native functions by name. Without LiveKit's `configure_jni_symbols` the app dies when the first viewer connects.
- WebRTC offers H.264 on every Android phone, even one with no H.264 chip, and then sends nothing. The phone reports what it can encode.
- Android 13 and later deny the accessibility switch to apps from outside the Play Store until **Allow restricted settings** is chosen in App info. `adb install` hides this. Setup explains it.
- From Android 15's first quarterly update, locking the phone ends screen sharing (Google's documentation; the emulator here is older and carries on, with or without a PIN). So a phone cannot be reached unattended.
- On Windows, WebRTC ignores the loopback adapter, so tests need a real network adapter.
- The phone keyboard covers a fixed page. `lib/keyboard.svelte.ts` measures what is left.
- A macOS web view never calls `requestVideoFrameCallback`, though the video plays. The viewer also accepts `loadeddata`.
- macOS hides a key coming up while ⌘ is held. `RealKeys` releases shortcut letters itself.
- macOS ties permissions to the exact build when an app has no certificate, so every new build must be allowed again. A stale entry blocks the new one: `tccutil reset ScreenCapture com.srihari.tandem.desktop`, and the same for `Accessibility`.
- macOS asks for a permission in its own window. Opening Settings at the same moment covers it.
- A frozen machine closes no connection. The viewer asks for a sign of life every 5 seconds.
- Tests must not open the owner's own shell: it writes to their history, and two starting together wait on its lock.

## Host and viewer matrix

"Real" means a real desktop. "Test screen" means the built-in synthetic display. CI means a disposable GitHub machine. No physical phone has been tested by us. An Oppo A96 was paired with the Mac app by its owner; nothing was recorded.

| | See and control it | Use it to control others |
|---|---|---|
| macOS | The app itself on a Mac mini M4, over its Tailscale address: real screen, clicking, typing with accents, Enter, Disconnect now. Viewer was Chrome on the same Mac | App window: pairing by code and picture, from the test screen. Chrome verified. Safari not yet |
| Windows | Real desktop in CI: picture, clicking, typing, accents, clipboard, terminal | App window built, not opened yet. Any modern browser, unverified |
| Linux X11 | Real desktop in CI: the same | Chrome verified in CI |
| Linux Wayland | Sway in a container, with no keyboard attached: picture, clicking, typing, accents, clipboard. The consent prompt was answered by configuration. GNOME and KDE Plasma do not offer the input route Tandem uses, so it reports them as view only; checked against Weston, not against either desktop | Same as above |
| Android | Emulator, Android 15: consent, picture, tapping, swiping, scrolling, typing with accents, Back/Home/Recent, rotation, copying to it, losing touch permission, a stalled app, removal, Stop sharing. No terminal or files | Emulator: pairing, picture, terminal, keyboard |
| iPhone, iPad | iOS lets no app control it | Simulator: pairing, picture, terminal, keyboard |

## Measured

Mac mini M4, viewer in Chrome on the same Mac, so radio time is excluded.

- The Mac app with nobody connected: 0.04 s of processor time in a minute (under 0.1% of a core), 30 MB. With every window closed: nothing measurable in 30 s, 27 MB.
- One small spinner on the real screen, nobody touching: 21 pictures a second at 3.9% of a core. Before calm pacing it was 52 at 7.1%. Large movement: 51 at 6.3%.
- Linux (container, software encoding): nobody connected 0.0% and 6 MB, a still screen 4.3%, a small spinner 18%, after leaving 0.0% and 22 MB.
- Android app, sharing on, hidden, nobody watching (emulator): 0.6% of a core. It was 1.5% while its hidden page kept running.
- Idle, bare host: 0% CPU, 11 MB. While viewing: 13% of one core, 55 MB, hardware H.264, 5.7 ms to encode a frame. Afterwards: 0%, 39 MB.
- Tap to picture: 251 ms median, 297 ms worst. First pairing and picture: 1.9 s.
- Screen to eye: 39 ms median, 64 ms at the 95th percentile, at 52 fps (limited by the test screen's own clock).
- 25 minutes of continuous viewing: 52 fps, about 9% of one core and 30 MB throughout, one connection, no errors (`e2e/soak.mjs`).
- A restarted host is seen again in about 0.5 s. A frozen one is noticed within 10 s.

Linux CI machine, software encoding, with the network made worse on purpose:

| | Tap to picture | Frames per second | Screen to eye, median and 95th percentile |
|---|---|---|---|
| Good Wi-Fi | 0.4 s | 55 | 83 and 97 ms |
| Phone signal | 1.2 s | 55 | 96 and 108 ms |
| Poor signal: 1.5 Mbps, 3% loss, 180 ms round trip | 5.4 s | 28 | 163 and 467 ms |

On the poor signal the opening goes to replacing lost packets while connecting (1.8 s), setting up encryption (1.2 s) and sending the first whole picture (1.5 s). After 20 seconds with no signal the picture returns in 2.5 s. Runs vary by about a second.

Emulator timings are not reported: its encoder and decoder are software on a shared Mac.

Website: no axe violations at 1440 and 390 wide, no sideways scrolling from 320 to 1440, main content in 0.7 s on a throttled phone.

## Still to prove

- Physical phones: hardware encoding on Android, heat, battery, radio delay, the camera scan.
- Two real machines over Tailscale, including a relayed connection.
- Sessions of hours, sleep and wake, changing network on a real phone.
- Safari on a Mac, and GNOME or KDE Plasma on Wayland. Controlling those two needs the RemoteDesktop portal, which is not written.
- The desktop app: its two-way window on Windows, and viewing a real second computer from it. The window opens, survives closing, stays a single copy and comes back on macOS, Windows 11 (the installer built for commit 4de0f46, x64 emulated on ARM) and Linux (X11 and Wayland). The Windows uninstaller removes the app and its sign-in entry but leaves its settings folders. On a Mac the window also comes forward when a device asks, and quits cleanly.
- Signed installers, which need an Apple certificate and a Windows one.
