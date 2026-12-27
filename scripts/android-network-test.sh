#!/bin/bash
# Build locally without a device: scripts/android-network-test.sh --build-only
# Run on an otherwise idle, disposable emulator:
#   VOLY_ANDROID_NETWORK_TEST=1 scripts/android-network-test.sh emulator-5554
# Requires macOS, Swift, a JDK and Android SDK platform/build-tools 35.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FIXTURE="$ROOT/scripts/fixtures/android-network"
PACKAGE=dev.voly.netfixture
SERIAL="${1:-}"
if [[ "$SERIAL" != --build-only ]]; then
    if [[ "${VOLY_ANDROID_NETWORK_TEST:-}" != 1 || ! "$SERIAL" =~ ^emulator-[0-9]+$ ]]; then
        echo "Use --build-only, or set VOLY_ANDROID_NETWORK_TEST=1 and pass an emulator serial." >&2
        exit 2
    fi
fi
export ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
ADB="$ANDROID_HOME/platform-tools/adb"
WORK="$(mktemp -d)"
INSTALLED=0
cleanup() {
    if [[ "$INSTALLED" == 1 ]]; then
        "$ADB" -s "$SERIAL" uninstall "$PACKAGE" >/dev/null || echo "Could not remove the network fixture" >&2
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT
"$ROOT/scripts/check-android-agent.sh"
cp -R "$FIXTURE/app" "$WORK/app"
"$ROOT/SampleAppAndroid/gradlew" -p "$WORK/app" --quiet --console=plain assembleDebug
APK="$(find "$WORK/app/build/outputs/apk/debug" -name '*.apk' | head -1)"
[[ -f "$APK" ]]
SWIFT_ARGS=(--package-path "$FIXTURE" --scratch-path "$WORK/swift")
swift build "${SWIFT_ARGS[@]}" --build-tests
if [[ "$SERIAL" == --build-only ]]; then
    echo "Built Android network fixture and host regression tests"
    exit 0
fi

EMULATOR="$("$ADB" -s "$SERIAL" shell getprop ro.kernel.qemu | tr -d '[:space:]')"
[[ "$EMULATOR" == 1 ]] || { echo "A local Android emulator is required." >&2; exit 2; }
if "$ADB" -s "$SERIAL" shell pm path "$PACKAGE" | grep -q '^package:'; then
    echo "The test package is already installed. Use a clean emulator." >&2
    exit 2
fi
"$ADB" -s "$SERIAL" install -t "$APK"
INSTALLED=1
"$ADB" -s "$SERIAL" shell am start -W -n "$PACKAGE/.Main"
export VOLY_NETWORK_SERIAL="$SERIAL" VOLY_NETWORK_ADB="$ADB" VOLY_NETWORK_AGENT="$ROOT/Voly/AndroidAgentPayload"
swift test "${SWIFT_ARGS[@]}" --skip-build
