#!/bin/bash
# Run in the logged-in Mac session. Uses only generated test data.
set -euo pipefail
cd "$(dirname "$0")/../.."
identity="${SPIKE_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/{ print $2; exit }')}"
[[ -n "$identity" ]] || { echo "No Apple Development identity" >&2; exit 1; }
mkdir -p build/b069
work="$(mktemp -d "$PWD/build/b069/cycle.XXXXXXXX")"
app="$work/SandboxSpike.app"
bundle="app.redlamp.qa.bookmarks.$(uuidgen)"
mkdir -p "$app/Contents/MacOS" "$work/chosen" "$work/unselected"
printf original > "$work/chosen/original"
cp scripts/sandbox-spike/Info.plist "$app/Contents/"
plutil -replace CFBundleIdentifier -string "$bundle" "$app/Contents/Info.plist"
xcrun swiftc -swift-version 6 -O -parse-as-library scripts/sandbox-spike/BookmarkCycle.swift \
    packages/RedlampDocument/Sources/{WorkingFolder,FolderBookmarks}.swift -o "$app/Contents/MacOS/SandboxSpike"
codesign --force --timestamp=none --options runtime --sign "$identity" \
    --entitlements apps/RedlampMac/AppStore/Redlamp.entitlements "$app"
codesign --verify --strict "$app"
echo "Test output $work"
step() {
    local mode="$1" result="$work/out-$1"
    shift
    mkdir "$result"
    open -g -W -n -a "$app" "$result" "$@"
    cat "$result/report"
    grep -qx DONE "$result/report"
}
step select "$work/chosen"
step restore
step revoked
step reselect "$work/chosen"
step confirm
cmp "$work/chosen/original" "$work/chosen/copy-restore"
cmp "$work/chosen/original" "$work/chosen/copy-confirm"
echo "PASS: selection, restart, relinquish, forget, reselect, restart"
