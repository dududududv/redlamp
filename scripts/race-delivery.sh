#!/bin/bash
# B048. Two race-day folders (A7M5) plus a high-resolution control folder (A7CR).
set -euo pipefail
umask 077
ulimit -c 0
[[ $# == 3 ]] || { echo 'Usage: scripts/race-delivery.sh DAY1 DAY2 CONTROL'; exit 2; }
mkdir -p build/b048
root=$(mktemp -d "$PWD/build/b048/race-XXXXXXXX")
trap 'rm -rf -- "$root"' EXIT
products="$PWD/build/DerivedData-test/Build/Products/Debug"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos26.0 -F "$products" -I "$products/include" \
  -I vendor/build/libjxl.xcframework/macos-arm64/Headers -I vendor/build/libraw.xcframework/macos-arm64/Headers \
  -Xlinker -rpath -Xlinker "$products" scripts/race-delivery.swift packages/RedlampLibrary/Tests/StackTestSupport.swift -o "$root/check"
mkdir -p "$root/home"
python3 -B - "$root" "$@" <<'PY'
import pathlib,sys
sys.path.insert(0, 'scripts')
from race_inputs import scan
root = pathlib.Path(sys.argv[1])
for group, (folder, count) in enumerate(zip(sys.argv[2:], [250,260,6])):
    files = [x for x, result in scan(pathlib.Path(folder).resolve()) if result == "ok"]
    if group == 2:
        files = [x for x in files if x.stat().st_size > 75*1024**2]
    assert len(files) >= count
    for index, src in enumerate(files[:count]):
        (root/f"{group}-{index:03d}.ARW").symlink_to(src)
PY
a=$(realpath "$1")
b=$(realpath "$2")
c=$(realpath "$3")
cd "$root"
shasum -a 256 ./*.ARW >before.sha256
CFFIXED_USER_HOME="$root/home" /usr/bin/sandbox-exec -D "CACHE=$HOME/Library/Caches/app.redlamp" -D "PHOTO=$HOME/Pictures" -D "A=$a" -D "B=$b" -D "C=$c" \
  -p '(version 1)(allow default)(deny network*)(deny file-write* (subpath (param "CACHE")) (subpath (param "PHOTO")) (subpath (param "A")) (subpath (param "B")) (subpath (param "C")))' \
  ./check "$root"
shasum -a 256 -c --quiet before.sha256
echo '516 input hashes verified'
