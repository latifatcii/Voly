#!/bin/bash
# Build an independent iOS Simulator login screen without Voly imports.
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
variant="$1"
case "$variant" in
    following|forced) ;;
    *) echo "Choose following or forced." >&2; exit 1 ;;
esac
app="$(mktemp -d)/Language.app"
mkdir -p "$app"/{en,tr,ar}.lproj
cp "$root/../ios-network/Info.plist" "$app/Info.plist"
plutil -replace CFBundleIdentifier -string "local.voly.Language.$variant" "$app/Info.plist"
plutil -replace CFBundleExecutable -string Language "$app/Info.plist"
plutil -replace CFBundleName -string "Login $variant" "$app/Info.plist"
plutil -replace UIApplicationSceneManifest.UISceneConfigurations.UIWindowSceneSessionRoleApplication.0.UISceneDelegateClassName -string LoginScene "$app/Info.plist"
plutil -insert CFBundleDevelopmentRegion -string en "$app/Info.plist"
plutil -remove NSAppTransportSecurity "$app/Info.plist"
echo '"login" = "Log in";' > "$app/en.lproj/Localizable.strings"
echo '"login" = "Giriş Yap";' > "$app/tr.lproj/Localizable.strings"
echo '"login" = "تسجيل الدخول";' > "$app/ar.lproj/Localizable.strings"
xcrun --sdk iphonesimulator swiftc -swift-version 6 \
    -target "$(uname -m)-apple-ios17.0-simulator" \
    -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    "$root/main.swift" -o "$app/Language"
codesign --force -s - "$app"
echo "$app"
