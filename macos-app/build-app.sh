#!/bin/bash
# Build Universal macOS .app (昭言的猫猫兵团.app) and drag-to-Applications .dmg
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_SRC_DIR="$ROOT_DIR/macos-app"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="昭言的猫猫兵团"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
DMG_PATH="$DIST_DIR/CatLakeOffice-macOS.dmg"

rm -rf "$DIST_DIR"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources/server"

echo "1️⃣  Building macOS AppIcon.icns..."
ICONSET_DIR="$DIST_DIR/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
SRC_ICON="$APP_SRC_DIR/AppIcon-1024.png"
for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$SRC_ICON" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$SRC_ICON" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "2️⃣  Compiling Universal Swift binary (arm64 + x86_64)..."
SWIFT_SRC="$APP_SRC_DIR/CatLakeApp.swift"
OUT_BIN="$APP_BUNDLE/Contents/MacOS/CatLakeOffice"

if swiftc -O -target arm64-apple-macosx12.0 "$SWIFT_SRC" -o "$DIST_DIR/bin_arm64" \
   && swiftc -O -target x86_64-apple-macosx12.0 "$SWIFT_SRC" -o "$DIST_DIR/bin_x86_64"; then
  lipo -create "$DIST_DIR/bin_arm64" "$DIST_DIR/bin_x86_64" -output "$OUT_BIN"
  rm -f "$DIST_DIR/bin_arm64" "$DIST_DIR/bin_x86_64"
  echo "   ✅ Built Universal binary (Apple Silicon + Intel)"
else
  echo "   ℹ️  Falling back to host-architecture Swift binary"
  swiftc -O "$SWIFT_SRC" -o "$OUT_BIN"
fi
chmod +x "$OUT_BIN"

echo "3️⃣  Bundling Info.plist and embedded runtime hub..."
cp "$APP_SRC_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
SRV_DST="$APP_BUNDLE/Contents/Resources/server"
cp "$ROOT_DIR/server.py" "$SRV_DST/"
cp "$ROOT_DIR/mcp_bridge.py" "$SRV_DST/"
cp "$ROOT_DIR/version.json" "$SRV_DST/"
cp -R "$ROOT_DIR/public" "$SRV_DST/"
cp -R "$ROOT_DIR/chrome-extension" "$SRV_DST/"
mkdir -p "$SRV_DST/menubar"
cp -R "$ROOT_DIR/menubar/icons" "$SRV_DST/menubar/"
chmod +x "$SRV_DST/server.py" "$SRV_DST/mcp_bridge.py"

echo "4️⃣  Ad-hoc signing .app bundle..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "5️⃣  Packaging drag-to-Applications DMG..."
DMG_STAGE="$DIST_DIR/dmg-stage"
mkdir -p "$DMG_STAGE"
cp -R "$APP_BUNDLE" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"

hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

rm -rf "$DMG_STAGE"
ls -lh "$DMG_PATH"
echo "✅ Done: $APP_BUNDLE & $DMG_PATH"
