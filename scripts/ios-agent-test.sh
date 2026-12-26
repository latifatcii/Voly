#!/bin/bash
# Run the UIKit and shared model tests without building macOS-only VolyHost
# for the simulator. Xcode's generated package scheme builds all products.
set -euo pipefail
UDID="${1:?usage: scripts/ios-agent-test.sh <booted-simulator-udid>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)/Packages/VolyCore"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cp "$ROOT/Package.swift" "$WORK/"
cat >> "$WORK/Package.swift" <<'SWIFT'

package.products.removeAll { $0.name == "VolyHost" }
package.targets.removeAll { ["VolyHost", "VolyHostTests", "volyctl"].contains($0.name) }
SWIFT
mkdir "$WORK/Sources" "$WORK/Tests"
for TARGET in VolyAgent VolyProtocol VolyModels VolyCodables; do
    cp -R "$ROOT/Sources/$TARGET" "$WORK/Sources/"
done
cp -R "$ROOT/Tests/VolyCoreTests" "$WORK/Tests/"
cd "$WORK"
xcodebuild -scheme VolyCore-Package -destination "platform=iOS Simulator,id=$UDID" \
    -derivedDataPath "${VOLY_IOS_TEST_DATA:-$WORK/DerivedData}" -parallel-testing-enabled NO test
