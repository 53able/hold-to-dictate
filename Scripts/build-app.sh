#!/bin/bash
# Build build/VoiceInput.app from the SwiftPM executable and sign it.
# Signing with a stable identity keeps TCC permissions (mic/accessibility/input monitoring)
# across rebuilds. Set SIGN_IDENTITY to override; default is the first "Apple Development" identity,
# falling back to ad-hoc ("-"), which WILL reset permissions on every rebuild.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)"
APP="build/VoiceInput.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/VoiceInput" "$APP/Contents/MacOS/VoiceInput"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Copy SwiftPM resource bundles (e.g. WhisperKit) if any.
shopt -s nullglob
for b in "$BIN"/*.bundle; do cp -R "$b" "$APP/Contents/Resources/"; done
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)}"
IDENTITY="${IDENTITY:--}"
echo "Signing with: $IDENTITY"
codesign --force --deep --options runtime --entitlements Resources/VoiceInput.entitlements --sign "$IDENTITY" "$APP"
codesign --verify --verbose=2 "$APP"
echo "Built $APP"
