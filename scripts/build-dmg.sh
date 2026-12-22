#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VERSION="0.2.0"
APP_DIR="$ROOT/build/LocalTTS.app"
CLI_BIN="$ROOT/build/local-tts-cli"
DMG_PATH="$ROOT/build/LocalTTS-${VERSION}-macOS-arm64.dmg"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/localtts-dmg.XXXXXX")"

cleanup() {
  if [[ -d "$STAGE_DIR" ]]; then
    rm -rf "$STAGE_DIR"
  fi
}
trap cleanup EXIT

"$ROOT/scripts/build-app.sh" --dist

echo "==> Staging DMG contents"
ditto "$APP_DIR" "$STAGE_DIR/LocalTTS.app"
ln -s /Applications "$STAGE_DIR/Applications"
cp "$CLI_BIN" "$STAGE_DIR/local-tts-cli"
chmod +x "$STAGE_DIR/local-tts-cli"
cp "$ROOT/LICENSE" "$STAGE_DIR/LICENSE"

cat > "$STAGE_DIR/Quick Setup.txt" <<'EOF'
Local TTS v0.2.0 — macOS Apple Silicon (No-Model Build)
=======================================================

1. Install the app
   Drag LocalTTS.app into Applications.

2. First launch (ad-hoc signed build)
   This build is ad-hoc signed rather than Apple Developer notarized.
   On first launch, macOS Gatekeeper may warn that the app cannot be verified:
   - Right-click (or Control-click) LocalTTS.app -> Open -> Open, OR
   - Run in Terminal:
       xattr -cr /Applications/LocalTTS.app

3. Install the external offline Piper engine (GPL-3.0-or-later)
   LocalTTS invokes piper-tts out-of-process and bundles no voice models:
       python3 -m venv "$HOME/Library/Application Support/LocalTTS/venv"
       "$HOME/Library/Application Support/LocalTTS/venv/bin/pip" install piper-tts==1.9.2

4. Add a voice model (stored outside LocalTTS.app)
   Launch Local TTS, review the separate-model notice, and open
   Voices & Models (Shift+Cmd+V) to:
   - Download one of the 10 curated English Piper voices, OR
   - Pick a common preset / paste a Hugging Face link, OR
   - Link or import an existing local .onnx + .onnx.json pair.

   Browse English Piper voices:
   https://huggingface.co/rhasspy/piper-voices/tree/main/en

   Search Hugging Face for Piper models:
   https://huggingface.co/models?search=piper

5. Optional agent CLI (opt-in background inbox)
   To let Skydive or scripts speak without switching apps, install the CLI:
       sudo cp local-tts-cli /usr/local/bin/
   Then enable Background Input in Settings (Cmd+,) and send text with:
       local-tts-cli speak "Build finished." --speed 1.2 --queue

Links
- Website:        https://localtts.baffico.me/
- Project page:   https://baffico.me/projects/local-tts/
- Source & notes: https://github.com/justinbaffico-svg/local-tts
EOF

echo "==> Verifying DMG staging invariants"
STAGED_MODELS="$(find "$STAGE_DIR" -type f \( -name '*.onnx' -o -name '*.onnx.json' -o -name '*MODEL_CARD*' \) || true)"
if [[ -n "$STAGED_MODELS" ]]; then
  echo "ERROR: Unexpected model files found in DMG staging: $STAGED_MODELS" >&2
  exit 1
fi
if grep -q "LocalTTSWorkspacePath" "$STAGE_DIR/LocalTTS.app/Contents/Info.plist"; then
  echo "ERROR: LocalTTSWorkspacePath leaked into DMG Info.plist" >&2
  exit 1
fi
if grep -q "/Users/" "$STAGE_DIR/LocalTTS.app/Contents/Info.plist"; then
  echo "ERROR: Personal /Users/ path leaked into DMG Info.plist" >&2
  exit 1
fi
echo "    OK: 0 model files and 0 personal paths in staged app"

echo "==> Creating compressed DMG at $DMG_PATH"
rm -f "$DMG_PATH"
hdiutil create -volname "Local TTS ${VERSION}" -srcfolder "$STAGE_DIR" -ov -format UDZO "$DMG_PATH"
hdiutil verify "$DMG_PATH"

echo "==> DMG ready"
ls -lh "$DMG_PATH"
shasum -a 256 "$DMG_PATH"
stat -f "%z bytes" "$DMG_PATH"
