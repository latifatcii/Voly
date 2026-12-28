#!/bin/bash
# Real AppKit controls in an offscreen panel, deterministic in-memory transport.
# Run on a logged-in Mac with the project's Xcode selected. No Simulator, device,
# network traffic, GUI scripting permission, or installed Voly instance needed.
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
fixture="$root/scripts/fixtures/network-panel"
dest="$root/build/network-panel"
mkdir -p "$dest"
options=(--package-path "$root/Packages/VolyCore" --scratch-path "$dest/Host")
swift build "${options[@]}" --target VolyHost
modules=$(swift build "${options[@]}" --show-bin-path)
cd "$root/Voly/VolyApp/Inspector/SherlockShell"
xcrun swiftc -j6 -sdk "$(xcrun --sdk macosx --show-sdk-path)" -swift-version 6 -default-isolation MainActor -target "$(uname -m)-apple-macosx14.0" \
    -I "$modules" "$fixture/PanelTests.swift" Network*.swift ../Theme/VolyTheme.swift \
    "$modules"/*.o -o "$dest/PanelTests"
# Keep even the harness's transient UI state outside Voly's application preferences.
export NSUnbufferedIO=YES
ulimit -c 0
"$dest/PanelTests" "$dest"
