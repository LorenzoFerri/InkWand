#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="InkWandServer"
APP_BUNDLE="${APP_NAME}.app"
DEST_APP="/Applications/${APP_BUNDLE}"

echo "==> Building (release)..."
swift build -c release --product InkWandServer

echo "==> Creating ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
cp ".build/release/${APP_NAME}" "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"

cat > "$APP_BUNDLE/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>InkWandServer</string>
    <key>CFBundleIdentifier</key>
    <string>app.inkwand.server</string>
    <key>CFBundleName</key>
    <string>InkWandServer</string>
    <key>CFBundleDisplayName</key>
    <string>InkWand Server</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSInputMonitoringUsageDescription</key>
    <string>InkWand posts tablet input events so your iPad can act as a pressure-sensitive drawing tablet.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>InkWand mirrors this Mac's screen to your iPad when graphics-screen mode is active.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>InkWand uses the local network so iPads can discover and connect to this Mac.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_inkwand._tcp</string>
    </array>
</dict>
</plist>
PLIST

echo "==> Codesigning..."
# A Development identity gives TCC (Screen Recording) a stable identity across
# rebuilds. Ad-hoc signing changes the cdhash on every build and silently
# invalidates the granted permission.
SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}')"
if [ -n "$SIGN_IDENTITY" ]; then
    codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
    codesign --force --deep --sign - "$APP_BUNDLE"
fi

echo "==> Installing to /Applications..."
rm -rf "$DEST_APP"
cp -R "$APP_BUNDLE" "$DEST_APP"

echo "==> Launching..."
pkill -x "$APP_NAME" >/dev/null 2>&1 || true
open "$DEST_APP"

echo "Done. ${APP_BUNDLE} installed to /Applications and launched."
