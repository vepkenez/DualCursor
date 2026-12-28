#!/bin/bash
# Builds DualCursor.app and installs it to /Applications, replacing any copy there (the same
# place Homebrew and the DMG install to, so there is only ever one copy for macOS to grant).
# Signs with the self-signed "DualCursor Local Signing" certificate if this Mac's keychain has
# it, so macOS recognizes rebuilds as the same app and keeps the two permissions. Without it,
# signing is ad-hoc and each rebuild counts as a new app: remove and re-add DualCursor under
# Privacy & Security → Input Monitoring and → Accessibility.
set -euo pipefail
cd "$(dirname "$0")"

APP=build/DualCursor.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -o "$APP/Contents/MacOS/DualCursor" Sources/main.swift \
    -framework Cocoa -framework IOKit -framework ServiceManagement
cp Info.plist "$APP/Contents/Info.plist"
IDENTITY=$(security find-identity -p codesigning | awk '/"DualCursor Local Signing"/ { print $2; exit }')
codesign --force --sign "${IDENTITY:--}" --identifier local.dualcursor "$APP"
[ -n "$IDENTITY" ] || echo "Signed ad-hoc: re-grant both permissions after this build"

pkill -x DualCursor 2>/dev/null || true
rm -rf ~/Applications/DualCursor.app   # older builds installed here
rm -rf /Applications/DualCursor.app
cp -R "$APP" /Applications/
echo "Installed /Applications/DualCursor.app"
