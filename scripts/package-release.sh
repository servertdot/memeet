#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RAW_VERSION="${1:-0.1.0}"
VERSION="${RAW_VERSION#v}"
ARCH="$(uname -m)"

APP_NAME="MeMeet"
BUNDLE_DIR="$ROOT_DIR/build/${APP_NAME}.app"
RELEASE_DIR="$ROOT_DIR/build/release"
STAGING_DIR="$ROOT_DIR/build/dmg-staging"

DMG_NAME="${APP_NAME}-${VERSION}-${ARCH}.dmg"
ZIP_NAME="${APP_NAME}-${VERSION}-${ARCH}.zip"
DMG_PATH="$RELEASE_DIR/$DMG_NAME"
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"

# Default to ad-hoc signing ("-") for public macOS distribution (users clear quarantine via xattr -cr)
SIGN_IDENTITY="${MEMEET_SIGN_IDENTITY:--}"

echo "==> Building ${APP_NAME}.app v${VERSION} (${ARCH}) with sign identity: ${SIGN_IDENTITY}"
MEMEET_VERSION="$VERSION" MEMEET_SIGN_IDENTITY="$SIGN_IDENTITY" "$ROOT_DIR/scripts/bundle-app.sh"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$BUNDLE_DIR"

rm -rf "$RELEASE_DIR" "$STAGING_DIR"
mkdir -p "$RELEASE_DIR" "$STAGING_DIR"

echo "==> Staging DMG contents..."
ditto "$BUNDLE_DIR" "$STAGING_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGING_DIR/Applications"
if [ -f "$ROOT_DIR/Sources/MeMeet/Resources/AppIcon.icns" ]; then
  cp "$ROOT_DIR/Sources/MeMeet/Resources/AppIcon.icns" "$STAGING_DIR/.VolumeIcon.icns"
  if command -v SetFile >/dev/null 2>&1; then
    SetFile -c icnC "$STAGING_DIR/.VolumeIcon.icns"
    SetFile -a C "$STAGING_DIR"
  fi
fi

echo "==> Creating DMG: $DMG_PATH"
hdiutil create \
  -volname "${APP_NAME} ${VERSION}" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

echo "==> Creating ZIP: $ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$BUNDLE_DIR" "$ZIP_PATH"

rm -rf "$STAGING_DIR"

echo "==> Writing SHA256 checksums..."
(cd "$RELEASE_DIR" && shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt)

echo ""
echo "Release artifacts ready in: $RELEASE_DIR"
ls -lh "$RELEASE_DIR"
cat "$RELEASE_DIR/SHA256SUMS.txt"
