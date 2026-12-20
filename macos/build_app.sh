#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_ROOT="$PROJECT_ROOT/dist/build"
APP="$PROJECT_ROOT/dist/Assistant.app"
DMG="$PROJECT_ROOT/dist/Assistant.dmg"

rm -rf "$BUILD_ROOT" "$APP" "$DMG"

# ── Build the Swift app ──────────────────────────────────────────────────
swift build --package-path "$SCRIPT_DIR" \
  --configuration release \
  --scratch-path "$BUILD_ROOT/swift"

# ── Assemble the .app bundle ─────────────────────────────────────────────
mkdir -p "$APP/Contents/MacOS"
cp "$BUILD_ROOT/swift/release/PersonalAssistant" \
  "$APP/Contents/MacOS/PersonalAssistant"
cp "$SCRIPT_DIR/Info.plist" "$APP/Contents/Info.plist"
chmod +x "$APP/Contents/MacOS/PersonalAssistant"

# ── Sign ─────────────────────────────────────────────────────────────────
codesign --force --sign - "$APP"
codesign --verify --strict --verbose=2 "$APP"

# ── DMG ──────────────────────────────────────────────────────────────────
STAGING="$BUILD_ROOT/dmg"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
hdiutil create \
  -volname "Assistant" \
  -srcfolder "$STAGING" \
  -ov \
  -format UDZO \
  "$DMG"

printf 'Created app: %s\nCreated installer: %s\n' "$APP" "$DMG"
