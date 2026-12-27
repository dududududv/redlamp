#!/bin/bash
# B029. Run from the checkout after a Release build of RedlampEngine.
set -euo pipefail
if [[ $# != 4 || ! $1 =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "Usage: $0 RUN_NAME WHEEL.arw FENCE.arw PLANE.rw2" >&2
    exit 2
fi
out="build/b029/$1"
mkdir -p build/b029
mkdir "$out" # never mix runs
raw=("$2" "$3" tests/fixtures/raw/_DSC0009.ARW tests/fixtures/cameras/Nikon_Z-f_HE.NEF "$4" tests/fixtures/cameras/Nikon_Z-9_HE.NEF)
shasum -a 256 -- "${raw[@]}" > "$out/inputs.sha256"
products="$PWD/build/DerivedData/Build/Products/Release"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos26.0 -F "$products" \
    -I "$products/include" -I vendor/build/libraw.xcframework/macos-arm64/Headers \
    -I vendor/build/libjxl.xcframework/macos-arm64/Headers -Xlinker -rpath -Xlinker "$products" \
    scripts/mask-edges.swift -o "$out/probe"
export REDLAMP_EDGE_MATTE=closed-form REDLAMP_SUBJECT_SAM=0
export REDLAMP_SKY_METHOD=estimate REDLAMP_SKY_MATTE=on
"$out/probe" "$out" "${raw[@]}" | tee "$out/providers.txt"
shasum -a 256 -c "$out/inputs.sha256"
