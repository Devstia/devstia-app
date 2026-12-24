#!/bin/bash
# build-app.sh — compile main.swift and assemble Devstia.app.
# (The disk image is embedded later by build-vm.sh.)
set -euo pipefail
cd "$(dirname "$0")"

APP=Devstia.app
VFKIT_URL="https://github.com/crc-org/vfkit/releases/download/v0.6.4/vfkit"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Devstia</string>
    <key>CFBundleDisplayName</key><string>Devstia</string>
    <key>CFBundleIdentifier</key><string>com.devstia.app</string>
    <key>CFBundleExecutable</key><string>Devstia</string>
    <key>CFBundleIconFile</key><string>dev_pw.icns</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

echo "==> icon"
cp ../images/dev_pw.icns "$APP/Contents/Resources/dev_pw.icns"

echo "==> swiftc"
swiftc -O main.swift -o "$APP/Contents/MacOS/Devstia"

echo "==> vfkit"
if [ ! -x ./vfkit ]; then
  curl -fL -o vfkit "$VFKIT_URL"
  chmod +x vfkit
fi
cat > vfkit.entitlements <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.virtualization</key><true/>
</dict>
</plist>
ENT
cp ./vfkit "$APP/Contents/Resources/vfkit"
codesign --force --entitlements vfkit.entitlements --sign - "$APP/Contents/Resources/vfkit"

echo "==> sign (ad-hoc)"
codesign --force --sign - "$APP"

echo "==> done: $APP"
