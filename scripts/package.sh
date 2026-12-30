#!/bin/bash
# Package the already-built app into a DMG and ZIP for GitHub Releases.
# Set SIMINT_SIGN_IDENTITY before running build.sh if you want a stable signature.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/SimIntMin.app"
DIST="$ROOT/dist"
if [ ! -d "$APP" ]; then echo "REFUSED: build the app first (scripts/build.sh)"; exit 1; fi
/usr/bin/codesign --verify --deep --strict --verbose=1 "$APP"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
ARCH="$(/usr/bin/lipo -archs "$APP/Contents/MacOS/SimIntMin" 2>/dev/null | tr -d ' ')"
rm -rf "$DIST"; mkdir -p "$DIST"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
STAGE="$TMP/凯总同传-$VERSION"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/凯总同传.app"
/usr/bin/xattr -cr "$STAGE/凯总同传.app" 2>/dev/null || true
/usr/bin/codesign --verify --deep --strict --verbose=1 "$STAGE/凯总同传.app"
ln -s /Applications "$STAGE/Applications"
cp "$ROOT/使用说明.md" "$STAGE/使用说明.md"
cp "$ROOT/安装说明.txt" "$STAGE/安装说明.txt"
cp "$ROOT/LICENSE" "$STAGE/LICENSE"
cp "$ROOT/THIRD_PARTY_NOTICES.md" "$STAGE/THIRD_PARTY_NOTICES.md"
if [ -f "$ROOT/README.md" ]; then cp "$ROOT/README.md" "$STAGE/README.md"; fi
DMG="$DIST/凯总同传-${VERSION}-macOS-${ARCH}.dmg"
ZIP="$DIST/凯总同传-${VERSION}-macOS-${ARCH}.zip"
/usr/bin/hdiutil create -volname "凯总同传 $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
/bin/echo "DMG $DMG"
ditto -c -k --sequesterRsrc --keepParent "$STAGE" "$ZIP"
/bin/echo "ZIP $ZIP"
/usr/bin/shasum -a 256 "$DMG" "$ZIP" | tee "$DIST/SHA256SUMS.txt"
ls -lh "$DIST"
