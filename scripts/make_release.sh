#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${1:-1.0.2}"
OUT_DIR="$ROOT_DIR/build/release"
APP_PATH="$ROOT_DIR/build/Shhifter.app"
DMG_STAGING="$OUT_DIR/dmg-staging"
DMG_PATH="$OUT_DIR/Shhifter-${VERSION}-macOS.dmg"
ZIP_PATH="$OUT_DIR/Shhifter-${VERSION}-macOS.zip"
SUMS_PATH="$OUT_DIR/SHA256SUMS.txt"

# Build fresh release app bundle
"$ROOT_DIR/build_app.sh"
codesign --verify --deep --strict "$APP_PATH"

rm -rf "$OUT_DIR"
mkdir -p "$DMG_STAGING"

# 1. Create ZIP archive (preserves symlinks, permissions, and code signature)
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

# 2. Create DMG with drag-to-Applications symlink
cp -R "$APP_PATH" "$DMG_STAGING/Shhifter.app"
ln -s /Applications "$DMG_STAGING/Applications"

hdiutil create \
    -volname "Shhifter ${VERSION}" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDZO \
    "$DMG_PATH" >/dev/null

rm -rf "$DMG_STAGING"

# 3. Generate SHA-256 checksums
(
    cd "$OUT_DIR"
    shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$ZIP_PATH")" > "$SUMS_PATH"
)

echo "Release artifacts ready in $OUT_DIR:"
ls -lh "$OUT_DIR"
cat "$SUMS_PATH"
