#!/bin/bash
# Export BENCH_SIGN_IDENTITY with your Apple Development certificate SHA-1.
# Use a signed Release build. Example: scripts/memory-bench.sh 3 30 tests/fixtures/raw/*.ARW
# Arguments: rounds, seconds idle per round, input files in visit order. Samples report bytes
# for the harness and its own decoder(s). -1 denotes unavailable. No user files are written.
set -euo pipefail
[[ $# -ge 3 && $1 =~ ^[1-9][0-9]*$ && $2 =~ ^[0-9]+$ ]] || exit 2
root="$(cd "$(dirname "$0")/.." && pwd)"
products="$root/build/DerivedData/Build/Products/Release"
app="$products/Redlamp.app"
source "$root/scripts/sign-memory-bench.sh"
prepare_bench
folder="$(mktemp -d "$root/build/memory-bench.XXXXXX")"
trap 'rm -rf "$folder"' EXIT
bundle="$folder/MemoryBench.app"
mkdir -p "$bundle/Contents/MacOS"
ditto "$app/Contents/XPCServices" "$bundle/Contents/XPCServices"
ditto "$app/Contents/Frameworks" "$bundle/Contents/Frameworks"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.redlamp.memorybench</string>
<key>CFBundleExecutable</key><string>MemoryBench</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
xcrun swiftc -O -parse-as-library -target arm64-apple-macos26.0 -F "$products" -I "$products/include" \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  "$root/scripts/memory-footprint.swift" "$root/scripts/memory-bench.swift" -o "$bundle/Contents/MacOS/MemoryBench"
codesign --sign "$BENCH_SIGN_IDENTITY" "$bundle"
check_bench_identity "$bundle"
"$bundle/Contents/MacOS/MemoryBench" "$@"
