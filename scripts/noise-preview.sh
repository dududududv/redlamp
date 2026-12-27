#!/bin/bash
# B027: local Release frameworks and the B026 model must already exist.
set -euo pipefail
root=build/b027
model=build/b026/PMRID.mlmodelc
if [[ $# != 3 && ! ( $# == 2 && $1 == --view ) ]]; then
    echo "Usage: $0 A7M5-8000.ARW A7CR-5000.ARW DK06.ARW | --view photo.ARW" >&2
    exit 2
fi
mkdir -p "$root"
products="$PWD/build/DerivedData/Build/Products/Release"
native=research/prototypes/raw_denoise/native
xcrun swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization -target arm64-apple-macos26.0 \
    -F "$products" -I "$products/include" -Xlinker -rpath -Xlinker "$products" \
    packages/RedlampEngine/Sources/BayerDenoise/*.swift "$native"/preview/*.swift scripts/noise-preview{,-seams}.swift -o "$root/check"
offline=(/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$root/check")
if [[ $1 == --view ]]; then
    exec "${offline[@]}" view "$root/view" "$model" "$2"
fi
for name in ILCE-7M5-8000 ILCE-7CR-5000 ILCE-6700-6400; do
    for mode in preview full reference drag canvas; do
        log="$root/$name-$mode.log"
        /usr/bin/time -l "${offline[@]}" "$mode" "$root/$name" "$model" "$1" >"$log" 2>&1 || {
            head -12 "$log" >&2
            exit 1
        }
        grep -E '^(first|pan|jump|full|drag|PASS)|peak memory footprint' "$log"
    done
    cmp "$root/$name/fallback.rgba16" "build/b026/$name/iso.rgba16"
    cmp "$root/$name/canvas.rgba16" "$root/$name/pan.rgba16"
    shift
done
build/b025/venv/bin/python -B scripts/noise-preview-measure.py "$root"
