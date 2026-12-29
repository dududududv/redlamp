#!/usr/bin/env bash
# No signing, simulator boot, device installation or network accounts required.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/build/mobile"
mkdir -p "$out"
for sdk in iphoneos iphonesimulator; do
    platform=iOS
    if [[ $sdk == iphonesimulator ]]; then platform="iOS Simulator"; fi
    log="$out/RedlampMobile-$sdk.log"
    if ! xcrun xcodebuild build -workspace Redlamp.xcworkspace -scheme RedlampMobile \
        -configuration Debug -destination "generic/platform=$platform" -derivedDataPath "$PWD/build/DerivedData-mobile" \
        ARCHS=arm64 CODE_SIGNING_ALLOWED=NO >"$log" 2>&1; then
        grep -E '(: error:|^error:)' "$log" | head -20 || true
        tail -8 "$log"
        exit 1
    fi
    echo "RedlampMobile arm64 $sdk built"
done
mise exec -- python3 scripts/build-mac.py test --here --scheme RedlampMobileTests
