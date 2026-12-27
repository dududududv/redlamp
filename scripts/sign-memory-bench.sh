# Source from the benchmark launchers. Never re-sign the XPC or run a temporary
# identity against the decoder's existing container. Require the same leaf as
# the installed copy when present, even across certificates from the same team.
check_bench_identity() {
    if [[ ! "${BENCH_SIGN_IDENTITY:-}" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        echo "Set BENCH_SIGN_IDENTITY to the SHA-1 of your Apple Development identity." >&2
        return 1
    fi
    local requirement="anchor apple generic and certificate leaf = H\"${BENCH_SIGN_IDENTITY}\""
    local candidate
    for candidate in "$@"; do
        codesign --verify --strict --deep -R="$requirement" "$candidate"
        codesign --verify --strict -R="$requirement" "$candidate/Contents/XPCServices/RedlampDecoder.xpc"
    done
}

prepare_bench() {
    check_bench_identity "$app"
    if [[ -e /Applications/Redlamp.app ]]; then
        check_bench_identity /Applications/Redlamp.app
    fi
    # Direct executable launches bypass Launch Services' LSEnvironment.
    if [[ "$(plutil -extract LSEnvironment.MallocSpaceEfficient raw "$app/Contents/Info.plist" 2>/dev/null || :)" == 1 ]]; then
        export MallocSpaceEfficient=1
    else
        unset MallocSpaceEfficient
    fi
}
