#!/bin/bash
# Compare two builds in separate processes. Keep local DCPs, RAWs, models
# and image hashes out of the tree. Run from the repository root.
set -euo pipefail
ulimit -c 0
if [[ $# != 4 ]]; then
    echo "Usage: $0 <v24-products> <PMRID.mlmodelc> <A7M5.ARW> <A7CR.ARW>" >&2
    exit 2
fi
old=$(realpath "$1")
model=$(realpath "$2")
current="$PWD/build/DerivedData/Build/Products/Release"
test -d "$old/RedlampEngine.framework"
test -d "$current/RedlampEngine.framework"
test -d "$model"
run=$(mktemp -d "$PWD/build/history-XXXXXXXX")
mkdir "$run/photos"
cp -c "$3" "$run/photos/ILCE-7M5.ARW"
cp -c "$4" "$run/photos/ILCE-7CR.ARW"
compile() {
    xcrun swiftc -parse-as-library -O -target arm64-apple-macos26.0 \
        -F "$1" -I "$1/include" -I vendor/build/libjxl.xcframework/macos-arm64/Headers \
        -I vendor/build/LibRaw.xcframework/macos-arm64/Headers -Xlinker -rpath -Xlinker "$1" \
        scripts/history-replay.swift -o "$run/$2"
}
compile "$old" writer
compile "$current" reader
replay() {
    /usr/bin/sandbox-exec -D "PHOTOS=$HOME/Pictures" -D "INPUTS=$run/photos" \
        -p "(version 1)(allow default)(deny network*)(deny file-write* (subpath (param \"PHOTOS\")))$3" \
        "$run/$1" "$2" "$run/photos" "$model"
}
inventory() {
    (cd "$run/photos" && find . -type f -exec shasum -a 256 {} + | LC_ALL=C sort)
}
(cd "$run/photos" && shasum -a 256 ./*.ARW >../sources)
replay writer create '' >"$run/before"
(cd "$run/photos" && shasum -c ../sources)
inventory >"$run/locked"
for i in 1 2; do
    replay reader read '(deny file-write* (subpath (param "INPUTS")))' >"$run/after-$i"
    inventory >"$run/intact"
    cmp "$run/locked" "$run/intact"
    cmp "$run/before" "$run/after-$i"
    echo "PASS $i: 2 RAWs, 4 snapshots, 2 AI edits, previews, 16-bit TIFF round trips, cache rebuild and missing dependencies"
done
cmp "$3" "$run/photos/ILCE-7M5.ARW"
cmp "$4" "$run/photos/ILCE-7CR.ARW"
