#!/bin/bash
# Assemble Kulak.app from the SwiftPM executable.
#
# The bundle matters for more than tidiness: macOS privacy permissions (microphone,
# system audio, Apple Events) are granted to a signed bundle identity, not to a bare
# binary. Without this, every run would re-prompt or silently fail.
set -euo pipefail

ROOT="$HOME/Developer/Kulak"
CONFIG="${1:-release}"
APP="$ROOT/build/Kulak.app"
BIN="$ROOT/.build/$CONFIG/KulakApp"

echo "=== [1/5] building KulakApp ($CONFIG) ==="
cd "$ROOT"
swift build -c "$CONFIG" --product KulakApp
[ -f "$BIN" ] || { echo "no binary at $BIN"; exit 1; }

echo "=== [2/5] laying out the bundle ==="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Kulak"

VERSION="1.0.0"
BUILD_NUMBER="$(date +%Y%m%d%H%M)"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Kulak</string>
    <key>CFBundleDisplayName</key><string>Kulak</string>
    <key>CFBundleIdentifier</key><string>com.timu.kulak</string>
    <key>CFBundleExecutable</key><string>Kulak</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key><string>14.2</string>

    <!-- Menu bar only: no Dock icon, no app switcher entry. -->
    <key>LSUIElement</key><true/>

    <!-- Every one of these strings is shown to the user in the permission dialog,
         so they say what the app does with the access, not that it "needs" it. -->
    <key>NSMicrophoneUsageDescription</key>
    <string>Kulak records your microphone so your own speech appears in the meeting transcript. The audio stays on this Mac.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>Kulak records the audio coming from your browser so the other participants appear in the transcript. The audio stays on this Mac.</string>
    <key>NSSystemAdministrationUsageDescription</key>
    <string>Kulak captures the audio your meeting is playing.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Kulak reads the title of your Google Meet tab so transcripts are named after the meeting. Declining only costs you the nicer filename.</string>
    <key>NSHumanReadableCopyright</key>
    <string>Local transcription using open-source Whisper.</string>
</dict>
</plist>
PLIST

echo "=== [3/5] icon ==="
ICONSET="$ROOT/build/Kulak.iconset"
rm -rf "$ICONSET"
if swift "$ROOT/Scripts/make_icon.swift" "$ICONSET" >/dev/null 2>&1 && [ -d "$ICONSET" ]; then
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null \
    && echo "  AppIcon.icns built" \
    || echo "  iconutil failed, shipping without an icon"
else
  echo "  icon generation skipped"
fi

echo "=== [4/5] signing ==="
# A stable signing identity keeps the privacy grants across rebuilds. Ad-hoc works
# but its hash changes every build, so macOS treats each build as a new app and
# asks for microphone and audio permission again.
IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
  | grep -Eo '"(Developer ID Application|Apple Development)[^"]*"' | head -1 | tr -d '"')"

ENTITLEMENTS="$ROOT/build/kulak.entitlements"
cat > "$ENTITLEMENTS" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.device.audio-input</key><true/>
    <key>com.apple.security.automation.apple-events</key><true/>
</dict>
</plist>
ENT

if [ -n "$IDENTITY" ]; then
  echo "  signing with: $IDENTITY"
  codesign --force --deep --options runtime \
    --entitlements "$ENTITLEMENTS" \
    --sign "$IDENTITY" "$APP"
else
  echo "  no Developer ID found, signing ad-hoc"
  echo "  NOTE: macOS will re-ask for microphone and audio permission after each rebuild."
  codesign --force --deep --entitlements "$ENTITLEMENTS" --sign - "$APP"
fi

echo "=== [5/5] verifying ==="
codesign --verify --verbose=2 "$APP" 2>&1 | sed 's/^/  /'
echo "  bundle id: $(defaults read "$APP/Contents/Info.plist" CFBundleIdentifier)"
echo "  LSUIElement: $(defaults read "$APP/Contents/Info.plist" LSUIElement)"
echo "  size: $(du -sh "$APP" | cut -f1)"
echo ""
echo "built $APP"
echo "run it with:  open '$APP'"
