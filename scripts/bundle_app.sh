#!/bin/bash
set -euo pipefail

CONFIG="${1:-debug}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "Building FastCapture ($CONFIG)..."
swift build -c "$CONFIG"

APP_DIR="$ROOT/build/FastCapture.app"
CONTENTS="$APP_DIR/Contents"
MACOS="$CONTENTS/MacOS"
HELPERS="$CONTENTS/Helpers"
RESOURCES="$CONTENTS/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS" "$HELPERS" "$RESOURCES"

cp ".build/$CONFIG/FastCapture" "$MACOS/FastCapture"
cp ".build/$CONFIG/FastCaptureUSBHelper" "$HELPERS/FastCaptureUSBHelper"
chmod 755 "$MACOS/FastCapture" "$HELPERS/FastCaptureUSBHelper"

cat > "$CONTENTS/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>FastCapture</string>
    <key>CFBundleIdentifier</key>
    <string>com.fastcapture.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>FastCapture</string>
    <key>CFBundleDisplayName</key>
    <string>FastCapture</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSCameraUsageDescription</key>
    <string>FastCapture needs access to your capture card to display and record video.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>FastCapture needs access to your capture card audio input to monitor and record game audio.</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
</dict>
</plist>
EOF

echo "Ad-hoc signing app bundle and USB helper..."
codesign --force --sign - "$HELPERS/FastCaptureUSBHelper"
codesign --force --sign - "$APP_DIR"

echo "Built: $APP_DIR"
