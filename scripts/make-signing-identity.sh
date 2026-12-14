#!/bin/bash
# One-time: a stable, self-signed code-signing identity for Tandem builds.
# Everything happens from the command line with no prompts: the keychain's
# password is generated and kept in ~/.t3/tandem-signing (mode 600).
set -euo pipefail
NAME="Tandem Local Signing"
KC="$HOME/Library/Keychains/tandem-signing.keychain-db"
DIR="$HOME/.t3/tandem-signing"; PWF="$DIR/keychain-password"
mkdir -p "$DIR"; chmod 700 "$DIR"
[[ -f "$PWF" ]] || { openssl rand -hex 24 > "$PWF"; chmod 600 "$PWF"; }
KPW="$(cat "$PWF")"
[[ -f "$KC" ]] || security create-keychain -p "$KPW" "$KC"
security set-keychain-settings "$KC"
security unlock-keychain -p "$KPW" "$KC"
if ! security find-certificate -c "$NAME" "$KC" >/dev/null 2>&1; then
  W="$(mktemp -d)"; P="$(openssl rand -hex 12)"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$W/k.pem" -out "$W/c.pem" -days 3650 -subj "/CN=$NAME" \
    -addext "extendedKeyUsage=critical,codeSigning" -addext "keyUsage=critical,digitalSignature" 2>/dev/null
  openssl pkcs12 -export -legacy -inkey "$W/k.pem" -in "$W/c.pem" -out "$W/c.p12" -passout "pass:$P" -name "$NAME" 2>/dev/null
  security import "$W/c.p12" -k "$KC" -P "$P" -T /usr/bin/codesign >/dev/null
  rm -rf "$W"
fi
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KPW" "$KC" >/dev/null
# shellcheck disable=SC2046
security list-keychains -d user -s $(security list-keychains -d user | tr -d ' "') "$KC"
echo "Ready: builds sign as $NAME."
