#!/bin/bash
# B025, local only. Run from the repository root after building the Release frameworks.
set -euo pipefail
if [[ $# != 3 ]]; then
    echo "Usage: $0 A7M5-8000.ARW A7CR-5000.ARW DK06.ARW" >&2
    exit 2
fi
root=build/b025
python="$root/venv/bin/python"
products="$PWD/build/DerivedData/Build/Products/Release"
xcrun swiftc -O -target arm64-apple-macos26.0 -F "$products" -I "$products/include" \
    -Xlinker -rpath -Xlinker "$products" scripts/noise-bayer-bench.swift -o "$root/render"

timed() {
    local log="$1"
    shift
    /usr/bin/time -l "$@" >"$log" 2>&1 || { head -20 "$log" >&2; return 1; }
}

compare() {
    local iso="$1" photo="$2" mode
    for mode in extract off source iso pmrid pmrid16 autoshade nofield guided; do
        case "$mode" in
            extract|off|source|iso) ;;
            *)
                timed "$root/$iso-$mode-ai.log" "$python" -B research/prototypes/raw_denoise/bayer_bench.py \
                    "$root" "$iso" "$mode"
                ;;
        esac
        timed "$root/$iso-$mode.log" "$root/render" "$root" "$iso" "$photo" "$mode"
    done
}
compare 8000 "$1"
compare 5000 "$2"
compare 6400 "$3"
"$python" -B scripts/noise-bayer-measure.py "$root"
