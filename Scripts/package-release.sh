#!/bin/zsh
# Builds a universal (Apple silicon and Intel) Device Manager.app and dmctl, and zips each for a GitHub release.
# Usage: Scripts/package-release.sh <version>      e.g. Scripts/package-release.sh 0.1.0
# Output: .build/release-artifacts/Device-Manager.zip and dmctl.zip (the version goes in the release tag)
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?usage: Scripts/package-release.sh <version>}"
ARCHS=(--arch arm64 --arch x86_64)

swift build -c release $ARCHS --product DeviceManager
swift build -c release $ARCHS --product dmctl
BIN="$(swift build -c release $ARCHS --show-bin-path)"

OUT=.build/release-artifacts
rm -rf "$OUT"
APP="$OUT/Device Manager.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/DeviceManager" "$APP/Contents/MacOS/DeviceManager"
cp Resources/Info.plist "$APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
if [[ ! -f Resources/AppIcon.icns ]]; then
  swift Scripts/make-icon.swift Resources/AppIcon.icns >/dev/null
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# scrcpy's server (Apache-2.0), which streams Android phones; its license goes with it.
cp Resources/scrcpy-server Resources/scrcpy-LICENSE LICENSE "$APP/Contents/Resources/"
# Ad hoc signature: the build isn't notarized, so macOS asks before the first launch (see the README).
codesign --force --sign - --timestamp=none "$APP"
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$OUT/Device-Manager.zip"

# dmctl looks for scrcpy's server next to itself.
CLI="$OUT/dmctl-files"
rm -rf "$CLI" && mkdir -p "$CLI"
cp "$BIN/dmctl" Resources/scrcpy-server Resources/scrcpy-LICENSE LICENSE "$CLI/"
codesign --force --sign - --timestamp=none "$CLI/dmctl"
ditto -c -k --norsrc --noextattr "$CLI" "$OUT/dmctl.zip"

lipo -archs "$APP/Contents/MacOS/DeviceManager"
ls -lh "$OUT"/*.zip
