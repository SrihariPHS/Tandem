# How Tandem works

```
 phone or any browser                         your computer
 ┌───────────────────┐   Tailscale (WireGuard)  ┌──────────────────────────┐
 │ interface (ui/)   │ ── WebSocket :48800 ───▶ │ host (crates/host)       │
 │  gestures, typing │    setup, terminal,      │  who is it? may they?    │
 │  terminal, files  │    clipboard             │  terminals, files        │
 │                   │ ◀─ WebRTC ────────────▶  │  capture → H.264 → send  │
 │                   │    picture, input        │  input → operating system│
 └───────────────────┘                          └──────────────────────────┘
```

One Rust host runs on macOS, Windows and Linux. `apps/desktop` wraps it with a tray icon and a window with two sides: this computer, and your other devices. Each device you open gets a window of its own, which never holds the settings key. The interface is one small web page, served by the host and bundled in the phone apps.

## Who gets in

Every connection passes the same gate in `server.rs`, in this order:

1. **Address.** Only loopback and Tailscale addresses are bound and accepted.
2. **Name.** Requests for a public hostname are refused, which stops DNS rebinding.
3. **Origin.** Other websites are refused. Only Tandem's own pages may call it.
4. **Device.** The local Tailscale daemon says which device is calling. Nothing the caller claims is used.
5. **Token.** The device must hold a token given at pairing, *and* be the Tailscale device it was given to.
6. **Permission.** Viewing, control, commands, clipboard and files are separate, and checked on every message.

Settings can be changed only from the computer itself, with a key readable only by its user.

Pairing needs either a yes at the computer (offered only to devices on the same Tailscale account) or a code shown on its screen. A code works once, lasts five minutes and survives five wrong tries. Tokens are stored as hashes.

Removing a device, switching connections off, or changing a permission applies to sessions already open.

**What this does not protect against.** Someone who can already run programs as you on the computer. Someone holding your unlocked, paired phone. Tailscale's own control of your network. Commands and control are as powerful as sitting at the keyboard, and the setup says so.

## Why it is quick

- On a Mac the captured frame goes from the GPU to the hardware encoder without a copy.
- The host sends only as much detail as the viewer's screen can show at its current zoom.
- Frames are produced when the screen changes. A still screen is refined for one second, then repeated once a second so a lost frame can never leave a stale picture.
- Pointer moves travel on a channel that drops late ones. Clicks and keys never drop.
- When only a small spot is moving (a spinner, a clock) and nobody has touched anything for two seconds, about fifteen pictures a second are sent instead of sixty. A touch or a larger change is shown at full speed at once.
- Hiding the page stops capture and encoding. With nobody watching, no media code is running.

## Getting back

The page reconnects on its own when the phone wakes, changes network, or the computer restarts, and keeps the last picture in view meanwhile. Terminals belong to the computer, so they carry on and replay what was missed. If a connection drops with a key or button held, the host lets go of it.
