#!/bin/bash
# Build RedlampServices in Release before running this read-only tool.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
products="$root/build/DerivedData/Build/Products/Release"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -target arm64-apple-macos26.0 -F "$products" -I "$products/include" \
    -Xlinker -rpath -Xlinker "$products" "$root/scripts/profile-inventory.swift" -o "$scratch/inventory"
if [[ "${1:-}" == --compare ]]; then
    [[ $# -ge 2 && -f "$2" ]] || { echo "Expected an earlier inventory TSV" >&2; exit 2; }
    baseline=$2
    shift 2
    "$scratch/inventory" "$@" >"$scratch/current.tsv"
    # A difference is an expected report, a read error is a failed comparison.
    diff -u -L baseline -L current "$baseline" "$scratch/current.tsv" || [[ $? == 1 ]]
else
    "$scratch/inventory" "$@"
fi
