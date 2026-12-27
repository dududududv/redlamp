#!/bin/bash
# B012. Each run owns its private digests. Nothing is copied into the repository's goldens.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd)
runs="$root/build/camera-regression"
usage() {
    echo 'Usage: scripts/camera-regression.sh RUN [--against PREVIOUS_RUN] [--extended [--performance]] [A6700-RIVER.ARW A6700-NIGHT.ARW S5M2X.RW2 [A7M5.ARW A7CR.ARW]]' >&2
    exit 2
}
[[ "${1:-}" =~ ^[A-Za-z0-9_-]+$ ]] || usage
out="$runs/$1"
shift
prior=
if [[ ${1:-} == --against ]]; then
    [[ "${2:-}" =~ ^[A-Za-z0-9_-]+$ ]] || usage
    prior="$runs/$2/results.tsv"
    [[ -s "$prior" ]] || usage
    shift 2
fi
expected=3
measure=0
if [[ ${1:-} == --extended ]]; then
    expected=5
    shift
    if [[ ${1:-} == --performance ]]; then
        measure=1
        shift
    fi
fi
[[ $# == 0 || $# == "$expected" ]] || usage
if [[ $# == 0 ]]; then
    samples="$root/build/sony"
    capture_path() {
        python3 - "$samples/$1/captures.json" "$2" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    print(next(c["raw"] for c in json.load(f)["captures"] if c["key"] == sys.argv[2]))
PY
    }
    panasonic=$(capture_path b009-v24 C05)
    set -- "$samples/public-sources/complete/DK02.ARW" "$samples/public-sources/complete/DK06.ARW" "$panasonic"
    if [[ $expected == 5 ]]; then
        a7m5=$(capture_path selected S04)
        a7cr=$(capture_path selected S06)
        set -- "$@" "$a7m5" "$a7cr"
    fi
fi
for raw in "$@"; do
    [[ -s "$raw" ]] || { echo 'Missing RAW. Supply all required local paths.' >&2; exit 2; }
done
products="$root/build/DerivedData/Build/Products/Release"
if [[ $measure == 1 && ! -x "$products/redlamp" ]]; then
    echo "Build the redlamp Release scheme for --performance" >&2
    exit 2
fi
mkdir -p "$runs"
mkdir "$out"
git -C "$root" rev-parse HEAD > "$out/revision.txt"
shasum -a 256 "$products/RedlampEngine.framework/RedlampEngine" \
    "$products/RedlampKernels.framework/Resources/default.metallib" | cut -d ' ' -f1 > "$out/engine.sha256"
xcrun swiftc -O -target arm64-apple-macos26.0 -F "$products" -I "$products/include" \
    -Xlinker -rpath -Xlinker "$products" "$root/scripts/camera-regression.swift" -o "$out/check"
"$out/check" "$@" | tee "$out/results.tsv" | cut -f1-9
if [[ -n "$prior" ]]; then
    # Compare supported renderings even against a run whose missing-profile checks failed.
    python3 - "$prior" "$out/results.tsv" <<'PY'
import csv, sys

def load(path):
    result = {}
    with open(path) as stream:
        for row in csv.DictReader(stream, delimiter="\t"):
            key = tuple(row[k] for k in ("case", "model", "version", "profile"))
            if key in result:
                raise SystemExit(f"Duplicate result for {key}")
            result[key] = tuple(row[k] for k in ("inputSHA256", "previewSHA256", "exportSHA256"))
    return result

old, new = map(load, sys.argv[1:])
# A future process adds cases. It must keep all 18 baseline cases.
if len(old) < 18 or not old.keys() <= new.keys():
    raise SystemExit("Incomplete or incompatible baseline")
changed = [key for key in old if old[key] != new[key]]
if changed:
    raise SystemExit(f"Input, preview or export changed for {changed}")
print(f"Matched {len(old)} baseline previews and exports")
PY
fi

if [[ $measure == 1 ]]; then
    # Run each workload in a new process, never overlapping quality checks or the other camera.
    for slot in 4 5; do
        raw=${!slot}
        sysctl vm.loadavg >> "$out/load.txt"
        # Mirror the app bundle’s LSEnvironment for the editing workload.
        MallocSpaceEfficient=1 "$out/check" --viewport "$raw" | tee "$out/$slot-viewport.txt"
        /usr/bin/time -l "$products/redlamp" bench --runs 7 "$raw" \
            > "$out/$slot-bench.json" 2> "$out/$slot-time.txt"
        sysctl vm.loadavg >> "$out/load.txt"
    done
fi
