#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_DIR="$ROOT/build/LocalTTS.app"
CLI_BIN="$ROOT/build/local-tts-cli"
PLIST="$APP_DIR/Contents/Info.plist"
APP_PID=""
EMPTY_MODELS_DIR=""
TMP_INBOX_DIR=""
STARTUP_STATE_FILE=""
TEST_PREFS_SUITE="com.localtts.e2e.$$"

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
  if [[ -n "$EMPTY_MODELS_DIR" && -d "$EMPTY_MODELS_DIR" ]]; then
    rm -rf "$EMPTY_MODELS_DIR"
  fi
  if [[ -n "$TMP_INBOX_DIR" && -d "$TMP_INBOX_DIR" ]]; then
    rm -rf "$TMP_INBOX_DIR"
  fi
  if [[ -n "$STARTUP_STATE_FILE" && -f "$STARTUP_STATE_FILE" ]]; then
    rm -f "$STARTUP_STATE_FILE"
  fi
  defaults delete "$TEST_PREFS_SUITE" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "==> 1. Running swift test"
TEST_OUT="$(swift test 2>&1 | tee /dev/stderr)"
if grep -qE "skipped|SKIPPED" <<<"$TEST_OUT"; then
  echo "WARNING: Check above test output for any skipped tests."
fi

echo "==> 2. Building no-model LocalTTS.app and local-tts-cli"
"$ROOT/scripts/build-app.sh"

echo "==> 3. Checking no-model bundle, git-tracked files, and Info.plist invariants"
BUNDLED_MODELS="$(find "$APP_DIR" -type f \( -name '*.onnx' -o -name '*.onnx.json' -o -name '*MODEL_CARD*' \) || true)"
if [[ -n "$BUNDLED_MODELS" ]]; then
  echo "ERROR: Unexpected model files bundled in $APP_DIR: $BUNDLED_MODELS" >&2
  exit 1
fi
TRACKED_MODELS="$(git ls-files | grep -E '\.onnx$|\.onnx\.json$|MODEL_CARD' || true)"
if [[ -n "$TRACKED_MODELS" ]]; then
  echo "ERROR: Unexpected model files tracked in git: $TRACKED_MODELS" >&2
  exit 1
fi
for forbidden in LSUIElement NSMicrophoneUsageDescription NSAudioCaptureUsageDescription; do
  if /usr/libexec/PlistBuddy -c "Print :$forbidden" "$PLIST" >/dev/null 2>&1; then
    echo "ERROR: Forbidden key '$forbidden' found in $PLIST" >&2
    exit 1
  fi
done
if [[ ! -f "$APP_DIR/Contents/Resources/LICENSE" ]]; then
  echo "ERROR: Missing MIT LICENSE inside $APP_DIR/Contents/Resources/" >&2
  exit 1
fi
echo "    OK: 0 bundled models, 0 tracked models, LICENSE bundled, no forbidden Info.plist keys"

echo "==> 4. Verifying code signature"
codesign --verify --deep --strict "$APP_DIR"
echo "    OK: ad-hoc signature verified"

echo "==> 5. Testing clean no-model launch invariants (0 sockets, 0 child processes)"
if pgrep -x LocalTTS >/dev/null 2>&1; then
  echo "    Stopping pre-existing LocalTTS instance first"
  osascript -e 'tell application "Local TTS" to quit' >/dev/null 2>&1 || pkill -x LocalTTS || true
  sleep 1
fi
EMPTY_MODELS_DIR="$(mktemp -d "${TMPDIR:-/tmp}/localtts-nomodel.XXXXXX")"
STARTUP_STATE_FILE="$(mktemp "${TMPDIR:-/tmp}/localtts-startup.XXXXXX")"
LOCAL_TTS_PREFS_SUITE="$TEST_PREFS_SUITE" \
LOCAL_TTS_NO_WORKSPACE_MODELS=1 \
LOCAL_TTS_EXCLUSIVE_MODELS_DIR=1 \
LOCAL_TTS_MODELS_DIR="$EMPTY_MODELS_DIR" \
LOCAL_TTS_STARTUP_STATE_FILE="$STARTUP_STATE_FILE" \
"$APP_DIR/Contents/MacOS/LocalTTS" >/dev/null 2>&1 &
APP_PID=$!
for _ in $(seq 1 25); do
  [[ -s "$STARTUP_STATE_FILE" ]] && break
  sleep 0.2
done
sleep 1
if ! kill -0 "$APP_PID" 2>/dev/null; then
  echo "ERROR: LocalTTS exited unexpectedly during no-model startup" >&2
  exit 1
fi
if [[ ! -s "$STARTUP_STATE_FILE" ]]; then
  echo "ERROR: No startup state snapshot was written during isolated no-model launch" >&2
  exit 1
fi
python3 - "$STARTUP_STATE_FILE" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
expected = {"needsModelSetup": True, "voiceCount": 0, "onboardingVisible": True, "inboxActive": False}
for key, want in expected.items():
    got = state.get(key)
    if got != want:
        raise SystemExit(f"ERROR: startup state {key}={got!r}, expected {want!r} (full={state!r})")
print(f"    OK: isolated startup state verified: {state}")
PY
SOCKETS="$(lsof -nP -i -a -p "$APP_PID" 2>/dev/null | tail -n +2 || true)"
if [[ -n "$SOCKETS" ]]; then
  echo "ERROR: Unexpected network sockets during no-model startup:" >&2
  echo "$SOCKETS" >&2
  exit 1
fi
CHILDREN="$(pgrep -P "$APP_PID" 2>/dev/null || true)"
if [[ -n "$CHILDREN" ]]; then
  echo "ERROR: Unexpected child processes during no-model startup: $CHILDREN" >&2
  exit 1
fi
echo "    OK: no-model startup stayed alive with 0 sockets and 0 child processes"
kill -TERM "$APP_PID" 2>/dev/null || true
for _ in $(seq 1 25); do
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.2
done
if kill -0 "$APP_PID" 2>/dev/null; then
  echo "ERROR: LocalTTS did not exit cleanly after no-model test" >&2
  exit 1
fi
APP_PID=""

echo "==> 6. Launching LocalTTS.app via LaunchServices, switching to Finder, and quitting cleanly"
open -a "$APP_DIR"
for _ in $(seq 1 25); do
  APP_PID="$(pgrep -x LocalTTS | head -n 1 || true)"
  [[ -n "$APP_PID" ]] && break
  sleep 0.2
done
if [[ -z "$APP_PID" ]]; then
  echo "ERROR: LocalTTS.app failed to start via LaunchServices" >&2
  exit 1
fi
sleep 2
SOCKETS="$(lsof -nP -i -a -p "$APP_PID" 2>/dev/null | tail -n +2 || true)"
if [[ -n "$SOCKETS" ]]; then
  echo "ERROR: Unexpected open network sockets for LocalTTS: $SOCKETS" >&2
  exit 1
fi
open -a Finder
sleep 1
if ! kill -0 "$APP_PID" 2>/dev/null; then
  echo "ERROR: LocalTTS exited when Finder was brought forward" >&2
  exit 1
fi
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
echo "    OK: LaunchServices lifecycle, background survival, and clean shutdown verified"

echo "==> 7. Verifying local-tts-cli info and atomic temp-inbox write"
"$CLI_BIN" info
TMP_INBOX_DIR="$(mktemp -d "${TMPDIR:-/tmp}/localtts-inbox.XXXXXX")"
"$CLI_BIN" speak "Inbox smoke check" --speed 1.2 --queue --inbox "$TMP_INBOX_DIR"
"$CLI_BIN" status thinking --inbox "$TMP_INBOX_DIR"
"$CLI_BIN" status clear --inbox "$TMP_INBOX_DIR"
JSON_COUNT="$(find "$TMP_INBOX_DIR" -maxdepth 1 -type f -name '*.json' | wc -l | tr -d ' ')"
if [[ "$JSON_COUNT" -ne 3 ]]; then
  echo "ERROR: Expected 3 atomic inbox JSON files, found $JSON_COUNT" >&2
  exit 1
fi
echo "    OK: local-tts-cli wrote 3 atomic inbox command files"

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
