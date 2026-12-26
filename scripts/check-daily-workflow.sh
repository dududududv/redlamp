#!/usr/bin/env bash
# Local, unhosted macOS tests for editing and library workflows.
# Run after generating the workspace and fetching the project's RAW fixtures.
# Choose groups with arguments, e.g. bash scripts/check-daily-workflow.sh UI Canvas
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
# Arguments after -- are forwarded to xcodebuild (e.g. signing settings).
groups=()
while [[ $# -gt 0 ]]; do
    if [[ $1 == -- ]]; then shift; break; fi
    groups+=("$1")
    shift
done
if [[ ${#groups[@]} == 0 ]]; then
    groups=(Engine EngineAPI Services Document Library Recipes Canvas UI)
fi
out="build/daily-workflow/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$out"
echo "Logs in $out"
failed=0
for group in "${groups[@]}"; do
    case "$group" in
        Engine)
            suites=(
                CameraGolden AdobeProfileLook AutoTone Color DNGColor Demosaic InCameraBalance RawClipping
                SmallRawWhiteLevel XTransDemosaic NeutralRender Export PreviewExport
                RenderScheduling SessionCache GeometryRender EngineSmoke
            )
            ;;
        EngineAPI) suites=(ExposureAnchor) ;;
        Services) suites=(AdobeProfileReading DNGColorCalibration ExposureShift RawDiagnostics Thumbnails DecodeService) ;;
        Document)
            suites=(
                ExportReading ExportWriter ExportMetadata ExportSizing ExportSettings ExportFields
                ExportPhotoProtection ExportStaging JPEGXLExport FolderAccess FolderScanner
                FolderWatcher ThumbnailPacks SidecarProtection SidecarReadFailure
                SidecarInterruption EmbeddedEdit
            )
            ;;
        Library)
            suites=(
                LightroomCatalog LightroomCensus LightroomDevelop LightroomEdits LightroomImport
                LightroomPhotoXMP LightroomSmartRule LightroomXMPScan MetadataExport
                XMPFieldMapping XMPMerge XMPMetadata XMPPacket XMPUndo VolumeIO RootBookmark
                FolderSignature IndexerStaleRead IndexerThumbnail SidecarLocation ImportSource
                ChangeTracker
            )
            ;;
        Recipes)
            suites=(
                CameraRawSettings LightroomPhotoAdobeProfile LightroomPhotoGeometry
                LightroomPhotoMapping LightroomPresetCrop LightroomPresetMapping
                LightroomPresetReader LightroomPresetRealWorld LightroomPresetRefusal
            )
            ;;
        Canvas) suites=(CanvasController CanvasMetalView CanvasRenderer CoveredEvent) ;;
        UI)
            suites=(
                LibraryGrid LibraryLoupe LibraryCompare LibraryCompareStack CompareActions
                CompareLayout CompareVersions CameraProfileMenu EditRenders ThumbnailLoader StaleResult Export
                ExportVersions BatchExport FolderWatch FolderLibrary LightroomEdits LightroomUndo
                LightroomImportTracking LightroomSetup SidecarReadFailure SidecarSafety Culling
                CullingVersions CullingSources LibraryInteraction LibraryResolution
            )
            ;;
        *) echo "Unknown group $group" >&2; exit 2 ;;
    esac
    scheme="Redlamp$group"
    target="${scheme}Tests"
    if [[ $group == UI ]]; then scheme="$target"; fi
    tests=()
    for suite in "${suites[@]}"; do tests+=("-only-testing:$target/${suite}Tests"); done
    log="$out/$group.log"
    echo "$scheme"
    if ! xcodebuild test -workspace Redlamp.xcworkspace -scheme "$scheme" -configuration Debug \
        -destination "platform=macOS,arch=$(uname -m)" -parallel-testing-enabled NO "$@" "${tests[@]}" >"$log" 2>&1; then
        grep -E 'recorded an issue|: error:|^error:|TEST FAILED' "$log" | tail -12 || true
        failed=1
    fi
    # Xcode can return success for a filter which selected zero tests.
    for suite in "${suites[@]}"; do
        if ! grep -Fq "Suite ${suite}Tests passed" "$log"; then
            echo "No passing result for ${suite}Tests" >&2
            failed=1
        fi
    done
    grep -E 'Test run with|Test .* skipped\.' "$log" || true
    # The reference writer should stay off. Report missing inputs separately
    # from failed assertions instead of calling a partial run complete.
    if grep -F ' skipped.' "$log" | grep -F 'Test ' | grep -Fv 'Test "record goldens"' >/dev/null; then
        echo "Incomplete $group coverage. See $log for skipped tests." >&2
        failed=1
    fi
done
exit "$failed"
