#!/bin/bash
# B028. Run against local Release frameworks and the compiled B026 model.
set -euo pipefail
ulimit -c 0
if [[ $# != 3 ]]; then
    echo "Usage: $0 A7M5-8000.ARW A7CR-5000.ARW DK06.ARW" >&2
    exit 2
fi
mkdir -p build/b028
root=$(mktemp -d "$PWD/build/b028/run-XXXXXXXX")
products="$PWD/build/DerivedData/Build/Products/Release"
xcrun swiftc -parse-as-library -O -target arm64-apple-macos26.0 \
    -F "$products" -I "$products/include" -I vendor/build/libjxl.xcframework/macos-arm64/Headers -Xlinker -rpath -Xlinker "$products" \
    scripts/noise-batch.swift -o build/b028/check
index=0
for photo in "$@"; do
    test -r "$photo"
    ln -s "$(realpath "$photo")" "$root/$index.ARW"
    index=$((index+1))
done
echo "$root"
shasum -a 256 "$root"/*.ARW >"$root/inputs.sha256"
/usr/bin/time -l /usr/bin/sandbox-exec -D "PHOTOS=$HOME/Pictures" \
    -p '(version 1)(allow default)(deny network*)(deny file-write* (subpath (param "PHOTOS")))' \
    build/b028/check "$root" "$PWD/build/b026/PMRID.mlmodelc"
shasum -c "$root/inputs.sha256"
test -z "$(find "$root" -type f -iname '*.arw' -print -quit)"
