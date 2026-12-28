#!/bin/bash
set -euo pipefail
umask 077
ulimit -c 0
[[ $# -gt 0 ]] || { echo 'Usage: scripts/noise-viewport.sh INPUT.ARW ...'; exit 2; }
mkdir -p build/b089
root=$(mktemp -d "$PWD/build/b089/viewport-XXXXXXXX")
trap 'rm -rf -- "$root"' EXIT
products="$PWD/build/DerivedData/Build/Products/Release"
xcrun swiftc -parse-as-library -O -target arm64-apple-macos26.0 \
    -F "$products" -I "$products/include" -I vendor/build/libjxl.xcframework/macos-arm64/Headers -Xlinker -rpath -Xlinker "$products" \
    scripts/noise-viewport.swift -o "$root/check"
shasum -a 256 "$@" >"$root/before"
for input in "$@"; do
    item=$(mktemp -d "$root/photo-XXXXXXXX")
    cp -c "$input" "$item/image.ARW" || cp "$input" "$item/image.ARW"
    cp -c "$item/image.ARW" "$item/next.ARW"
    CFFIXED_USER_HOME="$item" /usr/bin/sandbox-exec -D "PHOTOS=$HOME/Pictures" -D "CACHE=$HOME/Library/Caches/app.redlamp" \
        -p '(version 1)(allow default)(deny network*)(deny file-write* (subpath (param "PHOTOS")) (subpath (param "CACHE")))' \
        "$root/check" "$item/image.ARW" "$PWD/build/b026/PMRID.mlmodelc"
done
shasum -c --quiet "$root/before"
echo 'Input hashes verified'
