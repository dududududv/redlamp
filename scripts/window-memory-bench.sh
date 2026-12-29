#!/bin/bash
# Export BENCH_SIGN_IDENTITY with your Apple Development certificate SHA-1.
# Run a signed Release editor window behind other apps, in its own bundle and
# on disposable copies. Args: stages|cycle|edit|batch|cancel|speed|library|rawpreview|desktop|qualify, source directory, count.
set -euo pipefail
[[ $# == 3 && "$1" =~ ^(stages|cycle|edit|batch|cancel|speed|library|rawpreview|desktop|qualify)$ && "$3" =~ ^[1-9][0-9]*$ && -d "$2" ]] || exit 2
root="$(cd "$(dirname "$0")/.." && pwd)"
products="$root/build/DerivedData/Build/Products/Release"
flags=(-parse-as-library)
if [[ "$1" == qualify ]]; then
    flags+=(-D PERF_BENCH "$root/scripts/window-performance.swift")
    flags+=(-I "$root/vendor/build/LibRaw.xcframework/macos-arm64/Headers" -I "$root/vendor/build/libjxl.xcframework/macos-arm64/Headers")
    if [[ -n "${BENCH_BASELINE:-}" ]]; then
        products=$BENCH_BASELINE
    else
        flags+=(-D PROGRESSIVE_BENCH "$root/scripts/window-raw-preview.swift")
    fi
fi
if [[ "$1" == desktop ]]; then
    flags+=(-D DESKTOP_BENCH "$root/scripts/desktop-mcp.swift")
    export REDLAMP_QA_CLI="${REDLAMP_QA_CLI:-$products/redlamp}"
    [[ -x "$REDLAMP_QA_CLI" && "$3" -ge 2 ]] || exit 2
fi
if [[ "$1" == rawpreview ]]; then
    flags+=(-D RAW_PREVIEW_BENCH "$root/scripts/window-raw-preview.swift")
fi
if [[ "$1" == library && -n "${LIBRARY_BENCH_PRODUCTS:-}" ]]; then
    products="$LIBRARY_BENCH_PRODUCTS"
fi
if [[ -n "${B083_PRODUCTS:-}" ]]; then
    [[ "$1" == speed ]] || exit 2
    products="$B083_PRODUCTS"
    flags+=(-D B083)
fi
app="$products/Redlamp.app"
source "$root/scripts/sign-memory-bench.sh"
prepare_bench
folder=$(mktemp -d "$root/build/window-bench.XXXXXX")
# The shell creates every input and target below this fresh directory.
# Leave only the log after a run, even on early failure.
trap 'rm -rf "$folder/inputs" "$folder/exports" "$folder/WindowBench.app" "$folder/catalog" "$folder/home"' EXIT
echo "run $folder"
mkdir "$folder"/{inputs,exports}
# No symlinks, sidecars, catalog files or nested folders. COPYFILE_CLONE
# makes fresh files even when APFS can share their contents.
if [[ "$1" == library ]]; then
    python3 "$root/scripts/bench-library-copies.py" "$2" "$folder/inputs" "$3"
else
python3 - "$2" "$folder/inputs" "$3" <<'PY'
from pathlib import Path
from shutil import copyfile
import subprocess
import sys

source, inputs = map(Path, sys.argv[1:3])
count = int(sys.argv[3])
photos = sorted(
    p for p in source.iterdir()
    if p.suffix.lower() in ('.jpg', '.arw', '.jpeg', '.rw2', '.png') and not p.is_symlink() and p.is_file()
)
if len(photos) < count:
    raise SystemExit('insufficient images')
for index, photo in enumerate(photos[:count]):
    target = inputs / (f"shot{index:05}" + photo.suffix.lower())
    if photo.stat().st_dev == inputs.stat().st_dev:
        subprocess.run(['/bin/cp', '-c', str(photo.resolve()), str(target)], check=True)
    else:
        copyfile(photo, target)
PY
fi
bundle="$folder/WindowBench.app"
mkdir -p "$bundle/Contents/MacOS"
ditto "$app/Contents/XPCServices" "$bundle/Contents/XPCServices"
ditto "$app/Contents/Frameworks" "$bundle/Contents/Frameworks"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.redlamp.windowbench</string>
<key>CFBundleExecutable</key><string>WindowBench</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
xcrun swiftc -O "${flags[@]}" -target arm64-apple-macos26.0 -F "$products" -I "$products/include" \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  "$root/scripts/memory-footprint.swift" "$root/scripts/window-memory-bench.swift" -o "$bundle/Contents/MacOS/WindowBench"
codesign --sign "$BENCH_SIGN_IDENTITY" "$bundle"
check_bench_identity "$bundle"
mkdir "$folder/home"
export CFFIXED_USER_HOME="$folder/home"
"$bundle/Contents/MacOS/WindowBench" "$1" "$3" | tee "$folder/run.log"
