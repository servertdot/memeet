#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="MeMeet"
BUNDLE_DIR="$ROOT_DIR/build/${APP_NAME}.app"
CONTENTS="$BUNDLE_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"

if [ ! -f "$ROOT_DIR/lib/libtinyasr.a" ]; then
  echo "lib/libtinyasr.a missing, building tinyasr first..."
  "$ROOT_DIR/scripts/build-tinyasr.sh"
fi

if [ ! -f "$ROOT_DIR/models/en-ru-uk.tzf" ]; then
  echo "models/en-ru-uk.tzf missing, downloading models first..."
  "$ROOT_DIR/scripts/download-models.sh"
fi

if [ ! -f "$ROOT_DIR/Sources/MeMeet/Resources/AppIcon.icns" ] && [ -f "$ROOT_DIR/Resources/AppIcon-source.png" ]; then
  echo "AppIcon.icns missing, generating from Resources/AppIcon-source.png..."
  swift "$ROOT_DIR/scripts/generate-icon.swift"
fi

echo "Building MeMeet (release)..."
(cd "$ROOT_DIR" && swift build -c release)
BIN_DIR="$(cd "$ROOT_DIR" && swift build -c release --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"

rm -rf "$BUNDLE_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR/models"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
if [ -f "$ROOT_DIR/Sources/MeMeet/Resources/AppIcon.icns" ]; then
  cp "$ROOT_DIR/Sources/MeMeet/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi
if [ -d "$BIN_DIR/MeMeet_MeMeet.bundle" ]; then
  cp -R "$BIN_DIR/MeMeet_MeMeet.bundle" "$RESOURCES_DIR/"
fi
cp "$ROOT_DIR/models/"*.{tzf,onnx,tpar,bin} "$RESOURCES_DIR/models/" 2>/dev/null || true
if [ -d "$ROOT_DIR/models/diarization" ]; then
  cp -R "$ROOT_DIR/models/diarization" "$RESOURCES_DIR/models/"
fi
if [ -d "$ROOT_DIR/models/semantic" ]; then
  cp -R "$ROOT_DIR/models/semantic" "$RESOURCES_DIR/models/"
fi

APP_VERSION="${MEMEET_VERSION:-0.4.0}"
APP_BUILD="${MEMEET_BUILD_NUMBER:-1}"

cat > "$CONTENTS/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>MeMeet</string>
    <key>CFBundleIdentifier</key>
    <string>com.servertdot.memeet</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MeMeet</string>
    <key>CFBundleDisplayName</key>
    <string>MeMeet</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>MeMeet uses the microphone for local voice dictation and meeting transcription with tinyasr.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>MeMeet uses system audio to transcribe remote speakers during meetings.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Strictly optional: only used if you enable Vision Fallback in Settings so the voice agent can inspect complex custom UIs when macOS Accessibility cannot.</string>
</dict>
</plist>
EOF

SIGN_ID="${MEMEET_SIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')"
fi
if [ -n "$SIGN_ID" ]; then
  echo "Signing $BUNDLE_DIR with: $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" "$BUNDLE_DIR"
else
  echo "No Apple Development identity found; ad-hoc codesigning $BUNDLE_DIR..."
  codesign --force --deep --sign - "$BUNDLE_DIR"
fi

echo "Built app bundle: $BUNDLE_DIR"
echo "Run with: open \"$BUNDLE_DIR\""
