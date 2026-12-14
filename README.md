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
