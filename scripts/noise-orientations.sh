#!/bin/bash
# Two copies with edited TIFF orientation, one unmodified portrait. No source sidecars.
set -euo pipefail
umask 077
ulimit -c 0
mode=--rotated
if [[ ${1:-} == --landscape ]]; then mode=--landscape; shift; fi
[[ $# == 3 ]] || { echo 'Usage: scripts/noise-orientations.sh [--landscape] A7M5.ARW A7CR-portrait-left.ARW A6700.ARW'; exit 2; }
mkdir -p build/b088
root=$(mktemp -d "$PWD/build/b088/orientation-XXXXXXXX")
trap 'rm -rf -- "$root"' EXIT
products="$PWD/build/DerivedData/Build/Products/Release"
xcrun swiftc -parse-as-library -O -target arm64-apple-macos26.0 \
    -F "$products" -I "$products/include" -I vendor/build/libjxl.xcframework/macos-arm64/Headers -Xlinker -rpath -Xlinker "$products" \
    scripts/noise-batch.swift -o "$root/check"
shasum -a 256 "$@" >"$root/before"
python3 -B - "$root" "$@" "$mode" <<'PY'
from pathlib import Path
import struct, sys, shutil
for idx, orientation in enumerate([6, 8, 3]):
    source = Path(sys.argv[2+idx])
    dest = Path(sys.argv[1], f"{idx}.ARW")
    with source.open('rb') as src, dest.open('xb') as out:
        shutil.copyfileobj(src, out)
    if sys.argv[-1] == '--landscape':
        continue
    with dest.open('r+b') as f:
        data = f.read(65536)
        assert data[:4] == b'II*\0'
        offset = struct.unpack_from('<I', data, 4)[0]
        for i in range(struct.unpack_from('<H', data, offset)[0]):
            p = offset+2+i*12
            if struct.unpack_from('<HHI', data, p) == (274, 3, 1):
                if idx == 1:
                    assert struct.unpack_from('<H', data, p+8)[0] == orientation
                else:
                    f.seek(p+8)
                    f.write(struct.pack('<H', orientation))
                break
        else:
            raise RuntimeError("Missing TIFF orientation")
PY
mkdir "$root/home"
CFFIXED_USER_HOME="$root/home" /usr/bin/sandbox-exec -D "PHOTOS=$HOME/Pictures" \
    -p '(version 1)(allow default)(deny network*)(deny file-write* (subpath (param "PHOTOS")))' \
    "$root/check" "$root" "$PWD/build/b026/PMRID.mlmodelc" "$mode"
shasum -c --quiet "$root/before"
echo 'All three input hashes verified'
