#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/MusaWalker.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RES="$CONTENTS/Resources"
BUNDLE_ID="${BUNDLE_ID:-com.pybird.musa-walker}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

rm -rf "$APP"
mkdir -p "$MACOS" "$RES/parts"

cp "$ROOT/assets/parts"/part_*.png "$RES/parts/"
cp "$ROOT/assets/musa_menubar.png" "$RES/"
cp "$ROOT/assets/MusaIcon.icns" "$RES/"

cat > "$CONTENTS/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>MusaWalker</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>Musa Walker</string>
    <key>CFBundleDisplayName</key>
    <string>Musa Walker</string>
    <key>CFBundleIconFile</key>
    <string>MusaIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.2</string>
    <key>CFBundleVersion</key>
    <string>4</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <false/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Listen to voice-agent audio locally so Musa lip-syncs in real time during calls.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Listen locally for the "Hey Musa" wake word when Always-On Wake Word is enabled.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Recognize the "Hey Musa" wake word on-device to start a Muse voice call.</string>
</dict>
</plist>
PLIST

swiftc -O \
    -framework AppKit \
    -framework QuartzCore \
    -framework CoreAudio \
    -framework ScreenCaptureKit \
    -framework AVFoundation \
    -framework Speech \
    -framework CoreMedia \
    -framework Network \
    "$ROOT/src/Config.swift" \
    "$ROOT/src/MuseOnlyRule.swift" \
    "$ROOT/src/StatusAccess.swift" \
    "$ROOT/src/VoiceMonitor.swift" \
    "$ROOT/src/WakeWordListener.swift" \
    "$ROOT/src/FleetSync.swift" \
    "$ROOT/src/MusaStageView.swift" \
    "$ROOT/src/AppDelegate.swift" \
    "$ROOT/src/main.swift" \
    -o "$MACOS/MusaWalker"

codesign --force --deep --sign "$SIGN_IDENTITY" "$APP"
echo "Built & signed: $APP"
