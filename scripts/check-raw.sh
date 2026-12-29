#!/bin/bash
# Local-only P0 checks against the same Release products as the application.
set -euo pipefail
umask 077
ulimit -c 0
root=$(cd "$(dirname "$0")/.." && pwd)
p="$root/build/DerivedData/Build/Products/Release"
if [[ $# -lt 2 ]]; then
    echo "Usage: bash scripts/check-raw.sh (--adjustments | --modes | --limits NEW_DIRECTORY) RAW [RAW ...]" >&2
    exit 2
fi
work=$(mktemp -d "$root/build/check-raw.XXXXXX")
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
xcrun swiftc -O -target arm64-apple-macos26.0 -F "$p" -I "$p/include" \
    -I "$root/vendor/build/LibRaw.xcframework/macos-arm64/Headers" \
    -I "$root/vendor/build/libjxl.xcframework/macos-arm64/Headers" \
    -Xlinker -rpath -Xlinker "$p" "$root/scripts/camera-regression.swift" -o "$work/check"
"$work/check" "$@"
