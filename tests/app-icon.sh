#!/bin/bash
# The app icon is one picture per instance: a build that ships fails without it,
# and the Mac shape is derived from the square.
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
MAC="$ROOT/surfaces/macos/HumanwareOS"
IOS="$ROOT/surfaces/ios"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

expect_failure() {
  local message=$1
  shift
  if "$@" >"$TMP/out" 2>&1; then
    echo "Expected failure: $*" >&2
    exit 1
  fi
  grep -Fq "$message" "$TMP/out" || { echo "Expected '$message' from: $*" >&2; cat "$TMP/out" >&2; exit 1; }
}

touch "$TMP/Instance.xcconfig"
expect_failure "no app icon at $TMP/AppIcon-source.png" "$IOS/install-app-icon.sh" "$TMP/Instance.xcconfig"
expect_failure "no app icon at $TMP/AppIcon-source.png" "$IOS/build-testflight.sh" "$TMP/Instance.xcconfig"
expect_failure "release build needs the instance's icon" "$MAC/build-app.sh" release
expect_failure "no app icon at $TMP/none.png" "$MAC/build-app.sh" release "$TMP/none.png"
expect_failure "no app icon at $TMP/none.png" "$MAC/release-update.sh" 1.0.0 1 "$TMP/none.png"

# The Mac shape: an 824-pixel rounded square centered on a transparent 1,024-pixel canvas.
# JPEG drops the default picture's transparency, leaving the opaque square an instance supplies.
sips -s format jpeg "$MAC/AppIcon-source.png" --out "$TMP/square.jpg" >/dev/null
sips -s format png "$TMP/square.jpg" --out "$TMP/square.png" >/dev/null
swift "$MAC/macos-icon.swift" "$TMP/square.png" "$TMP/mac.png"
cat > "$TMP/alpha.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL, nil)!, 0, nil)!
var pixels = [UInt8](repeating: 0, count: 1024 * 1024 * 4)
let context = CGContext(data: &pixels, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 4096, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
context.draw(image, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[(y * 1024 + x) * 4 + 3] }
func check(_ holds: Bool, _ what: String) { if !holds { print("Mac icon: \(what) failed"); exit(1) } }
check(image.width == 1024 && image.height == 1024, "1,024-pixel canvas")
check(alpha(0, 0) == 0 && alpha(110, 110) == 0 && alpha(1023, 1023) == 0, "transparent corners")
check(alpha(512, 101) == 255 && alpha(101, 512) == 255 && alpha(922, 512) == 255, "body reaching its 824-pixel edges")
check(alpha(512, 90) == 0 && alpha(90, 512) == 0, "nothing outside the body")
SWIFT
swift "$TMP/alpha.swift" "$TMP/mac.png"
