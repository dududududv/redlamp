#!/bin/bash
# B026. Provide the three B025 photos and five additional RAWs in the order below.
set -euo pipefail
ulimit -c 0
cases=(ILCE-7M5-8000 ILCE-7M5-800 ILCE-7M5-100 ILCE-7CR-5000 ILCE-7CR-3200 ILCE-7CR-1250 ILCE-6700-6400 ILCE-6700-100)
if [[ $# != ${#cases[@]} ]]; then
    echo "Expected RAWs in this order: ${cases[*]}" >&2
    exit 2
fi
root=build/b026
products="$PWD/build/DerivedData/Build/Products/Release"
xcrun swiftc -parse-as-library -O -whole-module-optimization -target arm64-apple-macos26.0 \
    -F "$products" -I "$products/include" -Xlinker -rpath -Xlinker "$products" \
    packages/RedlampEngine/Sources/BayerDenoise/{PMRID,Protection,SensorTile}.swift scripts/noise-native.swift -o "$root/verify"
for name in "${cases[@]}"; do
    for sensor in 1 0; do
        log="$root/$name-$sensor.log"
        B026_SENSOR_ONLY="$sensor" /usr/bin/time -l /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' \
            "$root/verify" "$root/$name" "$root/PMRID.mlmodelc" "$1" >"$log" 2>&1 || {
            head -10 "$log" >&2
            exit 1
        }
        grep -E 'PASS|peak memory footprint' "$log"
    done
    shift
done
