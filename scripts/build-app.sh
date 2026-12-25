#!/bin/bash
# Build ProCon2.app: the procon2 binary wrapped in an app bundle so it can be
# double-clicked and gets its own Bluetooth permission. Output: build/ProCon2.app
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release

APP=build/ProCon2.app
STAGE=$(mktemp -d)
mkdir -p "$STAGE/ProCon2.app/Contents/MacOS"
cp .build/release/procon2 "$STAGE/ProCon2.app/Contents/MacOS/ProCon2"
cat > "$STAGE/ProCon2.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>ProCon2</string>
	<key>CFBundleIdentifier</key>
	<string>com.ianhandy.procon2.app</string>
	<key>CFBundleName</key>
	<string>ProCon2</string>
	<key>CFBundleDisplayName</key>
	<string>ProCon2</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.1</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSBluetoothAlwaysUsageDescription</key>
	<string>ProCon2 connects to your Switch 2 Pro Controller over Bluetooth.</string>
</dict>
</plist>
PLIST

# Sign with a development identity when one exists (keeps the Bluetooth
# permission stable across rebuilds), otherwise ad hoc.
# The identity is passed by hash because certificate names can be ambiguous.
IDENTITY=$(security find-identity -v -p codesigning | awk '/"Apple Development: /{print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$STAGE/ProCon2.app"

# Swap the bundle in as a whole so a running copy is never modified in place.
mkdir -p build
if [ -e "$APP" ]; then mv "$APP" "$STAGE/old.app"; fi
mv "$STAGE/ProCon2.app" "$APP"
echo "Built $APP"
