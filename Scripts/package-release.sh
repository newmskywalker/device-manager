#!/bin/zsh
# Builds a universal (Apple silicon and Intel) Device Manager.app and dmctl, and zips each for a GitHub release.
# Usage: Scripts/package-release.sh <version>      e.g. Scripts/package-release.sh 0.2.0
# Output: .build/release-artifacts/Device-Manager.zip and dmctl.zip (the version goes in the release tag)
#
# Signing and notarization, both optional:
#   SIGN_IDENTITY   a "Developer ID Application: …" identity in your keychain. Without it the build is signed ad hoc,
#                   and macOS asks before its first launch.
#   NOTARY_PROFILE  a notarytool keychain profile (xcrun notarytool store-credentials). With it, both zips go to
#                   Apple's notary service, and the app gets its ticket stapled.
# Everything is signed with the hardened runtime, which notarization requires.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?usage: Scripts/package-release.sh <version>}"
ARCHS=(--arch arm64 --arch x86_64)
IDENTITY="${SIGN_IDENTITY:--}"
if [[ "$IDENTITY" == "-" ]]; then
  SIGN=(codesign --force --sign - --options runtime --timestamp=none)
else
  SIGN=(codesign --force --sign "$IDENTITY" --options runtime --timestamp)
fi
if [[ -n "${NOTARY_PROFILE:-}" && "$IDENTITY" == "-" ]]; then
  echo "NOTARY_PROFILE needs SIGN_IDENTITY: Apple only notarizes Developer ID signatures." >&2
  exit 1
fi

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
"${SIGN[@]}" "$APP"
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$OUT/Device-Manager.zip"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  xcrun notarytool submit "$OUT/Device-Manager.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  # Staple the ticket so the app opens without a network check, then zip it again with the ticket inside.
  xcrun stapler staple "$APP"
  rm "$OUT/Device-Manager.zip"
  ditto -c -k --norsrc --noextattr --keepParent "$APP" "$OUT/Device-Manager.zip"
  spctl --assess --type execute --verbose "$APP"
fi

# dmctl looks for scrcpy's server next to itself.
CLI="$OUT/dmctl-files"
rm -rf "$CLI" && mkdir -p "$CLI"
cp "$BIN/dmctl" Resources/scrcpy-server Resources/scrcpy-LICENSE LICENSE "$CLI/"
# The server is a jar for the phone, not Mac code, so only dmctl itself is signed.
"${SIGN[@]}" "$CLI/dmctl"
ditto -c -k --norsrc --noextattr "$CLI" "$OUT/dmctl.zip"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  # A bare executable can't hold a stapled ticket; Gatekeeper looks it up online instead.
  xcrun notarytool submit "$OUT/dmctl.zip" --keychain-profile "$NOTARY_PROFILE" --wait
fi

lipo -archs "$APP/Contents/MacOS/DeviceManager"
ls -lh "$OUT"/*.zip
