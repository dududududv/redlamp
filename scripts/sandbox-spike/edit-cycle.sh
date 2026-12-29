#!/bin/bash
# Signed sandbox integration. Only a generated copy goes on the temporary disk.
set -euo pipefail
cd "$(dirname "$0")/../.."
[[ $# = 1 && -f "$1" ]] || { echo "Usage: $0 /absolute/path/to/local-test-copy.ARW" >&2; exit 2; }
products="$PWD/build/DerivedData-test/Build/Products/Debug"
store="$products/Redlamp App Store.app/Contents"
[[ -d "$store/XPCServices/RedlampDecoder.xpc" ]] || { echo "Build RedlampAppStore Debug first" >&2; exit 1; }
identity="${SPIKE_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/{ print $2; exit }')}"
[[ -n "$identity" ]] || { echo "No Apple Development identity" >&2; exit 1; }
mkdir -p build/b070
work="$(mktemp -d "$PWD/build/b070/test.XXXXXXXX")"
app="$work/SandboxSpike.app"
bundle="app.redlamp.qa.edit.$(uuidgen)"
mkdir -p "$app/Contents/MacOS" "$work/profiles" "$work/export"
cp scripts/sandbox-spike/Info.plist "$app/Contents/"
plutil -replace CFBundleIdentifier -string "$bundle" "$app/Contents/Info.plist"
xcrun swiftc -O -parse-as-library -swift-version 6 -F "$products" \
    -I vendor/build/LibRaw.xcframework/macos-arm64/Headers \
    -I vendor/build/libjxl.xcframework/macos-arm64/Headers \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks scripts/sandbox-spike/EditCycle.swift \
    -o "$app/Contents/MacOS/SandboxSpike"
ditto "$store/Frameworks" "$app/Contents/Frameworks"
ditto "$store/XPCServices" "$app/Contents/XPCServices"
sign() { codesign --force --timestamp=none --options runtime --sign "$identity" "$@"; }
for framework in "$app"/Contents/Frameworks/*.framework; do sign "$framework"; done
sign --entitlements apps/RedlampMac/DecoderService/RedlampDecoder.entitlements "$app/Contents/XPCServices/RedlampDecoder.xpc"
sign --entitlements apps/RedlampMac/AppStore/Redlamp.entitlements "$app"
codesign --verify --strict --deep "$app"
name="RedlampQA-$(uuidgen)"
volume="/Volumes/$name"
image="$work/test.dmg"
mounted=no
attach() {
    hdiutil attach -nobrowse -noautoopen -quiet -mountpoint "$volume" "$image"
    mounted=yes
}
detach() {
    hdiutil detach -quiet "$volume"
    mounted=no
}
cleanup() {
    if [[ "$mounted" = yes ]]; then detach || return; fi
    # Remove only this run's private image, exports, and signed fixture.
    python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$work"
}
trap cleanup EXIT
step() {
    local result="$work/out-$1"
    shift
    mkdir "$result"
    open -g -W -n -a "$app" "$result" "$@"
    cat "$result/report"
    grep -qx DONE "$result/report"
}
hdiutil create -quiet -size 256m -volname "$name" -fs HFS+ "$image"
attach
mkdir "$volume/source"
cp "$1" "$volume/source/sample.ARW"
step select "$volume/source" "$work/profiles" "$work/export"
step edit
cmp "$1" "$volume/source/sample.ARW"
detach
step offline
attach
step reopen
cmp "$1" "$volume/source/sample.ARW"
echo "PASS: volume offline/reconnect, source preserved"
