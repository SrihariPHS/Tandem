# Tandem

Mirror an Android phone on a Mac, view a shared Mac from a phone, or open your computers and connected phones in a browser.

## Connect

- **Android to Mac** — Connect a data cable, enable USB debugging in Android Developer options, and approve the computer. Select the phone and choose **Start mirroring**. USB mirroring works without the companion APK. For wireless pairing, choose **Connect over Wi-Fi**.
- **Mac to phone** — Choose **Share this Mac** and approve screen recording. Leave input disabled for viewing only. In the Android app, choose **View a Mac**.
- **Browser** — Run Tandem or tandem-node and open [All devices](http://localhost:48480). Use the household key from `tandem-node key` to sign in. Use **Add a device** to join another computer. If both computers already use the same key but discovery misses one, choose **Connect by address** and enter its private LAN or Tailscale IP. The default web port is 48480.

Use trusted networks only. The web bridge uses HTTP and WebSockets, and native screen streams do not provide end-to-end encryption. Do not expose these ports to the public internet. Keep pairing links, QR codes, keys and generated install commands private. The browser retains recent device names and screen previews locally. Use a private browser profile on shared computers.

## Build

The Mac app targets macOS 15 or later. Use a recent Xcode with Swift, Go, Android SDK 35, Gradle 8.10.2 and JDK 21. Install adb and scrcpy for Android mirroring. The Android build script accepts ANDROID_HOME, JAVA_HOME, GRADLE and GRADLE_USER_HOME for toolchains installed outside Android/.toolchain.

```sh
bash scripts/build.sh
bash scripts/build-ios.sh
```

The first command packages the Mac app, debug Android APK and device helpers in dist. The second builds the iOS simulator viewer. The default Mac signature is local or ad hoc. These are development builds.

## Verify

```sh
swift test
(cd node && go test -race ./...)
bash scripts/test-video.sh
```

The video fixture uses Python 3, ffmpeg and ffprobe to check local decoding, input and recording. Physical Android and live Mac tests are opt-in. See Tests/PhoneStreamTests/USBTests.swift and Tests/MacStreamTests/MacStreamTests.swift for their environment variables.

Third-party notices are in Licenses.

## Use a phone already paired with PocketDeck

Build the Air client with `swift build --product tandemctl`. Run `scripts/pocketdeck status` to check the mini or `scripts/pocketdeck mcp` for agent tools. Set `TANDEM_POCKETDECK_SSH` to another trusted SSH alias or tailnet IP if needed. The relay Mac needs verified SSH access, Python 3 at /usr/bin/python3 and its existing ~/.local/bin/motomirrorctl. The pairing stays on that Mac. USB commands, screenshot files and batch action files remain local.

If the relay reports no connected phone, open Tailscale and PocketDeck on the phone and connect. A wake error containing `UNREGISTERED` means the saved push registration is invalid. Reconnecting lets the phone send a fresh registration if available. Check the model with `scripts/pocketdeck status` before using `scripts/pocketdeck ping`.

The separate Tandem Android app needs its own pairing. Connect keeps the foreground service retrying until Disconnect, including on builds without Firebase. This may use more standby power. Reboot reconnect is opt-in. Android still controls accessibility, screen capture and unlock consent.

Run `tandemctl companion revoke-phone` on the Mac hosting the updated Tandem relay to disconnect the phone and invalidate all copies of its scoped credential and any outstanding pairing code. Restart the relay for a fresh code. This command does not manage legacy PocketDeck or revoke SSH access.

## Computer access and standby

The node runs in the signed-in user session. Use `tandem-node install` for a login service on macOS, Linux (systemd user session), or Windows (current user startup). The Linux and Windows screen encoder starts for a viewer. Capture and control require a supported graphical desktop and the normal OS permissions. Sleep and logout can make the computer unreachable.

On a Mac, **Connection → Computer Access** controls the computer node. The phone companion and independently running Mac screen hosts have separate controls. Turning off the node does not revoke a key or stop those other services. A Mac with a login agent can keep the node running after the app quits. Without one, the node runs with the app.

The node listens for discovery queries and announces once at startup. Open the device list to request fresh announcements. USB enumeration and Mac screen checks run on request, with short shared caches. A visible dashboard or a remote client polling the device list will generate work. Older broadcast-only clients can lose passive peers after their discovery timeout. Save a verified peer by name for routed networks.

### Agent commands

Run these as the signed-in user. Status and device queries use the default local node port 48480. Output is JSON on success. Errors go to stderr with a nonzero exit status.

| Command | Purpose |
| --- | --- |
| `tandem-node status` | Show this computer's screen availability and connected USB devices. |
| `tandem-node devices` | Refresh local, discovered and saved devices. Inspect each device's status before choosing a target. |
| `tandem-node check NAME` | Resolve a private DNS or Tailscale name and verify the peer's household key without adding it. |
| `tandem-node link NAME` | Verify and save the current private IP on this computer. Repeat if the IP changes. |

Discovery is a hint. A successful check establishes shared-key membership, not screen permission. Use Tailscale for remote sessions. The legacy screen protocol does not provide its own transport encryption. Keep household keys, installer links and phone credentials out of logs.

## Automatic Mac sharing and SSH

In **Share → Trusted Macs**, link the other Mac on each side using the Tailscale list. Both machines need the updated Mac app, Computer Access and the same household key. On the host, select allowed Macs, choose whether to allow input, and enable **Keep this Mac available**. Choose **Settings → Open at login** for automatic startup. Approve Screen Recording on the host and Accessibility only if control is wanted. A signed-out or sleeping computer cannot host a session. In **Access**, choose **Screen** next to the linked Mac to connect.

The Mac records approvals by node ID and Tailscale IPv4 address. The native host checks the source address and a credential derived from the household key for the ordered pair. This depends on Tailscale for device identity. Removing a grant restarts the native listener, dropping any current viewer. Standby requests macOS notification permission for connect and disconnect events. Turning off Computer Access pauses standby. Stop All Sessions disables it. Legacy MiniCast, one-time sharing and SSH are separate services.

Use **Share → Open Remote Login settings** to manage the Mac's SSH server and permitted users. Agents can use existing SSH aliases and SFTP directly. Never store passwords or private SSH keys in Tandem. Linux and Windows use the system's OpenSSH service.

## Restrict the cross-platform node

The node keeps existing household access until the local user opts in. Run `tandem-node access` to inspect its policy. Use `tandem-node link NAME` first to verify a peer and obtain its nodeID. Then `tandem-node access allow NODE_ID` enables restricted mode and permits that Tailscale IPv4 address. Add every computer that needs inbound access. This can exclude the phone from the web dashboard. It does not affect the phone companion.

Use `tandem-node access revoke NODE_ID` to remove a grant, `tandem-node access restrict` to enforce the saved list, and `tandem-node access household` to return to the broader household policy. Active remote node sockets recheck grants every second. Loopback remains accessible. This controls the source computer connecting directly to the node. A trusted computer can relay access. It does not revoke another service's credentials. Recheck grants if a Tailscale IP changes or is reassigned.

For agents, `tandem-node ssh status` checks for an SSH greeting on local port 22. It does not verify outside reachability or account access. Run `tandem-node ssh setup` only when you intend to enable SSH on the local machine. On macOS it opens Sharing settings. On Linux with systemd or Windows it starts an installed OpenSSH server and enables automatic startup using the operating system's administrator permissions. It does not install keys or change firewall rules.
