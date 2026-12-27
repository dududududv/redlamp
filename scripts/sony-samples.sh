#!/bin/bash
# Output contains local paths. Keep the entire working set under ignored build/.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd)
products="$root/build/DerivedData/Build/Products/Release"
if [[ $# -lt 2 || ! "$1" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo 'Usage: scripts/sony-samples.sh run-name RAW [RAW ...]' >&2
    exit 2
fi
out="$root/build/sony/$1"
shift
mkdir -p "$root/build/sony"
mkdir "$out"
git -C "$root" rev-parse HEAD > "$out/revision.txt"
xcrun swiftc -O -target arm64-apple-macos26.0 -F "$products" -I "$products/include" \
    -Xlinker -rpath -Xlinker "$products" "$root/scripts/sony-samples.swift" -o "$out/inspect"
"$out/inspect" "$out" "$@"
python3 "$root/scripts/sony-samples-view.py" "$out"
