#!/bin/bash
# Usage: scripts/profile-compare.sh RAW Lightroom-TIFF-directory Redlamp-output-directory
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
products="$root/build/DerivedData/Build/Products/Release"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -O -target arm64-apple-macos26.0 -F "$products" -I "$products/include" \
    -Xlinker -rpath -Xlinker "$products" "$root/scripts/profile-compare.swift" -o "$scratch/compare"
"$scratch/compare" "$@"
