#!/bin/sh
set -eu
cd "$(dirname "$0")"
app="build/Hill Climb Keyboard.app"
mkdir -p "$app/Contents/MacOS"
xcrun swiftc HillClimbKeyboard.swift -o "$app/Contents/MacOS/HillClimbKeyboard"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>HillClimbKeyboard</string>
  <key>CFBundleIdentifier</key><string>io.github.pmn123.HillClimbKeyboard</string>
  <key>CFBundleName</key><string>Hill Climb Keyboard</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
"$app/Contents/MacOS/HillClimbKeyboard" --self-test
