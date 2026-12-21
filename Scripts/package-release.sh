#!/bin/bash
# Build an ad-hoc signed HoldToDictate.app stamped with the given version and zip it into dist/.
# Usage: Scripts/package-release.sh <version>
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?usage: package-release.sh <version>}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "invalid version: $VERSION" >&2; exit 1; }
APP_VERSION="$VERSION" SIGN_IDENTITY="-" Scripts/build-app.sh
rm -rf dist
mkdir -p dist
ZIP="dist/HoldToDictate-$VERSION-macos.zip"
ditto -c -k --keepParent build/HoldToDictate.app "$ZIP"
(cd dist && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256")
echo "Packaged $ZIP"
