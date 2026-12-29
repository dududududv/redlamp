#!/usr/bin/env bash
# Rehearse the direct-download package locally, without a feed, notarization or uploads.
set -euo pipefail
cd "$(dirname "$0")/.."
identity="${REDLAMP_SIGN_IDENTITY:-$(security find-identity -p codesigning -v | awk '/"Apple Development:/{if (!id) id=$2} END {print id}')}"
[[ "$identity" =~ ^[[:xdigit:]]{40}$ ]] || { echo "Apple Development identity fingerprint required" >&2; exit 1; }
security find-identity -p codesigning -v | grep -F "$identity" | grep -q '"Apple Development:'
derived="$PWD/build/DerivedData"
products="$derived/Build/Products/Release"
commit="$(git rev-parse --short=12 HEAD)"
mkdir -p build/b072
stage="$(mktemp -d "$PWD/build/b072/candidate-$commit.XXXXXX")"
echo "$stage"
if [[ "${1:-}" != --assemble-only ]]; then
    for scheme in Redlamp redlamp; do
        xcrun xcodebuild build -workspace Redlamp.xcworkspace -scheme "$scheme" -configuration Release \
            -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
            CURRENT_PROJECT_VERSION="$(git rev-list --count HEAD)" REDLAMP_UPDATE_FEED="" \
            REDLAMP_COMMIT="$commit" CODE_SIGNING_ALLOWED=NO ENABLE_HARDENED_RUNTIME=YES \
            DEPLOYMENT_POSTPROCESSING=YES STRIP_STYLE=non-global -quiet
    done
fi
app="$stage/Redlamp.app"
ditto "$products/Redlamp.app" "$app"
mkdir -p "$app/Contents/Helpers"
ditto "$products/redlamp" "$app/Contents/Helpers/redlamp"
python3 - "$app" <<'PY'
from pathlib import Path
import plistlib, shutil, sys
contents = Path(sys.argv[1]) / "Contents"
info = plistlib.loads((contents / "Info.plist").read_bytes())
if info.get("SUFeedURL") or not info.get("SUVerifyUpdateBeforeExtraction"):
    sys.exit("Expected a local build without a feed and with verified archives")
sparkle = contents / "Frameworks/Sparkle.framework"
root = sparkle / "Versions/B"
for path in [sparkle / "XPCServices", root / "XPCServices"]:
    if path.is_symlink():
        path.unlink()
    elif path.exists():
        shutil.rmtree(path)
if not info.get("CFBundleAllowMixedLocalizations"):
    for path in (root / "Resources").glob("*.lproj"):
        if path.name != "Base.lproj" and not (contents / "Resources" / path.name).exists():
            shutil.rmtree(path)
for source in Path("apps/RedlampMac/Resources/Acknowledgements").glob("*.txt"):
    if source.read_bytes() != (contents / "Resources" / source.name).read_bytes():
        sys.exit(f"Missing or changed acknowledgement: {source.name}")
PY
sign_local() {
    codesign --force --options runtime --timestamp=none --sign "$identity" "$@"
}
sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
for binary in "$sparkle/Autoupdate" "$sparkle/Updater.app/Contents/MacOS/Updater" "$sparkle/Sparkle"; do
    [[ "$(lipo -archs "$binary")" == arm64 ]] || lipo "$binary" -thin arm64 -output "$binary"
done
sign_local "$sparkle/Autoupdate"
sign_local "$sparkle/Updater.app"
for framework in "$app"/Contents/Frameworks/*.framework; do sign_local "$framework"; done
sign_local "$app/Contents/Helpers/redlamp"
sign_local --entitlements apps/RedlampMac/DecoderService/RedlampDecoder.entitlements "$app/Contents/XPCServices/RedlampDecoder.xpc"
sign_local --entitlements apps/RedlampMac/Redlamp.entitlements "$app"
codesign --verify --deep --strict "$app"
python3 scripts/check-model-licenses.py --release
scripts/check-release-bundle.sh "$app" "$products"
ditto -c -k --norsrc --noextattr --noacl --keepParent "$app" "$stage/Redlamp.zip"
scripts/check-release-zip.sh "$stage/Redlamp.zip"
echo "$app"
