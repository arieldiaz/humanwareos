#!/bin/sh
# Build HumanwareOS.app (a menu bar accessory bundle) from the SPM executable.
# The app's visible name is in Info.plist; the file and executable keep the name
# HumanwareOS, because Sparkle installs an update over the installed copy's path.
# Output: surfaces/macos/HumanwareOS/HumanwareOS.app
#
# Usage: build-app.sh [debug|release] [icon source PNG]
# The icon source is the instance's one square picture; macos-icon.swift shapes
# it for the Mac here. A debug build without one uses this directory's default
# picture; a release build without one is refused.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
CONFIG="${1:-release}"
ICON_SOURCE="${2:-}"
if [ -z "$ICON_SOURCE" ]; then
    if [ "$CONFIG" = release ]; then
        echo "error: a release build needs the instance's icon: build-app.sh release <icon source PNG>" >&2
        exit 1
    fi
    ICON_SOURCE="$HERE/AppIcon-source.png"
fi
if [ ! -f "$ICON_SOURCE" ]; then
    echo "error: no app icon at $ICON_SOURCE" >&2
    exit 1
fi
echo "Icon: $ICON_SOURCE"

swift build -c "$CONFIG" --package-path "$HERE"
BIN="$(swift build -c "$CONFIG" --package-path "$HERE" --show-bin-path)/HumanwareOS"

APP="$HERE/HumanwareOS.app"
ENTITLEMENTS="$HERE/HumanwareOS.entitlements"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/HumanwareOS"
cp -R "$HERE/.build/$CONFIG/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
# SwiftPM's artifact cache may carry owner-only executable modes. Normalize
# readable/executable bits before signing so Sparkle can validate archives and
# generate compact delta updates between releases.
chmod -R a+rX "$APP/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/HumanwareOS"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
ICONWORK="$(mktemp -d)"
trap 'rm -rf "$ICONWORK"' EXIT
swift "$HERE/macos-icon.swift" "$ICON_SOURCE" "$ICONWORK/shaped.png"
ICONSET="$ICONWORK/AppIcon.iconset"
mkdir "$ICONSET"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$ICONWORK/shaped.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size * 2))" "$((size * 2))" "$ICONWORK/shaped.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# The mini runs with a restrictive umask. Normalize the completed bundle to
# standard distributable modes before signing: readable files, searchable
# directories, and executable bits retained where already present.
chmod -R a+rX "$APP"

# Release builds use the Developer ID identity supplied by the release helper.
# Local builds retain the ad-hoc fallback so contributors do not need a release
# certificate. The nested Sparkle framework is signed with the same identity
# before the outer app bundle.
SIGN_IDENTITY="${HUMANWAREOS_CODESIGN_IDENTITY:--}"
if [ "$SIGN_IDENTITY" = "-" ]; then
    codesign --force --deep --sign - --entitlements "$ENTITLEMENTS" "$APP"
else
    codesign --force --deep --timestamp --options runtime --sign "$SIGN_IDENTITY" --entitlements "$ENTITLEMENTS" "$APP"
    codesign --verify --deep --strict --verbose=2 "$APP"
fi

# codesign creates CodeResources with the process umask, and ditto preserves
# symlink modes. Normalize once more after signing; modes are not part of the
# code signature, while Sparkle requires conventional 0644/0755 archive modes.
chmod -R a+rX "$APP"
find "$APP" -type l -exec chmod -h 755 {} +
codesign --verify --deep --strict --verbose=2 "$APP"

echo "Built $APP"
