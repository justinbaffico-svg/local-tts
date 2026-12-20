#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

mkdir -p "$ROOT/benchmark-results"
OUT="$ROOT/benchmark-results/latest.txt"

LOAD_FFMPEG_PID=""
LOAD_MEM_PID=""
APP_PID=""

cleanup() {
  if [[ -n "$LOAD_FFMPEG_PID" ]] && kill -0 "$LOAD_FFMPEG_PID" 2>/dev/null; then
    kill -TERM "$LOAD_FFMPEG_PID" 2>/dev/null || true
    wait "$LOAD_FFMPEG_PID" 2>/dev/null || true
  fi
  if [[ -n "$LOAD_MEM_PID" ]] && kill -0 "$LOAD_MEM_PID" 2>/dev/null; then
    kill -TERM "$LOAD_MEM_PID" 2>/dev/null || true
    wait "$LOAD_MEM_PID" 2>/dev/null || true
  fi
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    osascript -e 'tell application "Local TTS" to quit' >/dev/null 2>&1 || true
    sleep 1
    kill -TERM "$APP_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

"$ROOT/scripts/build-app.sh"
swift build -c release --product LocalTTSBench
BENCH_BIN="$(swift build -c release --show-bin-path)/LocalTTSBench"
APP_DIR="$ROOT/build/LocalTTS.app"

exec > >(tee "$OUT") 2>&1

echo "============================================================"
echo "Local TTS Benchmark Report"
echo "Date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "Host: $(sw_vers -productName) $(sw_vers -productVersion) ($(sw_vers -buildVersion)) $(uname -m)"
echo "Chip: $(sysctl -n machdep.cpu.brand_string)"
echo "RAM:  $(python3 -c 'import subprocess; b=int(subprocess.check_output(["sysctl","-n","hw.memsize"])); print(f"{b/1024**3:.1f} GiB")')"
echo "Cores: $(sysctl -n hw.ncpu) (perf: $(sysctl -n hw.perflevel0.logicalcpu 2>/dev/null || echo n/a), eff: $(sysctl -n hw.perflevel1.logicalcpu 2>/dev/null || echo n/a))"
echo "============================================================"
echo ""
echo "=== 1. IDLE APP RESOURCE USAGE (after 15s settle, 5 samples x 1s) ==="
open -a "$APP_DIR"
for _ in $(seq 1 25); do
  APP_PID="$(pgrep -x LocalTTS | head -n 1 || true)"
  [[ -n "$APP_PID" ]] && break
  sleep 0.2
done
if [[ -z "$APP_PID" ]]; then
  echo "ERROR: LocalTTS.app failed to launch"
  exit 1
fi
sleep 15
for i in 1 2 3 4 5; do
  RSS_KB="$(ps -o rss= -p "$APP_PID" | tr -d ' ')"
  RSS_MB="$(python3 -c "print(f'{int($RSS_KB)/1024:.2f}')")"
  CPU_PCT="$(ps -o %cpu= -p "$APP_PID" | tr -d ' ')"
  THREADS="$({ ps -M -p "$APP_PID" 2>/dev/null || true; } | tail -n +2 | wc -l | tr -d ' ')"
  CHILDREN="$({ pgrep -P "$APP_PID" 2>/dev/null || true; } | wc -l | tr -d ' ')"
  SOCKETS="$({ lsof -nP -i -a -p "$APP_PID" 2>/dev/null || true; } | tail -n +2 | wc -l | tr -d ' ')"
  echo "  Sample $i: pid=$APP_PID cpu=${CPU_PCT}% rss=${RSS_MB}MB threads=$THREADS children=$CHILDREN sockets=$SOCKETS"
  if [[ "$i" -lt 5 ]]; then
    sleep 1
  fi
done
if command -v footprint >/dev/null 2>&1; then
  echo "  --- footprint summary ---"
  { footprint -p "$APP_PID" 2>&1 || true; } | head -n 20
fi
osascript -e 'tell application "Local TTS" to quit' >/dev/null 2>&1 || kill -TERM "$APP_PID"
for _ in $(seq 1 25); do
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.2
done
APP_PID=""

echo ""
echo "=== 2. SYNTHESIS LATENCY & RESOURCE USAGE (UNLOADED) ==="
"$BENCH_BIN" --synthesize-bench --stop-bench --mic-coexistence

echo ""
echo "=== 3. CONCURRENT LOAD BENCHMARK (4K30 x264 encode + 4 GiB RAM pressure) ==="
FFMPEG_BIN=""
if [[ -x /opt/homebrew/bin/ffmpeg ]]; then
  FFMPEG_BIN="/opt/homebrew/bin/ffmpeg"
elif command -v ffmpeg >/dev/null 2>&1; then
  FFMPEG_BIN="$(command -v ffmpeg)"
fi
if [[ -n "$FFMPEG_BIN" ]]; then
  "$FFMPEG_BIN" -loglevel error -f lavfi -i testsrc2=size=3840x2160:rate=30 -c:v libx264 -preset fast -threads 10 -f null - &
  LOAD_FFMPEG_PID=$!
else
  echo "  (ffmpeg not found; skipping video encode load)"
fi
python3 -c '
import time
size = 4 * 1024 * 1024 * 1024
buf = bytearray(size)
for i in range(0, size, 4096):
    buf[i] = 1
while True:
    time.sleep(0.5)
' &
LOAD_MEM_PID=$!
sleep 3
if [[ -n "$LOAD_FFMPEG_PID" ]] && ! kill -0 "$LOAD_FFMPEG_PID" 2>/dev/null; then
  echo "  ERROR: ffmpeg load worker ($FFMPEG_BIN) exited prematurely!"
  exit 1
fi
echo "  Load workers started: ffmpeg=$FFMPEG_BIN pid=${LOAD_FFMPEG_PID:-none} mem_pid=$LOAD_MEM_PID"
echo "  --- System CPU snapshot under load ---"
{ top -l 1 -n 0 || true; } | grep -E "CPU usage|PhysMem|Load Avg" || true
if [[ -n "$LOAD_FFMPEG_PID" ]] && kill -0 "$LOAD_FFMPEG_PID" 2>/dev/null; then
  echo "  ffmpeg stats: $(ps -o pid=,%cpu=,rss= -p "$LOAD_FFMPEG_PID")"
fi
if kill -0 "$LOAD_MEM_PID" 2>/dev/null; then
  echo "  mem worker stats: $(ps -o pid=,%cpu=,rss= -p "$LOAD_MEM_PID")"
fi
"$BENCH_BIN" --synthesize-bench --stop-bench
if [[ -n "$LOAD_FFMPEG_PID" ]] && kill -0 "$LOAD_FFMPEG_PID" 2>/dev/null; then
  echo "  ffmpeg stats (end of bench): $(ps -o pid=,%cpu=,rss= -p "$LOAD_FFMPEG_PID")"
fi

if [[ -n "$LOAD_FFMPEG_PID" ]] && kill -0 "$LOAD_FFMPEG_PID" 2>/dev/null; then
  kill -TERM "$LOAD_FFMPEG_PID" 2>/dev/null || true
  wait "$LOAD_FFMPEG_PID" 2>/dev/null || true
  LOAD_FFMPEG_PID=""
fi
if [[ -n "$LOAD_MEM_PID" ]] && kill -0 "$LOAD_MEM_PID" 2>/dev/null; then
  kill -TERM "$LOAD_MEM_PID" 2>/dev/null || true
  wait "$LOAD_MEM_PID" 2>/dev/null || true
  LOAD_MEM_PID=""
fi
echo ""
echo "=== Benchmark Complete (raw saved to $OUT) ==="
