#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT/build/LocalTTS.app"

if [[ "${1:-}" == "--rebuild" || ! -d "$APP_DIR" ]]; then
  "$ROOT/scripts/build-app.sh"
fi

open -a "$APP_DIR"
