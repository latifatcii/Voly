#!/bin/bash
# Build on a logged-in Mac. See README.md for the isolated fixture setup.
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
dest="$root/build/focus-regression"
mkdir -p "$dest"
if [[ "${1:-}" != --no-build ]]; then
    options=(--package-path "$root/Packages/VolyCore" --scratch-path "$dest/harnessHost")
    swift build "${options[@]}" --target VolyHost -j 6
    modules=$(swift build "${options[@]}" --show-bin-path)
    sources=()
    while IFS= read -r -d '' source; do sources+=("$source"); done < <(
        find "$root/Voly/VolyApp" -name '*.swift' ! -name 'VolyApp.swift' -print0
    )
    # Mirror the macOS app target's language and concurrency settings.
    xcrun swiftc -whole-module-optimization -Onone -sdk "$(xcrun --sdk macosx --show-sdk-path)" -swift-version 5 \
        -enable-bare-slash-regex -enable-upcoming-feature DisableOutwardActorInference \
        -enable-upcoming-feature InferSendableFromCaptures -enable-upcoming-feature GlobalActorIsolatedTypesUsability \
        -enable-upcoming-feature MemberImportVisibility -enable-upcoming-feature InferIsolatedConformances \
        -enable-upcoming-feature NonisolatedNonsendingByDefault \
        -default-isolation MainActor -target "$(uname -m)-apple-macosx14.0" -D DEBUG \
        -I "$modules" "$root/scripts/fixtures/inspector-focus/InspectorFocus.swift" \
        "${sources[@]}" "$modules"/*.o -o "$dest/InspectorFocus"
    if [[ "${1:-}" == --build-only ]]; then exit 0; fi
else
    shift
fi

# Use no existing bridge state. Disable the diagnostics fixture's automatic
# picking opt-out; this test explicitly exercises picking.
export VOLY_SCRIPTED_RUN=1 NSUnbufferedIO=YES
unset VOLY_DIAGNOSTICS_TESTS VOLY_SCRIPTED_HOVER
support=$(mktemp -d "${TMPDIR:-/tmp}/voly-focus.XXXXXXXX")
trap 'rm -rf "$support"' EXIT
export VOLY_SUPPORT_DIRECTORY="$support"
"$dest/InspectorFocus" "$@"
