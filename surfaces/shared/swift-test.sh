#!/bin/sh
# Runs a Swift package's tests: surfaces/shared/swift-test.sh <package directory> [swift test arguments].
# With Xcode selected this is plain `swift test`. The Command Line Tools ship
# Swift Testing outside SwiftPM's search path, and without the path SwiftPM
# runs zero tests and exits 0, so the path is passed explicitly there.
set -eu
cd "${1:?usage: swift-test.sh <package directory> [swift test arguments]}"
shift
clt=/Library/Developer/CommandLineTools
developer_dir=${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}
case "$developer_dir" in
  "$clt"*)
    frameworks=$clt/Library/Developer/Frameworks
    exec swift test \
      -Xswiftc -F -Xswiftc "$frameworks" \
      -Xlinker -rpath -Xlinker "$frameworks" \
      -Xlinker -rpath -Xlinker "$clt/Library/Developer/usr/lib" \
      "$@" ;;
  *) exec swift test "$@" ;;
esac
