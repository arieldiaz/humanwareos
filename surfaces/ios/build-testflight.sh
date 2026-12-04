#!/bin/sh
# Archives the iOS app, with its Watch app, and uploads it to TestFlight internal testing.
#
# NEVER RUN: it needs the App Store Connect app record and API key, which do not
# exist yet. The project it archives is built by build-simulator.sh; the
# authentication and export options below are not yet proven. Correct them on the
# first real upload and remove this notice.
#
# Usage: build-testflight.sh <instance xcconfig> [icon source PNG]
# Needs Xcode (selected with xcode-select) and XcodeGen. The App Store Connect
# API key arrives in the environment from the instance secret manager, never on
# the command line or in a file under source control:
#   APP_STORE_CONNECT_KEY_ID, APP_STORE_CONNECT_ISSUER_ID, APP_STORE_CONNECT_KEY_P8 (the .p8 file's text)
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
CONFIG="${1:?usage: build-testflight.sh <instance xcconfig> [icon source PNG]}"
ICON_SOURCE="${2:-$HERE/../macos/HumanwareOS/AppIcon-source.png}"
: "${APP_STORE_CONNECT_KEY_ID:?missing}" "${APP_STORE_CONNECT_ISSUER_ID:?missing}" "${APP_STORE_CONNECT_KEY_P8:?missing}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
umask 077
printf '%s\n' "$APP_STORE_CONNECT_KEY_P8" > "$WORK/AuthKey.p8"

cp "$CONFIG" "$HERE/Config/Instance.xcconfig"
# An iOS or watchOS icon is one opaque 1,024-pixel square; passing through JPEG drops the transparency.
ICON="$HERE/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
sips -z 1024 1024 -s format jpeg "$ICON_SOURCE" --out "$WORK/icon.jpg" >/dev/null
sips -s format png "$WORK/icon.jpg" --out "$ICON" >/dev/null
cp "$ICON" "$HERE/../watch/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png"

cd "$HERE"
xcodegen generate --spec project.yml
# TestFlight needs a build number higher than the last; the UTC minute always is.
BUILD="$(date -u +%Y%m%d%H%M)"
set -- -allowProvisioningUpdates -authenticationKeyPath "$WORK/AuthKey.p8" \
  -authenticationKeyID "$APP_STORE_CONNECT_KEY_ID" -authenticationKeyIssuerID "$APP_STORE_CONNECT_ISSUER_ID"
xcodebuild archive -project Humanware.xcodeproj -scheme Humanware -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$WORK/Humanware.xcarchive" \
  CURRENT_PROJECT_VERSION="$BUILD" "$@"
xcodebuild -exportArchive -archivePath "$WORK/Humanware.xcarchive" \
  -exportOptionsPlist Config/ExportOptions.plist -exportPath "$WORK/export" "$@"
echo "Uploaded build $BUILD"
