# Local TTS (macOS, Apple Silicon)

A lean, native macOS window app for **100% offline, on-device text-to-speech** on Apple Silicon. Built for quick spoken updates through your earbuds while you work in other apps, and designed to be easy for **Skydive** (or any computer-use agent) to bring forward, paste text, press **Play**, and switch back without losing audio or touching the microphone.

## Key Design Decisions

- **Regular macOS AppKit window** (`LocalTTS.app`, no `LSUIElement`, no background daemon or launch agent).
- **Replaceable engine protocol (`TTSEngine`)**: V1 runs **`piper-tts==1.9.2`** (`OHF-Voice/piper1-gpl`, `GPL-3.0-or-later`) as a one-shot out-of-process CLI subprocess streaming raw Int16 PCM over `stdout` (zero persistent Python/ONNX RAM when idle). `KokoroEnginePlaceholder` occupies the next slot in `EngineRegistry` so Kokoro (`Apache-2.0`) can be added later without touching the UI or audio layer.
- **Offline at runtime**: Passes explicit local `.onnx`/`.onnx.json` paths, rejects non-`espeak`/`text` phonemizers that could trigger resource downloads, sets `HF_HUB_OFFLINE=1` defensively (note: `piper-tts==1.9.2` itself does not inspect `HF_HUB_OFFLINE`; offline operation is enforced by explicit local paths and the phonemizer guard, and verified via kernel `sandbox-exec (deny network*)` during E2E). Idle `LocalTTS.app` opens `0` network sockets (`lsof -i`).
- **Strictly output-only audio & microphone coexistence**: Uses `AVAudioPlayerNode -> mainMixerNode -> outputNode` on macOS's default output device, and `AudioDeviceMonitor.currentOutputDevice()` / `startMonitoringOutput` for live status (never querying input devices during normal app operation). Never references `inputNode`, never opens audio input streams, omits `NSMicrophoneUsageDescription` and `NSAudioCaptureUsageDescription` from `Info.plist`, and tears down `AVAudioEngine` whenever idle or stopped.
- **Background playback**: Uses `ProcessInfo.beginActivity` only while synthesizing/playing so App Nap does not pause audio when you switch back to another app, and releases it immediately on completion or **Stop**.
- **No screen watching or OCR**: Any future background input channel is strictly for deliberate text pushed by Skydive without switching apps (see [`docs/BACKGROUND_CHANNEL.md`](docs/BACKGROUND_CHANNEL.md)).

## Architecture

- [`Sources/LocalTTSCore/`](Sources/LocalTTSCore) — `TTSEngine` protocol, `PiperEngine` (streaming subprocess + `SIGTERM`/`SIGKILL` reaping, card-first license parsing), `KokoroEnginePlaceholder`, `EngineRegistry`, read-only `AudioDeviceMonitor` (`CoreAudio`), output-only `AudioPlaybackController` (`AVAudioEngine`), and `@MainActor PlaybackCoordinator` (off-main-thread stream/audio-session startup).
- [`Sources/LocalTTSUI/`](Sources/LocalTTSUI) — Native AppKit `MainWindowController`, `MenuBuilder`, and `AppDelegate`.
- [`Sources/LocalTTSApp/`](Sources/LocalTTSApp) — `@MainActor` entrypoint packaged into `build/LocalTTS.app`.
- [`Sources/LocalTTSBench/`](Sources/LocalTTSBench) — CLI benchmark and coexistence verification tool (`--synthesize-bench`, `--stop-bench`, `--mic-coexistence`, optional `--no-audio`).
- [`Tests/LocalTTSCoreTests/`](Tests/LocalTTSCoreTests) — 19 unit, integration, UI workflow, shutdown reaping, configuration-change handling, static output-only safety, and microphone coexistence tests.

## Prerequisites

- macOS 14.0+ deployment target (tested only on macOS 27.3 / Apple M4 Max, 48 GiB RAM)
- Xcode 26.2 / Swift 6.2+ (package manifest targets `swift-tools-version: 6.0`)
- Python 3.12 (with `uv` recommended; `python3 -m venv` fallback included)
- Internet access **once** during `scripts/setup.sh` to install `piper-tts` and download voice models

## Setup (Dependencies & Voice Models)

```bash
./scripts/setup.sh
```

This creates a project-local `.venv/` (156 MB on disk) and downloads cleanly licensed English voices plus their upstream `MODEL_CARD` files into `models/piper/` (121 MB on disk):

- **`piper-tts==1.9.2`** (`OHF-Voice/piper1-gpl`) — `GPL-3.0-or-later`
- **`en_US-ljspeech-medium`** *(default)* — 22,050 Hz, 63.5 MB / 60.6 MiB (`MODEL_CARD`: LJ Speech, **public domain**)
- **`en_US-joe-medium`** *(secondary)* — 22,050 Hz, 63.2 MB / 60.3 MiB (`MODEL_CARD`: `OHF-Voice/voice-datasets`, **CC0**, finetuned from `rdh` base listed as CC0 in card)

The setup script finishes with a local synthesis smoke check (`HF_HUB_OFFLINE=1` passed directly to `piper-tts`). Pass `--force` to re-download voices and model cards.

To add more voices later, drop matching `<voice>.onnx` and `<voice>.onnx.json` files (plus optional `<voice>.MODEL_CARD.md`) into `models/piper/` and choose **Playback → Reload Voices** (`⇧⌘R`). See [`LICENSES.md`](LICENSES.md) for verified license details and why voices such as `lessac` and `ryan`/`amy`/`danny`/`kathleen` were intentionally skipped as defaults.

## Build & Run

```bash
# Build release app bundle (build/LocalTTS.app, ad-hoc signed)
./scripts/build-app.sh

# Launch LocalTTS.app (builds automatically if missing; pass --rebuild to force)
./scripts/run-app.sh
```

`LocalTTS.app` records the repository path in `Info.plist` (`LocalTTSWorkspacePath`, written with `PlistBuddy`) so it locates `.venv/` and `models/piper/` even when launched from Finder or Spotlight. To relocate the app independently of this repo, copy the venv and models to:

- `~/Library/Application Support/LocalTTS/venv/bin/piper-tts`
- `~/Library/Application Support/LocalTTS/models/piper/`

Or override discovery with `LOCAL_TTS_PIPER_BIN` and `LOCAL_TTS_MODELS_DIR`.

## Operating `Local TTS` (Skydive / Manual)

1. Activate or open **Local TTS** — the plain-text editor receives keyboard focus automatically.
2. Select all (`⌘A`) and paste (`⌘V`) or type text. Pasted RTF/rich text is stripped to plain text automatically.
3. Adjust **Engine**, **Voice**, or **Speed** (`0.50×`–`2.00×`) if needed (persisted in `UserDefaults`).
4. Press **Play** (`⌘↩`). Clicking **Play** while already speaking cleanly stops the prior utterance and starts the new one.
5. Switch back to your other app — playback continues uninterrupted over macOS's selected default output device.
6. Press **Stop** (`⌘.` or `Esc`) to cancel immediately, or **Clear** (`⌘K`) to wipe the editor and refocus it.

All interactive controls carry accessibility identifiers and labels for computer-use agents: `enginePicker`, `voicePicker`, `speedSlider`, `speedValueLabel`, `ttsTextEditor`, `playButton`, `stopButton`, `clearButton`, `statusLabel`, and `outputDeviceLabel`.

## Verification & Benchmarks

```bash
# Run all 19 Swift tests (NOTE: opens the real microphone briefly if TCC-authorized in this shell)
swift test

# Full E2E check: swift test, app build, Info.plist/codesign checks, idle socket/child checks,
# app-switch survival, clean quit, kernel sandbox-exec (deny network*) offline Piper check,
# and release stop/reap + mic coexistence verification
./scripts/test-e2e.sh

# Full benchmark suite (raw report saved to benchmark-results/latest.txt)
./scripts/benchmark.sh
```

## Measured Performance (2026-12-20, final code)

Raw report: `benchmark-results/latest.txt` (gitignored). Run timestamp: `2026-12-20T20:34:46Z`.

- **Hardware / OS:** Apple M4 Max (16 cores: 12 perf / 4 eff), 48.0 GiB RAM, macOS 27.3 (`26C60`, `arm64`)
- **Voice & Playback:** `en_US-ljspeech-medium` (22,050 Hz) → **`Justin’s AirPods Pro`** (48,000 Hz default output)

### 1. Idle `LocalTTS.app` (15 s settle, 5 samples × 1 s)

| Metric | Measured Value |
| --- | --- |
| CPU | **0.0%** across all 5 samples |
| RSS | **92.11–92.17 MB** |
| Physical Footprint (`footprint`) | **21 MB** |
| Threads | **5** |
| Child processes (`piper-tts`) | **0** |
| Open network sockets (idle app) | **0** |

### 2. Synthesis Latency & Resource Use (Unloaded, `n=1` per cell)

Utterances from `Sources/LocalTTSBench/main.swift`: `short` (11 words), `medium` (42 words), `long` (118 words). `TTFA ms` is time to **first scheduled audio buffer** (after `AVAudioEngine.start()` and first `enqueueInt16PCM`; downstream Bluetooth codec/hardware latency is outside CoreAudio). Because `AVAudioEngine.start()` runs synchronously on the first chunk while Piper keeps synthesizing in parallel, `short` and `medium` utterances often finish synthesizing before the first `enqueueInt16PCM` returns (`TTFA ms` ≈ `Synth ms`). `medium` and `long` audio playback were capped at 8 s in the benchmark harness while measuring full-utterance synthesis. `Piper MiB` / `CPU %` are sampled peaks for the short-lived `piper-tts` child process (`Host MiB` is `LocalTTSBench` RSS).

| Case | Speed | TTFA (ms) | Total Synth (ms) | Audio (s) | RTF | Piper RSS (MiB) | Piper CPU (%) | Host RSS (MiB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `short` (11 w) | 1.00× | 646.6 | 647.0 | 4.04 | 0.160 | 225.1 | 817.8% | 16.0 |
| `short` (11 w) | 1.25× | 509.9 | 510.0 | 3.47 | 0.147 | 228.9 | 824.8% | 16.3 |
| `medium` (42 w) | 1.00× | 498.9 | 499.1 | 15.10 | 0.033 | 270.4 | 882.4% | 17.7 |
| `medium` (42 w) | 1.25× | 457.5 | 457.7 | 13.43 | 0.034 | 265.8 | 865.0% | 17.8 |
| `long` (118 w) | 1.00× | 538.9 | 667.9 | 38.77 | 0.017 | 336.9 | 1060.8% | 18.9 |
| `long` (118 w) | 1.25× | 492.4 | 612.4 | 33.73 | 0.018 | 329.1 | 939.5% | 19.0 |

- **Stop & reap (unloaded):** audio stopped in **34.23 ms**; `piper-tts` child reaped in **57.36 ms** (`engine running: false`, **0** lingering Piper children).
- **Microphone coexistence (single run):** Independent `AVAudioEngine` input tap (TCC-authorized in this shell, format `48000.0 Hz, 1 ch`) received **2 / 41 / 3** buffers (before / during / after playback). Default device stayed `Justin’s AirPods Pro (48000.0 Hz)` before and after; playback engine returned to idle.

### 3. Under Concurrent Load (4K30 `libx264` + 4 GiB RAM Pressure, `n=1` per cell)

Simulated creative load: `/opt/homebrew/bin/ffmpeg` encoding `testsrc2` 3840×2160 @ 30 fps (`libx264 -preset fast -threads 10` → `/dev/null`, measured **570.3%–617.5% CPU**, `1,857,632–1,862,896 KB` ≈ **1.77–1.78 GiB RSS**) plus a Python process holding **~4.01 GiB** touched memory. System snapshot before the TTS pass: `Load Avg: 7.37, 5.57, 5.19`, `CPU usage: 44.53% user, 10.1% sys, 45.44% idle`, `PhysMem: 47G used (5263M wired, 10G compressor), 127M unused`.

| Case | Speed | TTFA (ms) | Total Synth (ms) | Audio (s) | RTF | Piper RSS (MiB) | Piper CPU (%) | Host RSS (MiB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `short` (11 w) | 1.00× | 644.5 | 644.6 | 4.01 | 0.161 | 233.3 | 768.8% | 16.0 |
| `short` (11 w) | 1.25× | 551.8 | 551.9 | 3.49 | 0.158 | 281.7 | 808.6% | 16.4 |
| `medium` (42 w) | 1.00× | 545.5 | 550.2 | 15.59 | 0.035 | 296.4 | 843.7% | 17.8 |
| `medium` (42 w) | 1.25× | 552.1 | 552.2 | 13.28 | 0.042 | 316.2 | 904.2% | 17.8 |
| `long` (118 w) | 1.00× | 525.5 | 865.2 | 39.03 | 0.022 | 389.8 | 1102.0% | 18.2 |
| `long` (118 w) | 1.25× | 528.6 | 918.1 | 33.21 | 0.028 | 321.0 | 946.5% | 18.2 |

- **Stop & reap (under load):** audio stopped in **33.04 ms**; `piper-tts` child reaped in **55.04 ms** (`engine running: false`, **0** lingering Piper children).
- **Observation:** In this single run (with ~45% CPU idle during the load pass), synthesis stayed far faster than real time (`0.022–0.161 RTF`) and `TTFA` remained ~525–645 ms. During the brief synthesis burst (~0.5–0.9 s), `piper-tts` spiked to **~769–1,102% CPU** despite `OMP_NUM_THREADS=4` being set.

## Tested vs. Untested Scenarios & Limitations

### Verified on This Mac
- Setup, local synthesis with kernel network-denied `sandbox-exec -p '(version 1)(allow default)(deny network*)'`, and `0` open network sockets on the **idle** app (`lsof -i`).
- Paste (plain text and RTF stripping), accessibility metadata, Play, Stop, Clear, background survival on simulated `didResignActive` and real app switch to Finder, `PlaybackCoordinator.shutdown()` reaping a live Piper child, and simulated `AVAudioEngineConfigurationChange` handling.
- Single-run output over Bluetooth earbuds (`Justin’s AirPods Pro`, 48,000 Hz) with an independent, already-authorized `AVAudioEngine` input tap (`48000.0 Hz, 1 ch`) continuing to deliver non-zero buffers before, during, and after playback (no audio-glitch/drop-rate or THD measurement was performed).
- Immediate cancellation/reaping of `piper-tts` (audio stop 33–34 ms; child reaped 55–57 ms; 0 lingering children, including large-input cancellation test).
- Concurrent synthetic CPU (`libx264` 4K30) and 4 GiB RAM pressure (`n=1` per cell).

### Not Tested Here / Known Limitations
- **Actual Blender GPU rendering & Adobe Premiere Pro timelines:** Only synthetic CPU (`x264`) and RAM pressure were benchmarked; GPU/VRAM contention and Premiere's live audio I/O engine were not tested.
- **Live Skydive computer-use loop:** Window focus, paste, accessibility identifiers, and background playback were tested via XCTest and LaunchServices, not with the live ChatGPT Skydive desktop agent.
- **Bluetooth HFP/SCO call-mode edge cases:** Coexistence was tested once with an active `AVAudioEngine` input tap while AirPods Pro were default output/input, not during an active Zoom/Teams/FaceTime call or multi-device earbud handoff.
- **Output-device changes mid-playback:** An `AVAudioEngineConfigurationChange` stops playback cleanly and resets state to `Stopped` rather than seamlessly resuming on the new device.
- **Per-utterance Python cold start & CPU burst:** Each Play spawns a fresh `.venv/bin/piper-tts` process (~225–390 MiB transient RSS, ~769–1,102% CPU burst for ~0.5–0.9 s). Idle footprint stays at 21 MB with zero background daemons. If fewer cores are desired during renders, a small Python wrapper can configure ONNX Runtime's `intra_op_num_threads` explicitly.
- **Unbounded in-flight audio buffering:** Because Piper synthesizes far faster than real time (~0.02 RTF), all PCM chunks are currently buffered in memory during playback so Piper exits quickly and releases its ~225–390 MiB RSS. That is ideal for brief updates; pasting hours of text at once would consume substantial RAM.
- **Hard-wrapped newlines:** Single line breaks are preserved and treated by Piper CLI as separate utterances/pauses (useful for bullet lists, slightly choppy for hard-wrapped PDF text).
- **Network check scope & abnormal termination:** Idle `lsof -i` checks cover `LocalTTS.app` at idle (not live packet capture during GUI synthesis), and a forced `kill -9` of the app relies on Piper exiting at its next stdout write (`EPIPE`).
- **macOS 14–26 & signing:** Deployment target is macOS 14.0+, tested only on macOS 27.3. `build/LocalTTS.app` is ad-hoc signed for local use, not notarized.
- **Future features not in V1:** Kokoro runtime and an opt-in deliberate-push background channel are intentionally deferred; see [`docs/BACKGROUND_CHANNEL.md`](docs/BACKGROUND_CHANNEL.md) and [`LICENSES.md`](LICENSES.md).
