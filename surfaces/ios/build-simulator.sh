#!/bin/sh
# Generates the project and builds the app, widgets and share extension for the
# iPhone simulator, with the Watch app and complication embedded (built for the
# watchOS simulator SDK), then optionally installs and launches the iPhone app.
# There is no -sdk flag: it would force the iOS SDK onto the Watch targets, and
# the destination already selects each target's simulator SDK.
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
xcodebuild -project Humanware.xcodeproj -scheme Humanware \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED" \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES DEVELOPMENT_TEAM= build
APP="$DERIVED/Build/Products/Debug-iphonesimulator/Humanware.app"
# The start and the stop must still be able to run on a locked iPhone.
"$HERE/check-intent-metadata.py" "$APP"
# Every HealthKit identifier this SDK defines is read or excluded by name.
"$HERE/check-health-types.py"

if [ -n "$SIM" ]; then
  BUNDLE="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Info.plist")"
  xcrun simctl boot "$SIM" 2>/dev/null || true
  xcrun simctl bootstatus "$SIM" -b >/dev/null
  xcrun simctl install "$SIM" "$APP"
  xcrun simctl launch "$SIM" "$BUNDLE"
fi
