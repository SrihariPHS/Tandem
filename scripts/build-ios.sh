#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/dist/TandemViewer.app"
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
PREFIX=com.srihari.tandem


mkdir -p "$DEST"
swiftc -parse-as-library -O \
  -target arm64-apple-ios18.0-simulator -sdk "$SDK" \
  -o "$DEST/TandemViewer" \
  "$ROOT"/Sources/MacStream/{Wire,Decoder}.swift "$ROOT"/iOS/*.swift \
  -framework SwiftUI -framework AVFoundation -framework VideoToolbox \
  -framework CoreMedia -framework Network -framework Security
cat > "$DEST/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>TandemViewer</string>
	<key>CFBundleIdentifier</key>
	<string>$PREFIX.phone</string>
	<key>CFBundleName</key>
	<string>Tandem</string>
	<key>CFBundleDisplayName</key>
	<string>Tandem</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.2</string>
	<key>CFBundleVersion</key>
	<string>2</string>
	<key>MinimumOSVersion</key>
	<string>18.0</string>
	<key>LSRequiresIPhoneOS</key>
	<true/>
	<key>UILaunchScreen</key>
	<dict/>
	<key>UISupportedInterfaceOrientations</key>
	<array>
		<string>UIInterfaceOrientationPortrait</string>
	</array>
	<key>NSLocalNetworkUsageDescription</key>
	<string>Tandem connects to your Mac over your local network or Tailscale.</string>
</dict>
</plist>
PLIST
cp "$ROOT/node/web/laptop.png" "$DEST/laptop.png"
codesign --force -s - "$DEST"
echo "built $DEST"
