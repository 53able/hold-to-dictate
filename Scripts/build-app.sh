#!/bin/bash
# Build build/HoldToDictate.app from the SwiftPM executable and sign it.
# Signing with a stable identity keeps TCC permissions (mic/accessibility/input monitoring)
# across rebuilds. Set SIGN_IDENTITY to override; default is the first "Apple Development" identity,
# falling back to ad-hoc ("-"), which WILL reset permissions on every rebuild.
# Set APP_VERSION (e.g. 1.2.3) to stamp CFBundleShortVersionString/CFBundleVersion in the built app only.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)"
APP="build/HoldToDictate.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/HoldToDictate" "$APP/Contents/MacOS/HoldToDictate"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
if [ -n "${APP_VERSION:-}" ]; then
  [[ "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "invalid APP_VERSION: $APP_VERSION" >&2; exit 1; }
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" -c "Set :CFBundleVersion $APP_VERSION" "$APP/Contents/Info.plist"
fi
# Copy SwiftPM resource bundles (e.g. WhisperKit) if any.
shopt -s nullglob
for b in "$BIN"/*.bundle; do cp -R "$b" "$APP/Contents/Resources/"; done
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)}"
IDENTITY="${IDENTITY:--}"
echo "Signing with: $IDENTITY"
if [ -n "${UPDATE_PUBLIC_KEY:-}" ]; then
  [[ "$UPDATE_PUBLIC_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]] || { echo "Invalid update public key" >&2; exit 1; }
  /usr/libexec/PlistBuddy -c "Add :UpdatePublicKey string $UPDATE_PUBLIC_KEY" "$APP/Contents/Info.plist"
  mkdir -p "$APP/Contents/Helpers"
  swiftc -O -target "$(uname -m)-apple-macosx14.0" \
    Sources/VoiceInputCore/Adapters/UpdateManifest.swift Sources/UpdateHelper/main.swift \
    -o "$APP/Contents/Helpers/HoldToDictateUpdate"
  codesign --force --options runtime --sign "$IDENTITY" "$APP/Contents/Helpers/HoldToDictateUpdate"
fi
codesign --force --options runtime --entitlements Resources/HoldToDictate.entitlements --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "Built $APP"
