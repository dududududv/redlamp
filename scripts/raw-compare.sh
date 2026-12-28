#!/bin/bash
# Run from the checkout root, after building the Release engine. Never overwrite a prior run.
set -eu
umask 077
ulimit -c 0
base="${1:-$PWD/build/b096}"
p="$PWD/build/DerivedData/Build/Products/Release"
case "${2:-}" in
    ""|--batch) ;;
    *) echo "usage: $0 [root [--batch]]" >&2; exit 2 ;;
esac
mkdir -p "$base"
for name in apple redlamp; do test ! -e "$base/$name/events.tsv"; done
for index in {0..4}; do test -s "$base/inputs/QA0$index.ARW"; done
xcrun swiftc -O scripts/raw-footprint.swift -o "$base/memory-local"
xcrun swiftc -O -target arm64-apple-macos26.0 scripts/raw-compare.swift -o "$base/run-apple"
xcrun swiftc -O -target arm64-apple-macos26.0 -D REDLAMP -F "$p" -I "$p/include" \
    -I vendor/build/LibRaw.xcframework/macos-arm64/Headers -I vendor/build/libjxl.xcframework/macos-arm64/Headers \
    -Xlinker -rpath -Xlinker "$p" scripts/raw-compare.swift -o "$base/run-redlamp"
for name in apple redlamp; do
    mkdir -p "$base/$name/"{1,2,3}-{2048,0}
    test ! -f "$base/$name/events.tsv"
    "$base/run-$name" "$base" "${2:-}" >"$base/$name/events.tsv" 2>"$base/$name/diagnostic.log" &
    pid=$!
    "$base/memory-local" "$pid" >"$base/$name/memory.tsv" &
    monitor=$!
    wait "$pid"
    wait "$monitor"
    grep DONE "$base/$name/events.tsv"
done
