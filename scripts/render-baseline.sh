#!/bin/bash
# R001. Run at repository root after building the redlamp Release scheme.
set -euo pipefail
umask 077
ulimit -c 0
if [[ $# -ne 3 ]]; then
    echo 'Usage: bash scripts/render-baseline.sh RELEASE_PRODUCTS INPUTS NEW_RUN_FOLDER' >&2
    exit 2
fi
p=$(cd "$1" && pwd)
inputs=$2
out=$3
for file in QA00 QA02; do
    test -s "$inputs/$file.ARW"
done
mkdir "$out"
git rev-parse HEAD > "$out/revision.txt"
shasum -a 256 "$inputs/QA00.ARW" "$inputs/QA02.ARW" > "$out/inputs.sha256"
shasum -a 256 "$p/RedlampEngine.framework/RedlampEngine" \
    "$p/RedlampKernels.framework/Resources/default.metallib" > "$out/engine.sha256"
xcrun swiftc -O -target arm64-apple-macos26.0 -F "$p" -I "$p/include" \
    -I vendor/build/LibRaw.xcframework/macos-arm64/Headers -I vendor/build/libjxl.xcframework/macos-arm64/Headers \
    -Xlinker -rpath -Xlinker "$p" scripts/render-baseline.swift -o "$out/probe"
for round in 1 2 3; do
    for file in QA00 QA02; do
        dest="$out/$file-$round"
        "$out/probe" "$inputs/$file.ARW" "$dest" > "$dest.tsv"
        echo "$file-$round"
    done
done
shasum -a 256 -c "$out/inputs.sha256"
