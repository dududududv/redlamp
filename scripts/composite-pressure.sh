#!/bin/bash
# Run from the checkout with the local app frameworks already built.
set -euo pipefail
ulimit -c 0
if [[ $# -ne 2 || ! -f "$1" || ! -f "$2" ]]; then
    echo "Usage: $0 A7M5-landscape.ARW A7CR-landscape.ARW" >&2
    exit 2
fi
products="${REDLAMP_PRODUCTS:-$PWD/build/DerivedData-test/Build/Products/Debug}"
mkdir -p build/b067
xcrun swiftc -O -parse-as-library -F "$products" \
    -I vendor/build/LibRaw.xcframework/macos-arm64/Headers \
    -I vendor/build/libjxl.xcframework/macos-arm64/Headers \
    -Xlinker -rpath -Xlinker "$products" scripts/composite-pressure.swift -o build/b067/pressure
DYLD_FRAMEWORK_PATH="$products" /usr/bin/time -l build/b067/pressure --isolated "$1" "$2" "$1" "$2"
