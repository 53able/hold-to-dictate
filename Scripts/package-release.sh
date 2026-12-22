#!/bin/bash
# Build an ad-hoc signed HoldToDictate.app stamped with the given version and package it as a DMG into dist/.
# Usage: Scripts/package-release.sh <version>
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?usage: package-release.sh <version>}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "invalid version: $VERSION" >&2; exit 1; }
APP_VERSION="$VERSION" SIGN_IDENTITY="-" Scripts/build-app.sh
rm -rf dist
mkdir -p dist
DMG="dist/HoldToDictate-$VERSION-macos.dmg"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
# ditto keeps the code signature and extended attributes intact; the symlink lets users drag the app into /Applications.
ditto build/HoldToDictate.app "$STAGE/HoldToDictate.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "HoldToDictate" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
(cd dist && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "Packaged $DMG"
