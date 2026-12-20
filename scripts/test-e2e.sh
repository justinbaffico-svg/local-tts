#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_DIR="$ROOT/build/LocalTTS.app"
PLIST="$APP_DIR/Contents/Info.plist"
APP_PID=""

cleanup() {
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    osascript -e 'tell application "Local TTS" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
      kill -0 "$APP_PID" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$APP_PID" 2>/dev/null; then
      kill -TERM "$APP_PID" 2>/dev/null || true
      sleep 0.5
    fi
  fi
}
trap cleanup EXIT

echo "==> 1. Running swift test"
TEST_OUT="$(swift test 2>&1 | tee /dev/stderr)"
if grep -qE "skipped|SKIPPED" <<<"$TEST_OUT"; then
  echo "WARNING: Check above test output for any skipped tests."
fi

echo "==> 2. Building LocalTTS.app"
"$ROOT/scripts/build-app.sh"

echo "==> 3. Checking Info.plist invariants"
for forbidden in LSUIElement NSMicrophoneUsageDescription NSAudioCaptureUsageDescription; do
  if /usr/libexec/PlistBuddy -c "Print :$forbidden" "$PLIST" >/dev/null 2>&1; then
    echo "ERROR: Forbidden key '$forbidden' found in $PLIST" >&2
    exit 1
  fi
done
echo "    OK: no LSUIElement, NSMicrophoneUsageDescription, or NSAudioCaptureUsageDescription"

echo "==> 4. Verifying code signature"
codesign --verify --deep --strict "$APP_DIR"
echo "    OK: ad-hoc signature verified"

echo "==> 5. Launching LocalTTS.app and checking idle invariants"
if pgrep -x LocalTTS >/dev/null 2>&1; then
  echo "    Stopping pre-existing LocalTTS instance first"
  osascript -e 'tell application "Local TTS" to quit' >/dev/null 2>&1 || pkill -x LocalTTS || true
  sleep 1
fi
open -a "$APP_DIR"
for _ in $(seq 1 25); do
  APP_PID="$(pgrep -x LocalTTS | head -n 1 || true)"
  [[ -n "$APP_PID" ]] && break
  sleep 0.2
done
if [[ -z "$APP_PID" ]]; then
  echo "ERROR: LocalTTS.app failed to start" >&2
  exit 1
fi
sleep 2
echo "    Running PID: $APP_PID"

# Verify zero open network sockets (IPv4/IPv6)
SOCKETS="$(lsof -nP -i -a -p "$APP_PID" 2>/dev/null | tail -n +2 || true)"
if [[ -n "$SOCKETS" ]]; then
  echo "ERROR: Unexpected open network sockets for LocalTTS:" >&2
  echo "$SOCKETS" >&2
  exit 1
fi
echo "    OK: 0 network sockets open"

# Verify zero child piper processes at idle
PIPER_CHILDREN="$(pgrep -P "$APP_PID" 2>/dev/null || true)"
if [[ -n "$PIPER_CHILDREN" ]]; then
  echo "ERROR: Unexpected child processes at idle: $PIPER_CHILDREN" >&2
  exit 1
fi
echo "    OK: 0 child processes at idle"

# Verify app stays running when switching focus to Finder
echo "==> 6. Switching focus to Finder and verifying LocalTTS stays alive"
open -a Finder
sleep 1
if ! kill -0 "$APP_PID" 2>/dev/null; then
  echo "ERROR: LocalTTS exited when Finder was brought forward" >&2
  exit 1
fi
echo "    OK: LocalTTS remained alive in background"

echo "==> 7. Quitting LocalTTS cleanly"
osascript -e 'tell application "Local TTS" to quit' >/dev/null 2>&1 || kill -TERM "$APP_PID"
for _ in $(seq 1 25); do
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.2
done
if kill -0 "$APP_PID" 2>/dev/null; then
  echo "ERROR: LocalTTS did not quit cleanly" >&2
  exit 1
fi
APP_PID=""

LEFTOVER_PIPER="$(pgrep -f "$ROOT/.venv/bin/piper-tts" 2>/dev/null || true)"
if [[ -n "$LEFTOVER_PIPER" ]]; then
  echo "ERROR: Lingering piper-tts processes found: $LEFTOVER_PIPER" >&2
  exit 1
fi
echo "    OK: clean shutdown, 0 lingering LocalTTS or piper-tts processes"

echo "==> 8. Verifying kernel network-denied offline synthesis"
OFFLINE_BYTES="$(printf "Kernel offline check.\n" | sandbox-exec -p '(version 1)(allow default)(deny network*)' "$ROOT/.venv/bin/piper-tts" -m "$ROOT/models/piper/en_US-ljspeech-medium.onnx" --output-raw | wc -c | tr -d ' ')" || OFFLINE_BYTES=0
echo "    Offline sandbox PCM bytes: $OFFLINE_BYTES"
if [[ -z "$OFFLINE_BYTES" || "$OFFLINE_BYTES" -le 0 ]]; then
  echo "ERROR: Kernel network-denied Piper synthesis failed." >&2
  exit 1
fi

echo "==> 9. Running release LocalTTSBench stop + mic coexistence checks"
swift build -c release --product LocalTTSBench
BENCH_BIN="$(swift build -c release --show-bin-path)/LocalTTSBench"
BENCH_OUT="$("$BENCH_BIN" --stop-bench --mic-coexistence 2>&1 | tee /dev/stderr)"
if grep -q "MIC CAPTURE SKIPPED" <<<"$BENCH_OUT"; then
  echo "WARNING: MIC CAPTURE SKIPPED (TCC microphone permission not authorized in this shell)."
fi

echo "==> E2E verification PASSED."
