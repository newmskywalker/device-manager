#!/bin/zsh
# Builds Device Manager.app into .build/Device Manager.app.  Usage: Scripts/build-app.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
swift build -c "$CONFIG" --product DeviceManager
BIN="$(swift build -c "$CONFIG" --show-bin-path)/DeviceManager"
APP=".build/Device Manager.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/DeviceManager"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [[ ! -f Resources/AppIcon.icns ]]; then
  swift Scripts/make-icon.swift Resources/AppIcon.icns >/dev/null
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# scrcpy's server (Apache-2.0), which streams Android phones; its license goes with it.
cp Resources/scrcpy-server Resources/scrcpy-LICENSE "$APP/Contents/Resources/"
codesign --force --sign - --timestamp=none "$APP"
echo "$APP"
