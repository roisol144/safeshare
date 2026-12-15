#!/bin/zsh
# Builds SafeShareSpike.app (ad-hoc signed) into ./build
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
APP=build/SafeShareSpike.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/SafeShareSpike "$APP/Contents/MacOS/SafeShareSpike"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.safeshare.spike</string>
  <key>CFBundleName</key><string>SafeShareSpike</string>
  <key>CFBundleExecutable</key><string>SafeShareSpike</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSScreenCaptureUsageDescription</key><string>SafeShare reads the screen on-device to find and cover sensitive text.</string>
</dict></plist>
PLIST
# Sign with the local self-signed certificate if present, so macOS permissions
# (Screen Recording) survive rebuilds. Falls back to ad-hoc signing.
IDENTITY="SafeShare Local Signing"
if security find-identity -p codesigning | grep -q "$IDENTITY"; then
  codesign --force --sign "$IDENTITY" --identifier dev.safeshare.spike "$APP"
else
  echo "warning: '$IDENTITY' not found; ad-hoc signing (permissions reset on every rebuild)"
  codesign --force --sign - --identifier dev.safeshare.spike "$APP"
fi
echo "Built $APP"
