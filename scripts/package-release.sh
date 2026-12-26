#!/bin/bash
# Build a distributable Voly: a universal Release Voly.app in a DMG with an
# Applications shortcut, written to build/dist/Voly-<version>.dmg.
#
# Usage: scripts/package-release.sh [version]     (default: the app's own version)
#
# Set VOLY_SIGN_IDENTITY to a Developer ID Application identity for release.
# VOLY_NOTARY_PROFILE optionally submits the signed DMG and staples the ticket.
# Local builds stay ad hoc when no identity is specified.
#
# Nothing about the machine it was built on ships in the result: source
# paths are remapped at compile time and the debug symbol table (which
# records build directories) is stripped from the packaged copy.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/build/release"
DIST="$ROOT/build/dist"
APP="$DERIVED/Build/Products/Release/Voly.app"
IDENTITY="${VOLY_SIGN_IDENTITY:--}"
SIGN_ARGS=(--force --sign "$IDENTITY" --options runtime)
if [ "$IDENTITY" != "-" ]; then
    SIGN_ARGS+=(--timestamp)
elif [ -n "${VOLY_NOTARY_PROFILE:-}" ]; then
    echo "Notarization requires VOLY_SIGN_IDENTITY" >&2
    exit 1
fi
VERSION_OVERRIDE=()
if [ -n "${1:-}" ]; then VERSION_OVERRIDE=("MARKETING_VERSION=$1"); fi

echo "== build (Release, universal)"
# A clean products directory, so the embed step can only pick up the Release
# simulator dylibs built right now.
rm -rf "$DERIVED/Build/Products"
mkdir -p "$DERIVED"   # the build's log is written beside it
xcodebuild -project "$ROOT/Voly.xcodeproj" -scheme Voly -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
    ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    "OTHER_SWIFT_FLAGS=\$(inherited) -file-prefix-map $ROOT=Voly" \
    "OTHER_CFLAGS=\$(inherited) -ffile-prefix-map=$ROOT=Voly" \
    ${VERSION_OVERRIDE[@]+"${VERSION_OVERRIDE[@]}"} \
    build >"$DERIVED.log" 2>&1 || { tail -40 "$DERIVED.log"; exit 1; }

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"

echo "== build volyctl (Release, universal)"
CLI_BUILD=(--package-path "$ROOT/Packages/VolyCore" --scratch-path "$DERIVED/cli" -c release
           -Xswiftc -file-prefix-map -Xswiftc "$ROOT=Voly")
CLI_BUILD+=(--arch arm64 --arch x86_64)
swift build "${CLI_BUILD[@]}" --product volyctl >"$DERIVED/cli.log" 2>&1 || { tail -40 "$DERIVED/cli.log"; exit 1; }
CLI="$(swift build "${CLI_BUILD[@]}" --show-bin-path)/volyctl"
for ARCH in arm64 x86_64; do
    lipo -archs "$CLI" | grep -qw "$ARCH" || { echo "volyctl is missing $ARCH" >&2; exit 1; }
done

echo "== stage"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/Voly.app"
ln -s /Applications "$STAGE/Applications"
cp "$CLI" "$STAGE/Voly.app/Contents/MacOS/volyctl"
APP="$STAGE/Voly.app"
for DYLIB in VolyAgent.dylib VolyLaunchBridge.dylib; do
    [ -f "$APP/Contents/Resources/$DYLIB" ] || { echo "missing $DYLIB in the app bundle"; exit 1; }
done
# The Android agent (Voly/AndroidAgentPayload, built by AndroidAgent/build.sh).
ANDROID_AGENT="$(find "$APP/Contents/Resources" -name voly-agent.dex | head -1)"
[ -n "$ANDROID_AGENT" ] || { echo "missing the Android agent (voly-agent.dex) in the app bundle"; exit 1; }
"$ROOT/scripts/check-android-agent.sh" "$(dirname "$ANDROID_AGENT")"

# Strip debug symbol tables (keeping exported symbols, which the dylibs are
# loaded by), then sign again inside-out since stripping invalidates the
# build's signatures.
for BINARY in "$APP/Contents/Resources/VolyAgent.dylib" "$APP/Contents/Resources/VolyLaunchBridge.dylib" "$APP/Contents/MacOS/Voly" "$APP/Contents/MacOS/volyctl"; do
    strip -S -x "$BINARY" 2>/dev/null
done
codesign "${SIGN_ARGS[@]}" "$APP/Contents/MacOS/volyctl" "$APP/Contents/Resources/VolyAgent.dylib" "$APP/Contents/Resources/VolyLaunchBridge.dylib"
codesign "${SIGN_ARGS[@]}" --entitlements "$ROOT/Voly/Voly.entitlements" "$APP"

echo "== verify"
codesign --verify --deep --strict "$APP"
if [ "$IDENTITY" != "-" ]; then
    codesign --verify --strict --all-architectures -R='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$APP"
fi
echo "   version: $VERSION"
echo "   app:     $(lipo -archs "$APP/Contents/MacOS/Voly")"
echo "   CLI:     $(lipo -archs "$APP/Contents/MacOS/volyctl")"
"$ROOT/scripts/audit-test.sh" "$APP/Contents/MacOS/volyctl"
echo "   agent:   $(lipo -archs "$APP/Contents/Resources/VolyAgent.dylib")"
echo "   bridge:  $(lipo -archs "$APP/Contents/Resources/VolyLaunchBridge.dylib")"
echo "   android: agent $(cat "$(dirname "$ANDROID_AGENT")/voly-agent.version")"
LEAKS=$(strings - "$APP/Contents/MacOS/Voly" "$APP/Contents/MacOS/volyctl" "$APP/Contents/Resources/"*.dylib | grep -c "$HOME" || true)
if [ "$LEAKS" != "0" ]; then echo "   warning: $LEAKS strings still contain $HOME"; fi

echo "== package"
mkdir -p "$DIST"
DMG="$DIST/Voly-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -volname "Voly $VERSION" -srcfolder "$STAGE" -format UDZO -ov "$DMG" >/dev/null
if [ "$IDENTITY" != "-" ]; then
    codesign --force --sign "$IDENTITY" --timestamp "$DMG"
    codesign --verify --strict "$DMG"
fi
if [ -n "${VOLY_NOTARY_PROFILE:-}" ]; then
    echo "== notarize"
    xcrun notarytool submit "$DMG" --keychain-profile "$VOLY_NOTARY_PROFILE" --wait --output-format plist >"$DERIVED/notary.plist"
    test "$(plutil -extract status raw "$DERIVED/notary.plist")" = Accepted || { plutil -p "$DERIVED/notary.plist"; exit 1; }
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
fi
hdiutil verify "$DMG" >/dev/null
echo "$DMG"
shasum -a 256 "$DMG" | awk '{print "sha256 " $1}'
