#!/bin/bash
# B030. Local Release frameworks, a backlit portrait and an overlapping pair.
set -euo pipefail
umask 077
ulimit -c 0
if [[ $# != 2 ]]; then
    echo "Usage: $0 BACKLIT.RW2 PAIR.jpg" >&2
    exit 2
fi
mkdir -p build/b030
root=$(mktemp -d "$PWD/build/b030/run-XXXXXXXX")
# Never leave portrait sidecars or links to the originals in the checkout.
trap 'rm -rf -- "$root"' EXIT
products="$PWD/build/DerivedData/Build/Products/Release"
xcrun swiftc -parse-as-library -O -target arm64-apple-macos26.0 \
    -F "$products" -I "$products/include" -I vendor/build/libraw.xcframework/macos-arm64/Headers \
    -I vendor/build/libjxl.xcframework/macos-arm64/Headers -Xlinker -rpath -Xlinker "$products" \
    scripts/portrait-edges.swift -o "$root/check"
ln -s "$(realpath "$1")" "$root/single.RW2"
ln -s "$(realpath "$2")" "$root/pair.jpg"
export REDLAMP_EDGE_MATTE=closed-form REDLAMP_SUBJECT_SAM=0
cd "$root"
shasum -a 256 single.RW2 pair.jpg >inputs.sha256
/usr/bin/sandbox-exec -D "PHOTOS=$HOME/Pictures" -D "SINGLE=$(realpath single.RW2)" -D "PAIR=$(realpath pair.jpg)" \
    -p '(version 1)(allow default)(deny network*)(deny file-write* (subpath (param "PHOTOS")) (literal (param "SINGLE")) (literal (param "PAIR")))' \
    ./check single.RW2 pair.jpg
shasum -c inputs.sha256
