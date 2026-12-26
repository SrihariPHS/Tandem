# Tandem

See and use your own computers and Android phones from any of your devices, over [Tailscale](https://tailscale.com).

- **Your screen, live.** Tap to click, drag to move around, pinch to zoom, hold to pick something up.
- **Your terminal, still running.** Commands continue when you lock the phone or lose signal.
- **Your rules.** Each device is allowed once, at the computer, and can be limited or removed at any moment. The computer always shows when someone is looking.

[Download the latest release](https://github.com/SrihariPHS/Tandem/releases/latest) · [Testing and platform limits](docs/STATUS.md)

To update, choose **This computer → Check for updates** or scroll to the bottom of the Android device list. On Android, **Automatic updates** lets you opt into checks on idle, unmetered devices. Android may ask you to approve an installation. Open the release, finish your sessions and install the download for your device. Keep your existing data folder. If Android reports a signing conflict, keep the installed app and use an update from the same signer. Uninstalling erases local pairings.

## Set it up

1. Install Tailscale on the computer and the phone, and sign in to both with the same account.
2. Open Tandem on the computer and follow the steps it shows.
3. Choose **Add a device** and point the phone's camera at the square code.

Your own device appears first under **Your devices**. Choose **Settings** on a desktop or **Sharing** on Android to manage access.

Devices you add are linked: each can use the others without asking again, and every list shows which are online or offline. Unlink one on any computer and it is unlinked from all of them. Only devices signed in to your own Tailscale account can be linked.

The phone needs no app: the code opens Tandem in the browser. Add it to the home screen to keep it handy.

It works the other way too. In Tandem on a Mac or Windows PC, choose **Other devices** to see and use your other computers and Android phones, each in its own window. An Android phone needs the app: open it and choose **This phone**. On Linux, **Other devices** opens in the browser.

On a server without a desktop, `tandem run` shares the terminal, and `tandem pair --commands` shows a code to scan.

## What works where

| | Be seen and controlled | View and control others |
|---|---|---|
| macOS 13+ | Yes | App or browser |
| Windows 10+ | Yes | App or browser |
| Linux with X11 | Yes | Browser |
| Linux with Wayland | The desktop asks each time you connect. Mouse and keyboard work on sway-style desktops. GNOME and KDE Plasma can only be viewed | Browser |
| Android 10+ | With the app. Android asks each time you start sharing, and newer versions stop when the phone locks. No terminal or files | Browser or app |
| iPhone, iPad | Apple lets no app control these | Safari or app |

## Privacy

Tandem listens only on this computer and its Tailscale address, never on your Wi‑Fi or the internet. Tailscale encrypts and identifies every connection, and the picture is encrypted again by WebRTC. There is no Tandem account or server. [How it works](docs/DESIGN.md).

## Build

You need Rust, Node 22 or later, and on Linux clang 21 with the libraries listed in [the check workflow](.github/workflows/check.yml).

```sh
cd ui && npm ci && npm run build && cd ..
cargo run --release -- run                               # without a window
cd apps/desktop && npx @tauri-apps/cli@2 build            # the app and its installer
```

The phone apps are in `apps/ios` (Xcode) and `apps/android` (Gradle).

## Check

```sh
cargo test                                               # rules and boundaries
cd ui && npm test                                        # gestures and typing
cargo build --release --features test-screen && mkdir -p target/test-screen && cp target/release/tandem target/test-screen/
cd e2e && npm ci
TANDEM_BIN=$PWD/../target/test-screen/tandem ./run.sh           # pairing, denial, recovery
TANDEM_BIN=$PWD/../target/test-screen/tandem node bench.mjs     # speed and cost
```

Coming from the earlier Tandem? See [docs/MIGRATION.md](docs/MIGRATION.md).
