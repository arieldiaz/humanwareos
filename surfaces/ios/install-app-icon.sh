#!/bin/sh
# Installs the iPhone and Watch app icon from the instance's one icon picture.
# Usage: install-app-icon.sh <instance xcconfig> [icon source PNG]
# The picture is AppIcon-source.png beside the instance's config unless a path
# is given. There is no default picture: a build that ships must not carry one
# nobody chose, so a missing file is an error.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
CONFIG="${1:?usage: install-app-icon.sh <instance xcconfig> [icon source PNG]}"
ICON_SOURCE="${2:-$(dirname "$CONFIG")/AppIcon-source.png}"
if [ ! -f "$ICON_SOURCE" ]; then
  echo "error: no app icon at $ICON_SOURCE; put AppIcon-source.png beside the instance config or pass its path as the second argument" >&2
  exit 1
fi
echo "Icon: $ICON_SOURCE"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# An iOS or watchOS icon is one opaque 1,024-pixel square; passing through JPEG drops the transparency.
ICON="$HERE/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
sips -z 1024 1024 -s format jpeg "$ICON_SOURCE" --out "$WORK/icon.jpg" >/dev/null
sips -s format png "$WORK/icon.jpg" --out "$ICON" >/dev/null
cp "$ICON" "$HERE/../watch/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
