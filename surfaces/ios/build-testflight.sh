#!/bin/sh
# Archives the iOS app, with its Watch app, and uploads it to TestFlight internal testing.
#
# Before the first upload, the instance's Apple team needs the identifiers and
# app record listed under "First upload" in README.md.
#
# Usage: build-testflight.sh <instance xcconfig> [icon source PNG]
# Needs Xcode (selected with xcode-select) and XcodeGen. The App Store Connect
# API key arrives in the environment from the instance secret manager, never on
# the command line or in a file under source control:
#   APP_STORE_CONNECT_KEY_ID, APP_STORE_CONNECT_ISSUER_ID, APP_STORE_CONNECT_KEY_P8 (the .p8 file's text)
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
CONFIG="${1:?usage: build-testflight.sh <instance xcconfig> [icon source PNG]}"
# The instance's icon is AppIcon-source.png beside its config, so every build of
# an instance carries its icon without being told; without one, the framework's.
DEFAULT_ICON="$(dirname "$CONFIG")/AppIcon-source.png"
[ -f "$DEFAULT_ICON" ] || DEFAULT_ICON="$HERE/../macos/HumanwareOS/AppIcon-source.png"
ICON_SOURCE="${2:-$DEFAULT_ICON}"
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
# Nothing is uploaded if the start or the stop could no longer run on a locked iPhone.
"$HERE/check-intent-metadata.py" "$WORK/Humanware.xcarchive/Products/Applications/Humanware.app"
"$HERE/check-health-types.py"
xcodebuild -exportArchive -archivePath "$WORK/Humanware.xcarchive" \
  -exportOptionsPlist Config/ExportOptions.plist -exportPath "$WORK/export" "$@"
echo "Uploaded build $BUILD"
