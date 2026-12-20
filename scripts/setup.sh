#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

FORCE=0
if [[ "${1:-}" == "--force" ]]; then
  FORCE=1
fi

PIPER_VERSION="1.9.2"
VENV_DIR="$ROOT/.venv"
MODELS_DIR="$ROOT/models/piper"
VOICES=("en_US-ljspeech-medium" "en_US-joe-medium")
MODEL_CARD_BASE="https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US"

echo "==> Setting up Python virtual environment in $VENV_DIR"
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
  if command -v uv >/dev/null 2>&1; then
    uv venv --python 3.12 "$VENV_DIR"
  else
    python3 -m venv "$VENV_DIR"
  fi
fi

echo "==> Installing piper-tts==$PIPER_VERSION"
if command -v uv >/dev/null 2>&1; then
  uv pip install --python "$VENV_DIR/bin/python" "piper-tts==$PIPER_VERSION"
else
  "$VENV_DIR/bin/pip" install --upgrade pip
  "$VENV_DIR/bin/pip" install "piper-tts==$PIPER_VERSION"
fi

echo "==> Preparing model directory $MODELS_DIR"
mkdir -p "$MODELS_DIR"

MISSING_VOICES=()
for voice in "${VOICES[@]}"; do
  if [[ "$FORCE" -eq 1 || ! -s "$MODELS_DIR/$voice.onnx" || ! -s "$MODELS_DIR/$voice.onnx.json" ]]; then
    MISSING_VOICES+=("$voice")
  else
    echo "    Skipping already-present voice: $voice"
  fi
done

if [[ ${#MISSING_VOICES[@]} -gt 0 ]]; then
  echo "==> Downloading voices: ${MISSING_VOICES[*]}"
  "$VENV_DIR/bin/python" -m piper_tts.download_voices --data-dir "$MODELS_DIR" "${MISSING_VOICES[@]}"
fi

for voice in "${VOICES[@]}"; do
  speaker="${voice#en_US-}"
  speaker="${speaker%-medium}"
  card_path="$MODELS_DIR/$voice.MODEL_CARD.md"
  if [[ "$FORCE" -eq 1 || ! -s "$card_path" ]]; then
    echo "==> Fetching MODEL_CARD for $voice"
    curl -fsSL "$MODEL_CARD_BASE/$speaker/medium/MODEL_CARD" -o "$card_path"
  else
    echo "    Skipping already-present MODEL_CARD: $voice.MODEL_CARD.md"
  fi
done

echo "==> Verifying Piper version"
"$VENV_DIR/bin/piper-tts" --version

echo "==> Running offline synthesis smoke check"
BYTES="$(printf "Setup ready.\n" | HF_HUB_OFFLINE=1 "$VENV_DIR/bin/piper-tts" -m "$MODELS_DIR/en_US-ljspeech-medium.onnx" --output-raw | wc -c | tr -d ' ')" || BYTES=0
echo "    Synthesized PCM bytes: $BYTES"
if [[ -z "$BYTES" || "$BYTES" -le 0 ]]; then
  echo "ERROR: Offline Piper smoke check produced 0 bytes." >&2
  exit 1
fi

echo "==> Setup complete."
