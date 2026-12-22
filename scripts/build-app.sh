#!/usr/bin/env bash
set -euo pipefail

DIST_MODE=0
if [[ "${1:-}" == "--dist" ]]; then
  DIST_MODE=1
elif [[ -n "${1:-}" ]]; then
  echo "Usage: $0 [--dist]" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_DIR="$ROOT/build/LocalTTS.app"
CLI_DEST="$ROOT/build/local-tts-cli"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building LocalTTSApp and LocalTTSCLI (release)"
swift build -c release --product LocalTTSApp
swift build -c release --product LocalTTSCLI

BIN_DIR="$(swift build -c release --show-bin-path)"
APP_BIN="$BIN_DIR/LocalTTSApp"
CLI_BIN="$BIN_DIR/LocalTTSCLI"
if [[ ! -x "$APP_BIN" ]]; then
  echo "ERROR: Built app binary not found at $APP_BIN" >&2
  exit 1
fi
if [[ ! -x "$CLI_BIN" ]]; then
  echo "ERROR: Built CLI binary not found at $CLI_BIN" >&2
  exit 1
fi

echo "==> Packaging no-model $APP_DIR (dist=$DIST_MODE)"
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$APP_BIN" "$MACOS_DIR/LocalTTS"
chmod +x "$MACOS_DIR/LocalTTS"
cp "$CLI_BIN" "$CLI_DEST"
chmod +x "$CLI_DEST"
cp "$ROOT/LICENSE" "$RESOURCES_DIR/LICENSE"
cp "$ROOT/LICENSES.md" "$RESOURCES_DIR/LICENSES.md"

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
  <string>0.2.0</string>
  <key>CFBundleVersion</key>
  <string>2</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
EOF

if [[ "$DIST_MODE" -eq 0 ]]; then
  /usr/libexec/PlistBuddy -c "Add :LocalTTSWorkspacePath string $ROOT" "$CONTENTS_DIR/Info.plist"
else
  if grep -q "LocalTTSWorkspacePath" "$CONTENTS_DIR/Info.plist"; then
    echo "ERROR: LocalTTSWorkspacePath must not appear in --dist Info.plist" >&2
    exit 1
  fi
  if grep -q "/Users/" "$CONTENTS_DIR/Info.plist"; then
    echo "ERROR: Personal /Users/ path found in --dist Info.plist" >&2
    exit 1
  fi
fi

echo "==> Verifying no TTS model files are bundled inside $APP_DIR"
BUNDLED_MODELS="$(find "$APP_DIR" -type f \( -name '*.onnx' -o -name '*.onnx.json' -o -name '*MODEL_CARD*' \) || true)"
if [[ -n "$BUNDLED_MODELS" ]]; then
  echo "ERROR: Unexpected model files found inside $APP_DIR:" >&2
  echo "$BUNDLED_MODELS" >&2
  exit 1
fi
echo "    OK: 0 model files inside app bundle"

echo "==> Ad-hoc signing $APP_DIR"
codesign --force --sign - "$APP_DIR"

echo "==> Built: $APP_DIR (no-model v2, dist=$DIST_MODE) and $CLI_DEST"
