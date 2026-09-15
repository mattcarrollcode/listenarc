#!/bin/bash
# Build, sign and install the on-device benchmark.
#
# Bundle ID note: we reuse the EXISTING `com.matthewcarroll.kincrew` provisioning
# profile because (a) it already includes this device, (b) that app is NOT
# installed on the phone, so nothing is overwritten, and (c) it needs no new App
# ID on the developer account. Uninstall with:
#   xcrun devicectl device uninstall app --device <id> com.matthewcarroll.kincrew
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
BENCH="$(cd "$ROOT/.." && pwd)"
BUNDLE_ID="com.matthewcarroll.kincrew"
PROFILE="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/8e1fce24-c5fa-4c62-9442-2c09932cb105.mobileprovision"
IDENTITY="Apple Development: 7158882+mattcarrollcode@users.noreply.github.com (J57G65ZFY3)"
EPISODE="${EPISODE:-p1-matt-tommy}"

APP="$ROOT/build/DeviceBench.app"
rm -rf "$ROOT/build"; mkdir -p "$APP"

SDK=$(xcrun --sdk iphoneos --show-sdk-path)
echo "==> compiling"
xcrun --sdk iphoneos swiftc -O \
  -sdk "$SDK" -target arm64-apple-ios26.0 \
  "$BENCH/analyze/Sources/analyze/Schema.swift" \
  "$BENCH/analyze/Sources/analyze/Chunking.swift" \
  "$ROOT/Sources/Audio.swift" \
  "$ROOT/Sources/main.swift" \
  -o "$APP/DeviceBench"

echo "==> staging resources ($EPISODE)"
cp "$BENCH/data/audio/$EPISODE/episode.mp3" "$APP/episode.mp3"
cp "$BENCH/data/transcripts/$EPISODE.json"  "$APP/transcript.json"
cp "$PROFILE" "$APP/embedded.mobileprovision"

cat > "$APP/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>DeviceBench</string>
  <key>CFBundleDisplayName</key><string>DeviceBench</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>DeviceBench</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>MinimumOSVersion</key><string>26.0</string>
  <key>UIDeviceFamily</key><array><integer>1</integer></array>
  <key>UILaunchScreen</key><dict/>
  <key>UIApplicationSceneManifest</key>
  <dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
  <key>UISupportedInterfaceOrientations</key>
  <array><string>UIInterfaceOrientationPortrait</string></array>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Benchmarks on-device transcription of a bundled audio file.</string>
</dict></plist>
PLIST

echo "==> entitlements from profile"
security cms -D -i "$PROFILE" > "$ROOT/build/profile.plist"
/usr/libexec/PlistBuddy -x -c 'Print :Entitlements' "$ROOT/build/profile.plist" > "$ROOT/build/ent.plist"

echo "==> signing"
codesign --force --sign "$IDENTITY" --entitlements "$ROOT/build/ent.plist" \
  --generate-entitlement-der --timestamp=none "$APP"
codesign -dv "$APP" 2>&1 | head -5
