#!/bin/bash
# Build in a fresh directory, independent of all Voly targets and packages.
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
port="${VOLY_TEST_PORT:-53173}"
if ! [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
    echo "VOLY_TEST_PORT must be an integer between 1 and 65535" >&2
    exit 1
fi
app="$(mktemp -d)/EarlyNetwork.app"
mkdir "$app"
cp "$root/Info.plist" "$app/Info.plist"
plutil -insert LoopbackPort -integer "$port" "$app/Info.plist"
if [[ "${VOLY_TEST_FORCE_LIGHT:-0}" == 1 ]]; then
    plutil -insert FixtureForceLight -bool true "$app/Info.plist"
fi
if [[ "${VOLY_TEST_BULK:-0}" == 1 ]]; then
    plutil -insert FixtureBulk -bool true "$app/Info.plist"
fi
xcrun --sdk iphonesimulator swiftc -swift-version 6 \
    -target "$(uname -m)-apple-ios17.0-simulator" \
    -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    "$root/main.swift" -o "$app/EarlyNetwork"
codesign --force -s - "$app"
echo "$app"
