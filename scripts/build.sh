#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist .build/Tandem.iconset
if [[ $# == 0 ]]; then
    Android/build-local.sh
    cp Android/app/build/outputs/apk/debug/app-debug.apk dist/Tandem.apk
else
    cp "$1" dist/Tandem.apk
fi
swift build -c release
bin="$(swift build -c release --show-bin-path)"
app="dist/Tandem.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
cp "$bin/Tandem" "$bin/tandemctl" "$app/MacOS/"
version="$(date +%Y.%m.%d.%H%M%S)"
# tandem-node: cross-platform link (Linux/Windows hosts, web app, phone bridge).
(cd node && for a in arm64 amd64; do CGO_ENABLED=0 GOOS=darwin GOARCH=$a go build -trimpath -ldflags="-s -w -X main.version=$version" -o "../.build/tandem-node-$a" .; done)
lipo -create .build/tandem-node-arm64 .build/tandem-node-amd64 -output "$app/MacOS/tandem-node"
mkdir -p dist/tandem-node
for t in linux/arm64 linux/amd64 windows/amd64 windows/arm64 darwin/amd64 darwin/arm64; do
    ext=""; [[ $t == windows/* ]] && ext=".exe"
    (cd node && CGO_ENABLED=0 GOOS=${t%/*} GOARCH=${t#*/} go build -trimpath -ldflags="-s -w -X main.version=$version" -o "../dist/tandem-node/tandem-node-${t%/*}-${t#*/}$ext" .)
done
# Installers other devices download from this Mac ("Add a device").
mkdir -p "$app/Resources/downloads"
cp dist/tandem-node/tandem-node-* "$app/Resources/downloads/"
cp scripts/Info.plist "$app/"
cp dist/Tandem.apk node/web/{pair,phone,laptop,icon-192}.png "$app/Resources/"
cp -R Licenses "$app/Resources/"
swift scripts/icon.swift .build/Tandem.iconset
cp .build/Tandem.iconset/icon_128x128@2x.png "$app/Resources/icon-192.png"
iconutil -c icns .build/Tandem.iconset -o "$app/Resources/Tandem.icns"
# Sign with "Tandem Local Signing" (made once by scripts/make-signing-identity.sh,
# no prompts) so macOS keeps Local Network, firewall and screen permissions
# across updates. Ad-hoc signatures change every build and lose them.
kc="$HOME/Library/Keychains/tandem-signing.keychain-db"
kpw="$HOME/.t3/tandem-signing/keychain-password"
id="-"
if [[ -f "$kc" && -f "$kpw" ]] && security unlock-keychain -p "$(cat "$kpw")" "$kc" 2>/dev/null; then
    id="Tandem Local Signing"
fi
sign() { codesign --force --sign "$id" ${kc:+--keychain "$kc"} "$@"; }
[[ $id == "-" ]] && kc=""
sign --identifier com.srihari.tandemctl "$app/MacOS/tandemctl"
sign --identifier com.srihari.tandem-node "$app/MacOS/tandem-node"
sign --identifier com.srihari.tandem-node dist/tandem-node/tandem-node-darwin-arm64
sign --identifier com.srihari.tandem-node dist/tandem-node/tandem-node-darwin-amd64
cp dist/tandem-node/tandem-node-darwin-* "$app/Resources/downloads/"
sign dist/Tandem.app
codesign --verify --deep --strict dist/Tandem.app
echo "Built $PWD/dist/Tandem.app"
