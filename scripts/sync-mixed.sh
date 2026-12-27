#!/bin/bash
set -euo pipefail
umask 077
ulimit -c 0
[[ $# == 4 ]] || { echo "Usage: $0 A7M5.ARW A7CR.ARW A6700.ARW image.JPG" >&2; exit 2; }
mkdir -p build/b033
root=$(mktemp -d "$PWD/build/b033/session-XXXXXXXX")
trap 'rm -rf -- "$root"' EXIT
products="$PWD/build/DerivedData-test/Build/Products/Debug"
xcrun swiftc -parse-as-library -target arm64-apple-macos26.0 -F "$products" -I "$products/include" \
    -I vendor/build/libjxl.xcframework/macos-arm64/Headers -I vendor/build/libraw.xcframework/macos-arm64/Headers \
    -Xlinker -rpath -Xlinker "$products" scripts/sync-mixed.swift -o "$root/check"
i=0
for file in "$@";do
    test -s "$file"
    ext=ARW
    if [[ $i -eq 3 ]];then ext=JPG;fi
    ln -s "$(realpath "$file")" "$root/$i.$ext"
    i=$((i+1))
done
cd "$root"
shasum -a 256 *.ARW *.JPG >inputs.sha256
mkdir -p "$root/home"
CFFIXED_USER_HOME="$root/home" /usr/bin/sandbox-exec -D "CACHE=$HOME/Library/Caches/app.redlamp" -D "ROOT=$root" -D "PHOTO=$HOME/Pictures" -D "A=$(realpath 0.ARW)" -D "B=$(realpath 1.ARW)" -D "C=$(realpath 2.ARW)" -D "D=$(realpath 3.JPG)" \
    -p '(version 1)(allow default)(deny network*)(deny file-write* (subpath (param "CACHE")) (subpath (param "PHOTO")) (literal (param "A")) (literal (param "B")) (literal (param "C")) (literal (param "D")))' \
    ./check "$root"
shasum -c inputs.sha256
