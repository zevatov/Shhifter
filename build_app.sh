#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT_DIR"

echo "Building Shhifter (release)..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/LiquidMixer"
APP_BUNDLE="$ROOT_DIR/build/Shhifter.app"
LEGACY_BUNDLE="$ROOT_DIR/build/LiquidMixer.app"
APPEX_BUNDLE="$APP_BUNDLE/Contents/PlugIns/LiquidMixerControl.appex"

rm -rf "$APP_BUNDLE" "$LEGACY_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"
mkdir -p "$APPEX_BUNDLE/Contents/MacOS"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/LiquidMixer"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

if [ -d "$ROOT_DIR/Resources/Shhifter.icon" ]; then
    echo "Compiling Icon Composer layered icon (Shhifter.icon)..."
    xcrun actool "$ROOT_DIR/Resources/Shhifter.icon" \
        --compile "$APP_BUNDLE/Contents/Resources" \
        --output-format human-readable-text \
        --warnings --errors \
        --app-icon Shhifter \
        --include-all-app-icons \
        --enable-on-demand-resources NO \
        --development-region en \
        --target-device mac \
        --minimum-deployment-target 26.0 \
        --platform macosx \
        --output-partial-info-plist "$ROOT_DIR/build/assetcatalog_generated_info.plist"
fi

echo "Building Control Center WidgetKit Extension..."
SDK_PATH="$(xcrun --show-sdk-path)"
swiftc -O \
    -parse-as-library \
    -target arm64-apple-macosx26.0 \
    -sdk "$SDK_PATH" \
    -application-extension \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -framework WidgetKit \
    -framework AppIntents \
    -framework SwiftUI \
    -framework AppKit \
    "$ROOT_DIR/Sources/LiquidMixerControl/LiquidMixerControlExtension.swift" \
    -o "$APPEX_BUNDLE/Contents/MacOS/LiquidMixerControl"

cp "$ROOT_DIR/Resources/ControlExtension-Info.plist" "$APPEX_BUNDLE/Contents/Info.plist"

SIGN_IDENTITY="${SIGN_IDENTITY:-C3E55852E51C522D6A11EC34F15A8C43E01F75CA}"
if [ "$SIGN_IDENTITY" != "-" ] && ! security find-identity -v -p codesigning | grep -q "$SIGN_IDENTITY"; then
    SIGN_IDENTITY="-"
fi

echo "Signing with identity: $SIGN_IDENTITY"
codesign --force --sign "$SIGN_IDENTITY" --entitlements "$ROOT_DIR/Resources/ControlExtension.entitlements" --identifier com.liquidmixer.app.ControlExtension "$APPEX_BUNDLE"
codesign --force --sign "$SIGN_IDENTITY" --identifier com.liquidmixer.app "$APP_BUNDLE"

# Register the WidgetKit extension with pluginkit so Control Center discovers it immediately.
pluginkit -a "$APPEX_BUNDLE" 2>/dev/null || true

# Refresh LaunchServices / Finder icon cache for the rebuilt app bundle.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_BUNDLE" 2>/dev/null || true
touch "$APP_BUNDLE"

echo "Built app bundle at: $APP_BUNDLE"
