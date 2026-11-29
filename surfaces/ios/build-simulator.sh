#!/bin/sh
# Generates the project and builds the app, widgets and share extension for the
# iPhone simulator, then optionally installs and launches it.
#
# Usage: build-simulator.sh <instance xcconfig> [simulator name or UDID]
# Without a simulator argument it only builds. The build is ad-hoc signed
# because an unsigned build carries no entitlements, so the App Group is
# missing and the app shows "not configured".
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
CONFIG="${1:?usage: build-simulator.sh <instance xcconfig> [simulator name or UDID]}"
SIM="${2:-}"
DERIVED="${HW_DERIVED_DATA:-$HERE/.build/derived}"

cp "$CONFIG" "$HERE/Config/Instance.xcconfig"
cd "$HERE"
xcodegen generate --spec project.yml
xcodebuild -project Humanware.xcodeproj -scheme Humanware -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED" \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES DEVELOPMENT_TEAM= build

if [ -n "$SIM" ]; then
  APP="$DERIVED/Build/Products/Debug-iphonesimulator/Humanware.app"
  BUNDLE="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Info.plist")"
  xcrun simctl boot "$SIM" 2>/dev/null || true
  xcrun simctl bootstatus "$SIM" -b >/dev/null
  xcrun simctl install "$SIM" "$APP"
  xcrun simctl launch "$SIM" "$BUNDLE"
fi
