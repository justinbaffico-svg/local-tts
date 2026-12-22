# Local TTS (macOS, Apple Silicon)

**Website:** [localtts.baffico.me](https://localtts.baffico.me/) · **Portfolio:** [baffico.me/projects/local-tts/](https://baffico.me/projects/local-tts/) · **Download:** [LocalTTS-0.2.0-macOS-arm64.dmg](https://github.com/justinbaffico-svg/local-tts/releases/latest)

A lean, native macOS window app (**v0.2.0**, no-model package) for **100% offline, on-device text-to-speech** on Apple Silicon. Built for quick spoken updates through your earbuds while you work in other apps, and designed to be easy for **Skydive** (or any computer-use agent) or a user to paste/open text, press **Play**, adjust speed live, and switch back without losing audio or touching the microphone.

> **No bundled models:** `build/LocalTTS.app` and this repository contain **zero** TTS model weights or configs. Managed user models live outside the app bundle at `~/Library/Application Support/LocalTTS/models/piper/` (or a custom folder outside any `.app` bundle). On first start, the app guides you to acknowledge separate model terms and then download a voice, inspect a Hugging Face link, link an existing local `.onnx` model in place, or import/copy model files manually.

## Key Design Decisions

- **Regular macOS AppKit window** (`LocalTTS.app`, no `LSUIElement`, no background daemon or launch agent).
- **Replaceable engine protocol (`TTSEngine`)**: Runs **`piper-tts==1.9.2`** (`OHF-Voice/piper1-gpl`, `GPL-3.0-or-later`) as a one-shot out-of-process CLI subprocess streaming raw Int16 PCM over `stdout` (zero persistent Python/ONNX RAM when idle). `KokoroEnginePlaceholder` occupies the next slot in `EngineRegistry` so Kokoro (`Apache-2.0`) can be evaluated later without touching the UI or audio layer.
- **No-model packaging & separate-model acknowledgment**: `scripts/build-app.sh` verifies `0` `.onnx`, `.onnx.json`, or `*MODEL_CARD*` files inside `build/LocalTTS.app`. First-start and pre-download notices state plainly that LocalTTS is a local interface and that end users obtain voice models separately under each model's own license and dataset lineage. **Acknowledging the notice does not resolve, transfer, or waive any developer or distributor legal obligations, and is not legal advice.**
- **Offline at runtime**: Passes explicit local `.onnx`/`.onnx.json` paths, rejects non-`espeak`/`text` phonemizers that could trigger resource downloads, sets `HF_HUB_OFFLINE=1` defensively (note: `piper-tts==1.9.2` itself does not inspect `HF_HUB_OFFLINE`; offline operation is enforced by explicit local paths and the phonemizer guard, and verified via kernel `sandbox-exec (deny network*)` during E2E). LocalTTS only contacts a network host (`huggingface.co`) when you explicitly start a download, inspect a Hugging Face link, or click **Online Sample**.
- **Strictly output-only audio & microphone coexistence**: Uses `AVAudioPlayerNode -> AVAudioUnitTimePitch -> mainMixerNode -> outputNode` on macOS's default output device, and `AudioDeviceMonitor.currentOutputDevice()` / `startMonitoringOutput` for live status. Never references `inputNode`, never opens audio input streams, omits `NSMicrophoneUsageDescription` and `NSAudioCaptureUsageDescription` from `Info.plist`, and tears down `AVAudioEngine` whenever idle or stopped.
- **Consumer-first playback**: Paste or open `.txt`, `.md`, or `.rtf` files (stripped to plain text) or drag-and-drop, **Pause / Resume**, genuinely **live speed changes** (`0.50×`–`2.00×`) via `AVAudioUnitTimePitch` without re-synthesis, UTF-16 **reading-position highlighting**, sentence/clause segmentation with **3-segment bounded lookahead**, **output-device change auto-recovery** (200 ms debounce, 2-in-5s retry cap, opt-out in Settings), and actionable error banners with recovery buttons.
- **Background playback**: Uses `ProcessInfo.beginActivity` only while synthesizing/playing so App Nap does not pause audio when you switch back to another app, and releases it immediately on completion or **Stop**.
- **Opt-in deliberate local background inbox (no OCR / no screen watching)**: Disabled by default. When enabled in **Settings**, watches a user-selected `0700` folder with kernel `kqueue` (`O_EVTONLY`) for atomic JSON commands written deliberately by an agent or `build/local-tts-cli`. Zero OCR, zero screen monitoring, zero Accessibility scraping, zero clipboard polling, and zero listening network ports.
- **Explicit thinking-status bloop**: Silent unless an affirmative `thinking` signal is received (via the inbox/CLI or API). Plays a brief soft two-tone pulse while thinking is explicitly active, and stops synchronously before speech begins.

## Architecture

- [`Sources/LocalTTSCore/`](Sources/LocalTTSCore)
  - Playback & engines: `TTSEngine.swift`, `TextSegmenter.swift`, `PiperEngine.swift`, `AudioPlaybackController.swift`, `AudioDeviceMonitor.swift`, `PlaybackCoordinator.swift`.
  - Settings, models & acquisition: `AppSettings.swift`, `VoiceCatalog.swift` (10 curated English Piper voices, offline static metadata), `LocalModelImporter.swift` (validation, atomic copy import, directory diagnostics, manual fallback text), `HuggingFaceModelResolver.swift` (HTTPS `huggingface.co` inspection with zero code execution), `VoiceManager.swift` (acknowledgment-gated download, progress, cancel, retry, remove/unlink, sample playback).
  - Background channel, status & wiring: `BackgroundInboxChannel.swift`, `StatusBloopController.swift`, `LocalTTSServices.swift`.
- [`Sources/LocalTTSCLI/`](Sources/LocalTTSCLI) — `local-tts-cli` (`speak`, `status thinking|idle|clear`, `info`) for deliberate atomic inbox commands.
- [`Sources/LocalTTSUI/`](Sources/LocalTTSUI) — Native AppKit `MainWindowController`, `OnboardingWindowController`, `VoiceCatalogWindowController` (3 tabs: **Curated Voices**, **Hugging Face Link**, **Local Files & Manual Setup**), `SettingsWindowController`, `MenuBuilder`, and `AppDelegate`.
- [`Sources/LocalTTSApp/`](Sources/LocalTTSApp) — `@MainActor` entrypoint packaged into `build/LocalTTS.app`.
- [`Sources/LocalTTSBench/`](Sources/LocalTTSBench) — CLI benchmark and coexistence verification tool (`--synthesize-bench`, `--stop-bench`, `--mic-coexistence`, optional `--no-audio`).
- [`scripts/`](scripts) — `build-app.sh` (supports `--dist`), `build-dmg.sh`, `run-app.sh`, `setup.sh`, `test-e2e.sh`, and `benchmark.sh`.
- [`site/`](site) & [`wrangler.jsonc`](wrangler.jsonc) — Standalone glassmorphic product website deployed to [localtts.baffico.me](https://localtts.baffico.me/) via Cloudflare Workers Assets.
- [`Tests/LocalTTSCoreTests/`](Tests/LocalTTSCoreTests) — XCTest suites covering playback enhancements (`AVAudioUnitTimePitch`, Pause/Resume, highlighting, lookahead, output recovery), UI workflows, onboarding/catalog/HF/local-files/Settings/VoiceOver accessibility audits, reactive settings and linked-model visibility regressions, `VoiceCatalogAndChannelTests` (all network mocked), shutdown reaping, static output-only safety, and microphone coexistence.

## First Start & Voice Model Acquisition

LocalTTS ships without a bundled voice model. After building and launching, choose any of three paths (all external to `LocalTTS.app`):

1. **Curated Voices** (`Voices & Models → Curated Voices`, **⇧⌘V**):
   - Offline metadata for 10 English Piper voices documented by `OHF-Voice/piper1-gpl` (`docs/COMMERCIAL_USE.md`) as usable commercially, with source, license, fine-tune lineage, exact byte size from `rhasspy/piper-voices`, and attribution notes.
   - Downloads require ticking the separate-model acknowledgment checkbox first, show live progress, and support cancel, retry, and removal.
   - Clicking **Preview** speaks locally if installed; clicking **Online Sample** explicitly fetches the upstream sample MP3 from `huggingface.co` (nothing is fetched while browsing); **Source Page** opens the voice's upstream Hugging Face folder in your browser.
   - See [`LICENSES.md`](LICENSES.md) for primary-source license verification, hashes, lineage caveats, and excluded voices (such as `lessac`, `ryan`, `amy`, `danny`, and `kathleen-low`).
2. **Hugging Face Link** (`Voices & Models → Hugging Face Link`):
   - Paste an `https://huggingface.co/...` link to a direct `.onnx` file, a `/tree/` folder, or an unambiguous single-voice repo root, or pick one from the pre-populated **Common Piper voice links** dropdown (fills the link field offline without downloading).
   - Browse/search links (also available as in-app buttons in **Hugging Face Link** and **Local Files & Manual Setup**):
     - [English Piper voices (`rhasspy/piper-voices/tree/main/en`)](https://huggingface.co/rhasspy/piper-voices/tree/main/en)
     - [All languages (`rhasspy/piper-voices/tree/main`)](https://huggingface.co/rhasspy/piper-voices/tree/main)
     - [Hugging Face search for Piper models (`huggingface.co/models?search=piper`)](https://huggingface.co/models?search=piper)
   - Validates config compatibility (`audio.sample_rate`, `espeak`/`text` phonemizer, non-empty `phoneme_id_map`) and displays source, license, lineage, file size, and warnings **without downloading `.onnx` weights or executing any downloaded model code**.
   - Rejects non-`huggingface.co` URLs, ambiguous multi-voice folders, and non-Piper repos with actionable error messages. Downloading requires deliberate acknowledgment + click for the inspected link.
3. **Local Files & Manual Setup** (`Voices & Models → Local Files & Manual Setup`):
   - Required files: `<voice>.onnx`, matching `<voice>.onnx.json`, and optional `<voice>.MODEL_CARD.md` (or `MODEL_CARD`).
   - Managed folder: `~/Library/Application Support/LocalTTS/models/piper/` (or your custom folder outside any `.app` bundle, or `LOCAL_TTS_MODELS_DIR`).
   - Choose **Link Existing Model** (registers files in place; requires `<voice>.onnx.json` directly beside `<voice>.onnx`; nothing is copied) or **Import (Copy)** (atomically copies validated files into the managed folder). Includes directory diagnostics to detect missing configs, missing required Piper fields, bad JSON, oversized configs, unsupported phonemizers, or symlinks/non-regular entries inside the managed folder.

## Prerequisites & Development Setup

- macOS 14.0+ deployment target (tested only on macOS 27.3 / Apple M4 Max, 48 GiB RAM)
- Xcode 26.2 / Swift 6.2+ (package manifest targets `swift-tools-version: 6.0`)
- Python 3.12 (with `uv` recommended; `python3 -m venv` fallback included)

For running local synthesis tests, benchmarks, and `LocalTTS.app` against a dev Python environment:

```bash
# Optional dev setup (installs .venv/ with piper-tts==1.9.2 and downloads
# gitignored dev-only models en_US-ljspeech-medium & en_US-joe-medium into models/piper/)
./scripts/setup.sh
```

> **Note:** `scripts/setup.sh` populates gitignored local workspace folders (`.venv/` and `models/piper/`) for development and E2E testing only. `build/LocalTTS.app` never bundles those models (`build/LocalTTS.app/Contents/Resources/` contains only `LICENSE` and `LICENSES.md`). If redistributing `build/local-tts-cli`, include `LICENSE` alongside it. To force a clean isolated no-model launch inside this dev repo, pass `LOCAL_TTS_NO_WORKSPACE_MODELS=1 LOCAL_TTS_EXCLUSIVE_MODELS_DIR=1 LOCAL_TTS_MODELS_DIR=<empty-dir>` (and optionally `LOCAL_TTS_PREFS_SUITE=<temp-suite>`).

## Build & Run

```bash
# Build release no-model app bundle (build/LocalTTS.app) and CLI (build/local-tts-cli)
./scripts/build-app.sh

# Build distributable DMG without LocalTTSWorkspacePath (build/LocalTTS-0.2.0-macOS-arm64.dmg)
./scripts/build-dmg.sh

# Launch LocalTTS.app (builds automatically if missing; pass --rebuild to force)
./scripts/run-app.sh
```

`LocalTTS.app` records the repository path in `Info.plist` (`LocalTTSWorkspacePath`, written with `PlistBuddy`) so it locates `.venv/bin/piper-tts` (and, unless `LOCAL_TTS_NO_WORKSPACE_MODELS=1`, dev `models/piper/`). For standalone use outside this repo, place the Piper venv and user models at:

- `~/Library/Application Support/LocalTTS/venv/bin/piper-tts`
- `~/Library/Application Support/LocalTTS/models/piper/`

Or override discovery and the managed install folder with `LOCAL_TTS_PIPER_BIN` and `LOCAL_TTS_MODELS_DIR` (add `LOCAL_TTS_EXCLUSIVE_MODELS_DIR=1` to ignore user managed, custom, linked, and workspace folders completely).

## Operating `Local TTS` (Manual or Skydive)

1. Activate or open **Local TTS** — the plain-text editor receives keyboard focus automatically. A dismissible **Quick Guide** banner appears on first open (`⇧⌘?` to toggle) summarizing controls for humans and computer-use agents.
2. Select all (`⌘A`) and paste (`⌘V`), type, drag-and-drop, or open (`.txt`/`.md`/`.rtf` via `⌘O`). Rich text is stripped to plain text automatically.
3. Adjust **Engine**, **Voice**, or **Speed** (`0.50×`–`2.00×`). Changing speed while speaking or paused updates playback rate **live** via `AVAudioUnitTimePitch` without restarting synthesis.
4. Press **Play** (`⌘↩`). Use **Pause / Resume** (`⇧⌘P`), **Stop** (`⌘.`), sentence skip (`⌥⌘←` / `⌥⌘→`), or **Clear** (`⌘K`).
5. Switch back to your other app — playback continues uninterrupted over macOS's selected default output device.

### Keyboard Shortcuts (`MenuBuilder`)

| Action | Shortcut |
| --- | --- |
| Open Text File… | `⌘O` |
| Import Local Model… | `⇧⌘I` |
| Play | `⌘↩` |
| Pause / Resume | `⇧⌘P` |
| Stop | `⌘.` |
| Previous / Next Sentence | `⌥⌘←` / `⌥⌘→` |
| Faster / Slower / Reset Speed | `⌘+` (or `⌘=`) / `⌘-` / `⌘0` |
| Clear Text | `⌘K` |
| Stop Thinking Bloop | `⌥⌘T` |
| Manage Voices & Models… | `⇧⌘V` |
| Reload Voices | `⇧⌘R` |
| Local TTS Quick Guide | `⇧⌘?` |
| Settings… | `⌘,` |

### Accessibility Identifiers

Interactive controls across all four windows carry VoiceOver labels and accessibility identifiers (verified by `testAccessibilityAuditAcrossAllWindows` along with the closed `nextKeyView` loop). Key main-window identifiers: `mainWindow`, `enginePicker`, `voicePicker`, `speedSlider`, `speedValueLabel`, `voicesButton`, `settingsButton`, `guideButton`, `agentGuideBanner`, `dismissGuideButton`, `noModelBanner`, `noModelBannerText`, `noModelSetupButton`, `errorBanner`, `errorTitleLabel`, `errorMessageLabel`, `errorActionButton`, `errorDismissButton`, `ttsTextEditor`, `playButton`, `pauseResumeButton`, `stopButton`, `clearButton`, `openFileButton`, `countLabel`, `statusLabel`, `outputDeviceLabel`, `metricsLabel`, `inboxStatusBadge`, `privacyBadge`, and `thinkingBadge`.

## Opt-In Background Inbox & CLI

Background input is **off by default**. Enable it in **Settings** (`⌘,`) to have LocalTTS watch a user-chosen `0700` owner-only folder (default: `~/Library/Application Support/LocalTTS/inbox`) with `kqueue` (`O_EVTONLY`). All operations are anchored to the validated directory descriptor; symlinks are refused via `O_NOFOLLOW`, files over 2 MiB and dot-files (`.tmp-*`) are ignored, and commands in each drain batch are processed in sorted filename order (using a nanosecond wall-clock stamp with a per-process monotonic guard; cross-process ordering depends on wall clock). Queued playback holds up to 32 items, and non-persisted `--speed` and `--voice` overrides apply only to the current utterance. See [`docs/BACKGROUND_CHANNEL.md`](docs/BACKGROUND_CHANNEL.md) for original design rationale.

```bash
# Inspect configured paths and enabled state
./build/local-tts-cli info

# Deliberately send speech (or pipe via --stdin)
./build/local-tts-cli speak "Build finished." --speed 1.2 --queue
echo "Tests passed." | ./build/local-tts-cli speak --stdin --interrupt --voice en_US-joe-medium

# Explicit thinking-status bloop (silent unless 'thinking' is sent)
./build/local-tts-cli status thinking
./build/local-tts-cli status idle   # or 'clear'
```

## Verification & Benchmarks

```bash
# Run all Swift tests (network mocked; mic test briefly opens mic if TCC-authorized)
swift test

# Full E2E verification: swift test, no-model build, 0 bundled/tracked models, Info.plist/codesign,
# clean no-model launch (0 sockets, 0 children), LaunchServices lifecycle & Finder switch,
# local-tts-cli atomic inbox write, kernel sandbox-exec (deny network*) Piper check,
# and release LocalTTSBench --stop-bench --mic-coexistence
./scripts/test-e2e.sh

# Full benchmark suite (raw report saved to benchmark-results/latest.txt)
./scripts/benchmark.sh
```

## Measured Performance — V1 Baseline (2026-12-20)

> **Baseline note:** The tables below were measured on the **v1 baseline** (`benchmark-results/latest.txt`, `2026-12-20T20:34:46Z`) prior to the v2 `AVAudioUnitTimePitch`, segmentation/lookahead, catalog, and inbox changes. **V2 full synthesis/load re-benchmarks have not yet been rerun.**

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

Utterances from `Sources/LocalTTSBench/main.swift`: `short` (11 words), `medium` (42 words), `long` (118 words). `TTFA ms` is time to **first scheduled audio buffer** (after `AVAudioEngine.start()` and first `enqueueInt16PCM`; downstream Bluetooth codec/hardware latency is outside CoreAudio). `medium` and `long` audio playback were capped at 8 s in the benchmark harness while measuring full-utterance synthesis. `Piper MiB` / `CPU %` are sampled peaks for the short-lived `piper-tts` child process (`Host MiB` is `LocalTTSBench` RSS).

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

### Verified Locally on This Mac
- No-model packaging (`0` model files in `build/LocalTTS.app`, `0` model files tracked in git, MIT `LICENSE` bundled in `Contents/Resources/`), isolated clean no-model startup (temp preferences suite, `LOCAL_TTS_NO_WORKSPACE_MODELS=1`, `LOCAL_TTS_EXCLUSIVE_MODELS_DIR=1`, empty `LOCAL_TTS_MODELS_DIR`: `needsModelSetup: true`, `voiceCount: 0`, `onboardingVisible: true`, `inboxActive: false`, `0` sockets, `0` children, clean quit).
- Kernel network-denied synthesis (`sandbox-exec -p '(version 1)(allow default)(deny network*)'`) with installed dev Piper model.
- Paste (plain text and RTF stripping), file open (`.txt`, `.md`, `.rtf`, rejection of unsupported files), Pause/Resume, live `AVAudioUnitTimePitch` speed changes without restarting synthesis, UTF-16 reading-position highlighting (and toggle off), 3-segment bounded lookahead, output-change recovery and opt-out stop (including paused opt-out and debounce coalescing), actionable errors (with utterance/override retry), Quick Guide dismiss/toggle, VoiceOver labels across all four windows, and Main window `nextKeyView` loop.
- Curated catalog UI/state flows (pinned to commit `496a42ec36e99a5b544de784a102fbbb35b9967d`), Hugging Face link inspection/validation/warnings/SHA pinning/acknowledgment gating/collision detection, local-model diagnostics, link-in-place, atomic transactional copy import, Settings persistence/reset, reactive settings mutations, descriptor-anchored `BackgroundInboxChannel`, and `StatusBloopController` logic (using mocked network transports and silent bloop mode in tests).
- LaunchServices launch, Finder app-switch survival, clean quit, `local-tts-cli info` and 3 atomic temp-inbox JSON command writes, `PlaybackCoordinator.shutdown()` reaping a live Piper child, stop/reap latency, and single-run mic coexistence (v1 baseline used AirPods Pro; v2 E2E run used MacBook Pro Microphone / Speakers at 48 kHz).

### Not Tested Here / Known Limitations
- **Live Hugging Face network downloads, inspections & online samples:** All catalog, Hugging Face resolver, and download/cancel/retry tests use an in-memory mock transport so no new files or models were downloaded. Real `URLSessionVoiceDownloadTransport` streaming (`bytes(from:)`), redirects, and upstream URLs for the remaining 8 catalog voices (only `en_US-ljspeech-medium` and `en_US-joe-medium` exist locally) have not been fetched live during v2 verification.
- **V2 full latency/load re-benchmark:** Performance tables above are the v1 baseline; v2 `AVAudioUnitTimePitch` and segmentation overhead have not yet been re-benchmarked under concurrent load.
- **Actual Blender GPU rendering & Adobe Premiere Pro timelines:** Only synthetic CPU (`x264`) and RAM pressure were benchmarked in v1; GPU/VRAM contention and Premiere's live audio I/O engine were not tested.
- **Live Skydive computer-use loop & live VoiceOver speech testing:** Controls, accessibility identifiers/labels, key view loop, and inbox CLI were tested via XCTest and LaunchServices, not with a live Skydive session or manual VoiceOver screen-reader walkthrough.
- **Bluetooth HFP/SCO call-mode edge cases:** Coexistence was tested with an active `AVAudioEngine` input tap while AirPods Pro were default output/input, not during an active Zoom/Teams/FaceTime call or multi-device earbud handoff.
- **Per-segment Python cold start & CPU burst:** In v2, Piper runs **per segmented sentence/clause** (with up to 3 segments lookahead); each segment spawns a fresh `.venv/bin/piper-tts` process (~225–390 MiB transient RSS, ~769–1,102% CPU burst in v1). Idle footprint stays low with zero background daemons.
- **Network check scope & abnormal termination:** Idle `lsof -i` checks cover `LocalTTS.app` at startup/idle (not live packet capture during GUI synthesis), and a forced `kill -9` of the app relies on Piper exiting at its next stdout write (`EPIPE`).
- **macOS 14–26 & signing:** Deployment target is macOS 14.0+, tested only on macOS 27.3. `build/LocalTTS.app` is ad-hoc signed for local use, not notarized.
- **Deferred:** Kokoro runtime implementation (`KokoroEnginePlaceholder` only) and optional one-model distribution packaging variant.
