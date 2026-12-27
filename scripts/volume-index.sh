#!/bin/bash
set -euo pipefail
umask 077
ulimit -c 0
base=$(mktemp -d /private/tmp/redlamp-index.XXXXXXXX)
volume="$base/volume"
mounted=0
detach() {
    hdiutil detach "$volume" >/dev/null
    mounted=0
}
cleanup() {
    if [[ $mounted == 1 ]];then detach || return;fi
    if ! mount |grep -qF " on $volume (";then rm -rf -- "$base";fi
}
trap cleanup EXIT
attach() {
    mkdir -p "$volume"
    hdiutil attach -nobrowse -noautoopen -mountpoint "$volume" "$base/disk.dmg" >/dev/null
    mounted=1
}
products="$PWD/build/DerivedData-test/Build/Products/Debug"
xcrun swiftc -target arm64-apple-macos26.0 -F "$products" -I "$products/include" -Xlinker -rpath -Xlinker "$products" scripts/volume-index.swift -o "$base/probe"
hdiutil create -size 200m -fs APFS -volname "Redlamp Index Test" "$base/disk.dmg" >/dev/null
cd "$base"
attach
./probe init
detach
./probe offline
attach
./probe reconnect
./probe restart
