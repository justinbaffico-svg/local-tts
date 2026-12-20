#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_DIR="$ROOT/build/LocalTTS.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building LocalTTSApp (release)"
swift build -c release --product LocalTTSApp

BIN_PATH="$(swift build -c release --show-bin-path)/LocalTTSApp"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "ERROR: Built binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "==> Packaging $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/LocalTTS"
chmod +x "$MACOS_DIR/LocalTTS"

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>Local TTS</string>
  <key>CFBundleDisplayName</key>
  <string>Local TTS</string>
  <key>CFBundleIdentifier</key>
  <string>com.localtts.app</string>
  <key>CFBundleExecutable</key>
  <string>LocalTTS</string>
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
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
EOF
/usr/libexec/PlistBuddy -c "Add :LocalTTSWorkspacePath string $ROOT" "$CONTENTS_DIR/Info.plist"

echo "==> Ad-hoc signing $APP_DIR"
codesign --force --sign - "$APP_DIR"

echo "==> Built: $APP_DIR"
