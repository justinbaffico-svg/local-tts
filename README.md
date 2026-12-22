<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/github/local-tts-dark.svg">
    <img src="docs/github/local-tts-light.svg" width="100%" alt="Local TTS for macOS 14+ on Apple Silicon">
  </picture>
</h1>

<p align="center">
  Hear notes and agent updates in your earbuds with offline text-to-speech that leaves your microphone free.
</p>
<p align="center">
  <strong><a href="https://github.com/justinbaffico-svg/local-tts/releases/download/v0.2.0/LocalTTS-0.2.0-macOS-arm64.dmg">Download .dmg</a></strong>
  &nbsp; · &nbsp; <a href="#quick-start">Quick&nbsp;start</a>
  &nbsp; · &nbsp; <a href="https://localtts.baffico.me/">Website</a>
  &nbsp; · &nbsp; <a href="https://baffico.me/projects/local-tts/">Portfolio</a>
</p>

[![Local TTS playing a Skydive update about a Blender render at 1.25× through AirPods Pro. The first sentence is highlighted.](site/assets/ui-overview.jpg)](site/assets/ui-overview.jpg)

<table>
  <tr>
    <td width="33%" align="center" valign="top">
      <a href="site/assets/ui-voices.jpg"><img src="site/assets/ui-voices.jpg" width="100%" alt="Curated Voices shows LJ Speech and Joe with their sources, sizes and licenses"></a><br>
      <strong>Curated voices</strong>
    </td>
    <td width="33%" align="center" valign="top">
      <a href="site/assets/ui-huggingface.jpg"><img src="site/assets/ui-huggingface.jpg" width="100%" alt="Hugging Face Link shows the revision, sample rate, dataset and license warning for LJ Speech"></a><br>
      <strong>Model details</strong>
    </td>
    <td width="33%" align="center" valign="top">
      <a href="site/assets/ui-agent-settings.jpg"><img src="site/assets/ui-agent-settings.jpg" width="100%" alt="Settings with the optional inbox enabled and queue mode set to interrupt current speech"></a><br>
      <strong>Agent inbox</strong>
    </td>
  </tr>
</table>

## Quick start

You’ll need an Apple Silicon Mac running macOS 14 or later and Python 3.12. **Local TTS v0.2.0 ships without Piper or voice models.** Once both are installed, speech runs 100% offline on your Mac.

1. **Install the app.** Open `LocalTTS-0.2.0-macOS-arm64.dmg` from the [release page](https://github.com/justinbaffico-svg/local-tts/releases/latest) and drag `LocalTTS.app` to Applications. This build is ad-hoc signed and hasn’t been notarized by Apple.
2. **Install Piper.** With `python3` pointing to Python 3.12, run these commands in Terminal.

   ```bash
   python3 -m venv "$HOME/Library/Application Support/LocalTTS/venv"
   "$HOME/Library/Application Support/LocalTTS/venv/bin/pip" install piper-tts==1.9.2
   ```

3. **Add a voice.** Open Local TTS, review the separate model terms and press <kbd>⇧⌘V</kbd> for **Voices & Models**. To try the voice shown above, review **LJ Speech (Medium)**, tick the acknowledgment and click **Download**. You can also use a Hugging Face link or an existing local model.
4. **Press Play.** Paste a sentence, press <kbd>⌘↩</kbd> and switch back to your work. Follow the highlight, adjust speed while playing or paused, or press <kbd>⌘.</kbd> to stop.

<details>
<summary><strong>Voice setup, model inspection and local files</strong></summary>

Open **Voices & Models** (`⇧⌘V`) to choose one of three paths. The first-start and pre-download notices explain that Local TTS is a local interface. Each voice comes separately from its upstream source under its own license and dataset terms.

### Voices & Models → Curated Voices

The offline catalog lists 10 English Piper voices documented for commercial use in `OHF-Voice/piper1-gpl` (`docs/COMMERCIAL_USE.md`). Entries include source, license, fine-tune lineage, attribution notes and exact byte size from `rhasspy/piper-voices`. See [LICENSES.md](LICENSES.md) for primary-source verification, hashes, lineage caveats and exclusions such as `lessac`, `ryan`, `amy`, `danny` and `kathleen-low`.

- **Download** requires the separate-model acknowledgment checkbox. Follow progress live, cancel, retry or remove the installed voice.
- **Preview** plays an installed voice locally. **Online Sample** explicitly fetches the upstream sample MP3 from `huggingface.co`. Browsing alone fetches nothing.
- **Source Page** opens the upstream Hugging Face folder in your browser.

### Voices & Models → Hugging Face Link

Paste an `https://huggingface.co/...` URL for a direct `.onnx` file, a `/tree/` folder or an unambiguous single-voice repository root. **Common Piper voice links** fills the field offline when you choose a preset.

**Inspect Link** checks `audio.sample_rate`, an `espeak` or `text` phonemizer and a nonempty `phoneme_id_map`. It shows the source, license, lineage, file size and warnings **without downloading the .onnx weights or executing downloaded model code**. Links outside `huggingface.co`, ambiguous multi-voice folders and non-Piper repositories trigger actionable errors. Downloading requires an acknowledgment and a separate click for the inspected link.

Both this tab and **Local Files & Manual Setup** offer these links.

[English Piper voices](https://huggingface.co/rhasspy/piper-voices/tree/main/en) · [All languages](https://huggingface.co/rhasspy/piper-voices/tree/main) · [Search Hugging Face for Piper models](https://huggingface.co/models?search=piper)

### Voices & Models → Local Files & Manual Setup

Use `<voice>.onnx` and its matching `<voice>.onnx.json`. A `<voice>.MODEL_CARD.md` or `MODEL_CARD` is optional.

- **Link Existing Model** registers the files in place. Put the config directly beside the model. Nothing is copied.
- **Import (Copy)** validates and atomically copies the files into `~/Library/Application Support/LocalTTS/models/piper/`, a custom folder outside any `.app` bundle, or the path set by `LOCAL_TTS_MODELS_DIR`.

Directory diagnostics flag missing configs or required Piper fields, invalid JSON, oversized configs, unsupported phonemizers, symlinks and other non-regular entries inside the managed folder.

</details>

<details>
<summary><strong>Keyboard shortcuts, Quick Guide and accessibility identifiers</strong></summary>

1. Activate or open **Local TTS**. The plain-text editor receives keyboard focus automatically. A dismissible **Quick Guide** banner appears on first open (`⇧⌘?` to toggle) summarizing controls for humans and computer-use agents.
2. Select all (`⌘A`) and paste (`⌘V`), type, drag-and-drop, or open (`.txt`/`.md`/`.rtf` via `⌘O`). Rich text is stripped to plain text automatically.
3. Adjust **Engine**, **Voice**, or **Speed** (`0.50×`–`2.00×`). Changing speed while speaking or paused updates playback rate **live** via `AVAudioUnitTimePitch` without restarting synthesis.
4. Press **Play** (`⌘↩`). Use **Pause / Resume** (`⇧⌘P`), **Stop** (`⌘.`), sentence skip (`⌥⌘←` / `⌥⌘→`), or **Clear** (`⌘K`).
5. Switch back to your other app. Playback continues uninterrupted over macOS's selected default output device.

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

Interactive controls across all four windows carry VoiceOver labels and accessibility identifiers (verified by `testAccessibilityAuditAcrossAllWindows` along with the closed `nextKeyView` loop).

Main window identifiers include `mainWindow`, `enginePicker`, `voicePicker`, `speedSlider`, `speedValueLabel`, `voicesButton`, `settingsButton`, `guideButton`, `agentGuideBanner`, `dismissGuideButton`, `noModelBanner`, `noModelBannerText`, `noModelSetupButton`, `errorBanner`, `errorTitleLabel`, `errorMessageLabel`, `errorActionButton`, `errorDismissButton`, `ttsTextEditor`, `playButton`, `pauseResumeButton`, `stopButton`, `clearButton`, `openFileButton`, `countLabel`, `statusLabel`, `outputDeviceLabel`, `metricsLabel`, `inboxStatusBadge`, `privacyBadge`, and `thinkingBadge`.

</details>

## From text to earbuds

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/github/audio-path-dark.svg">
  <img src="docs/github/audio-path-light.svg" width="100%" alt="Editor or inbox text goes to a local Piper voice, then through live speed control from 0.50× to 2.00×, then to the Mac’s default audio output.">
</picture>
</p>

- **Keep working.** You or a computer-use agent like Skydive can paste, play and switch windows. Audio continues through the current macOS output. Local TTS never opens the microphone.
- **Change pace mid-sentence.** Speed control sits after synthesis, so you can slow down to catch a detail or speed up to 2× without asking Piper to read the text again.
- **Leave the app open.** Each sentence or clause starts a fresh Piper process. That adds startup time but frees Python and ONNX memory when playback ends.

<details>
<summary><strong>Playback architecture and offline safeguards</strong></summary>

### The window and the engine

Local TTS is a regular native macOS AppKit window (`LocalTTS.app`). It has no `LSUIElement`, background daemon or launch agent. `ProcessInfo.beginActivity` prevents App Nap only while synthesizing or playing. Completion and **Stop** release the activity immediately.

The replaceable `TTSEngine` protocol keeps synthesis independent of the UI and player. Each sentence or clause runs in a one-shot `piper-tts==1.9.2` subprocess. Piper receives UTF-8 text over `stdin` and streams raw Int16 PCM over `stdout`. Lookahead is bounded to three segments. `EngineRegistry` reserves the next slot for `KokoroEnginePlaceholder`, so a future Kokoro evaluation (Apache-2.0) can leave the UI and audio layers untouched.

### Offline synthesis

Piper receives explicit local `.onnx` and `.onnx.json` paths. Local TTS accepts only `espeak` and `text` phonemizers to avoid resource downloads. It also sets `HF_HUB_OFFLINE=1` defensively. Piper 1.9.2 ignores that flag, so the paths and phonemizer guard enforce offline synthesis. The E2E suite checks it under the kernel’s `sandbox-exec (deny network*)` policy.

Local TTS contacts `huggingface.co` only when you explicitly inspect a link, download a voice or click **Online Sample**. Browsing the curated catalog and previewing an installed voice work offline.

### Output-only playback

```text
AVAudioPlayerNode -> AVAudioUnitTimePitch -> mainMixerNode -> outputNode
```

- `AVAudioUnitTimePitch` changes speed live from 0.50× to 2.00× without re-synthesis. Reading highlights use UTF-16 ranges. Error banners include recovery buttons.
- `AudioDeviceMonitor.currentOutputDevice()` and `startMonitoringOutput` track the default output device. Automatic recovery debounces changes for 200 ms and caps retries at two in five seconds. You can opt out in Settings.
- The app never references `inputNode` or opens audio input streams. `Info.plist` omits `NSMicrophoneUsageDescription` and `NSAudioCaptureUsageDescription`. The app tears down `AVAudioEngine` on stop or idle.

</details>

## Agent updates

Skydive and other computer-use agents can use the same shortcuts you do. Activate Local TTS, press <kbd>⌘A</kbd> then <kbd>⌘V</kbd>, and start speech with <kbd>⌘↩</kbd>. The editor takes focus automatically.

**Background input is off by default.** For updates without changing focus, copy `local-tts-cli` from the DMG to a folder on your `PATH`. In **Settings** (<kbd>⌘,</kbd>), enable **Background Input** and keep the app running. Try this from Terminal.

```bash
local-tts-cli info
local-tts-cli speak "The Blender render is ready." --speed 1.25 --queue
```

The inbox watches a private folder for files you or an agent send. Local TTS never watches the screen, runs OCR, scrapes Accessibility data, polls the clipboard or opens a listening network port. The optional two-tone cue stays silent until an explicit `thinking` signal and stops before speech begins.

<details>
<summary><strong>CLI commands, inbox JSON format and file handling</strong></summary>

The DMG and source build use the same commands. The examples below use the repository’s `build/local-tts-cli`.

```text
local-tts-cli speak <text> [--speed <0.5..2.0>] [--voice <id>] [--queue | --interrupt] [--inbox <dir>]
local-tts-cli speak --stdin [--speed <0.5..2.0>] [--voice <id>] [--queue | --interrupt] [--inbox <dir>]
local-tts-cli status <thinking|idle|clear> [--inbox <dir>]
local-tts-cli info [--inbox <dir>]
local-tts-cli --help
```

`info` reports the selected inbox, whether it exists, the background input setting and the managed models path. `--inbox` overrides the saved path for one invocation. `--queue` waits for current speech and `--interrupt` cuts in. Omit both to use the queue mode in Settings. The queue holds up to 32 items. `--speed` and `--voice` affect only the current utterance. For help, `-h` and `help` also work.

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

### Writing directly to the inbox

The default folder is `~/Library/Application Support/LocalTTS/inbox`. You can choose another owner-only folder (`0700`) in Settings. Use a nonempty UTF-8 `.txt` file for speech with defaults, or one JSON object per `.json` file for more control.

```json
{"type":"speak","text":"Build finished.","speed":1.2,"voice":"en_US-joe-medium","interrupt":false}
```

```json
{"type":"status","state":"thinking"}
```

- **Speech** requires a nonblank `text` string. Omitting `type` implies `speak`. Optional fields are `speed` (finite positive number clamped to 0.5–2.0), `voice` (voice ID) and `interrupt` (Boolean).
- **Status** requires `state`. Send `thinking` to start the enabled cue, or `idle` or `clear` to silence it. The inbox, CLI and API all require an affirmative thinking signal. The soft two-tone thinking bloop stops synchronously before speech begins.
- **Delivery** uses a hidden `.tmp-<uuid>` file (`0600`, `O_EXCL | O_NOFOLLOW`) and an atomic `renameat()` to `<timestamp_ns>-<uuid>.json`. The CLI uses a nanosecond wall-clock timestamp with a per-process monotonic guard. Each drain batch runs in sorted filename order. Ordering across processes depends on the wall clock.
- **Processing** uses kernel `kqueue` notifications (`O_EVTONLY`). Operations stay anchored to the validated directory descriptor. `O_NOFOLLOW` refuses symlinks. Dot-files (`.tmp-*`), non-regular entries and files over 2 MiB are ignored. Files are deleted or moved to `processed/` according to Settings.

See the [inbox implementation](Sources/LocalTTSCore/BackgroundInboxChannel.swift) and [original design rationale](docs/BACKGROUND_CHANNEL.md).

</details>

## Development and verification

The app targets macOS 14.0+ on Apple Silicon. The recorded runs used macOS 27.3 on an M4 Max with 48 GiB RAM. The full latency and load measurements below are from **v1**. They predate the current playback pipeline.

<details>
<summary><strong>Build from source, package a DMG and configure model paths</strong></summary>

- macOS 14.0+ deployment target (tested only on macOS 27.3 / Apple M4 Max, 48 GiB RAM)
- Xcode 26.2 / Swift 6.2+ (package manifest targets `swift-tools-version: 6.0`)
- Python 3.12 (with `uv` recommended, `python3 -m venv` fallback included)

The optional development environment supports local synthesis tests, benchmarks and `LocalTTS.app`. **Running setup downloads two development voices.**

```bash
# Optional dev setup (installs .venv/ with piper-tts==1.9.2 and downloads
# gitignored dev-only models en_US-ljspeech-medium & en_US-joe-medium into models/piper/)
./scripts/setup.sh
```

`scripts/setup.sh` populates gitignored local workspace folders (`.venv/` and `models/piper/`) for development and E2E testing only. `build/LocalTTS.app` never bundles those models (`build/LocalTTS.app/Contents/Resources/` contains only `LICENSE` and `LICENSES.md`). If redistributing `build/local-tts-cli`, include `LICENSE` alongside it. To force a clean isolated no-model launch inside this dev repo, pass `LOCAL_TTS_NO_WORKSPACE_MODELS=1 LOCAL_TTS_EXCLUSIVE_MODELS_DIR=1 LOCAL_TTS_MODELS_DIR=<empty-dir>` (and optionally `LOCAL_TTS_PREFS_SUITE=<temp-suite>`).

### Build and run

```bash
# Build release no-model app bundle (build/LocalTTS.app) and CLI (build/local-tts-cli)
./scripts/build-app.sh

# Build distributable DMG without LocalTTSWorkspacePath (build/LocalTTS-0.2.0-macOS-arm64.dmg)
./scripts/build-dmg.sh

# Launch LocalTTS.app (builds automatically if missing; pass --rebuild to force)
./scripts/run-app.sh
```

The workspace build of `LocalTTS.app` records the repository path in `Info.plist` (`LocalTTSWorkspacePath`, written with `PlistBuddy`) so it locates `.venv/bin/piper-tts` (and, unless `LOCAL_TTS_NO_WORKSPACE_MODELS=1`, dev `models/piper/`). Standalone builds look for the Piper environment and managed models in these locations.

- `~/Library/Application Support/LocalTTS/venv/bin/piper-tts`
- `~/Library/Application Support/LocalTTS/models/piper/`

Or override discovery and the managed install folder with `LOCAL_TTS_PIPER_BIN` and `LOCAL_TTS_MODELS_DIR` (add `LOCAL_TTS_EXCLUSIVE_MODELS_DIR=1` to ignore user managed, custom, linked, and workspace folders completely).

</details>

<details>
<summary><strong>Source map and test coverage</strong></summary>

- [`Sources/LocalTTSCore/`](Sources/LocalTTSCore)
  - **Playback and engines**<br>
    `TTSEngine.swift`, `TextSegmenter.swift`, `PiperEngine.swift`, `AudioPlaybackController.swift`, `AudioDeviceMonitor.swift`, `PlaybackCoordinator.swift`.
  - **Settings, models and acquisition**<br>
    `AppSettings.swift`, `VoiceCatalog.swift` (10 curated English Piper voices, offline static metadata), `LocalModelImporter.swift` (validation, atomic copy import, directory diagnostics, manual fallback text), `HuggingFaceModelResolver.swift` (HTTPS `huggingface.co` inspection with zero code execution), `VoiceManager.swift` (acknowledgment-gated download, progress, cancel, retry, remove/unlink, sample playback).
  - **Background channel, status and wiring**<br>
    `BackgroundInboxChannel.swift`, `StatusBloopController.swift`, `LocalTTSServices.swift`.
- [`Sources/LocalTTSCLI/`](Sources/LocalTTSCLI) — `local-tts-cli` (`speak`, `status thinking|idle|clear`, `info`) for deliberate atomic inbox commands.
- [`Sources/LocalTTSUI/`](Sources/LocalTTSUI) — Native AppKit `MainWindowController`, `OnboardingWindowController`, `VoiceCatalogWindowController` (with **Curated Voices**, **Hugging Face Link** and **Local Files & Manual Setup** tabs), `SettingsWindowController`, `MenuBuilder`, and `AppDelegate`.
- [`Sources/LocalTTSApp/`](Sources/LocalTTSApp) — `@MainActor` entrypoint packaged into `build/LocalTTS.app`.
- [`Sources/LocalTTSBench/`](Sources/LocalTTSBench) — CLI benchmark and coexistence verification tool (`--synthesize-bench`, `--stop-bench`, `--mic-coexistence`, optional `--no-audio`).
- [`scripts/`](scripts) — `build-app.sh` (supports `--dist`), `build-dmg.sh`, `run-app.sh`, `setup.sh`, `test-e2e.sh`, and `benchmark.sh`.
- [`site/`](site) & [`wrangler.jsonc`](wrangler.jsonc) — Standalone glassmorphic product website deployed to [localtts.baffico.me](https://localtts.baffico.me/) via Cloudflare Workers Assets.
- [`Tests/LocalTTSCoreTests/`](Tests/LocalTTSCoreTests) — XCTest suites covering playback enhancements (`AVAudioUnitTimePitch`, Pause/Resume, highlighting, lookahead, output recovery), UI workflows, onboarding/catalog/HF/local-files/Settings/VoiceOver accessibility audits, reactive settings and linked-model visibility regressions, `VoiceCatalogAndChannelTests` (all network mocked), shutdown reaping, static output-only safety, and microphone coexistence.

</details>

<details>
<summary><strong>Run Swift tests, end-to-end checks and benchmarks</strong></summary>

The app is output-only. The separate coexistence test briefly opens an input tap if macOS has authorized microphone access.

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

</details>

<details>
<summary><strong>Verified behavior, known limitations and untested scenarios</strong></summary>

### Verified on the development Mac
- No-model packaging (`0` model files in `build/LocalTTS.app`, `0` model files tracked in git, MIT `LICENSE` bundled in `Contents/Resources/`), isolated clean no-model startup (temp preferences suite, `LOCAL_TTS_NO_WORKSPACE_MODELS=1`, `LOCAL_TTS_EXCLUSIVE_MODELS_DIR=1`, empty `LOCAL_TTS_MODELS_DIR` yielded `needsModelSetup: true`, `voiceCount: 0`, `onboardingVisible: true`, `inboxActive: false`, `0` sockets, `0` children, clean quit).
- Kernel network-denied synthesis (`sandbox-exec -p '(version 1)(allow default)(deny network*)'`) with installed dev Piper model.
- Paste (plain text and RTF stripping), file open (`.txt`, `.md`, `.rtf`, rejection of unsupported files), Pause/Resume, live `AVAudioUnitTimePitch` speed changes without restarting synthesis, UTF-16 reading-position highlighting (and toggle off), 3-segment bounded lookahead, output-change recovery and opt-out stop (including paused opt-out and debounce coalescing), actionable errors (with utterance/override retry), Quick Guide dismiss/toggle, VoiceOver labels across all four windows, and Main window `nextKeyView` loop.
- Curated catalog UI/state flows (pinned to commit `496a42ec36e99a5b544de784a102fbbb35b9967d`), Hugging Face link inspection/validation/warnings/SHA pinning/acknowledgment gating/collision detection, local-model diagnostics, link-in-place, atomic transactional copy import, Settings persistence/reset, reactive settings mutations, descriptor-anchored `BackgroundInboxChannel`, and `StatusBloopController` logic (using mocked network transports and silent bloop mode in tests).
- LaunchServices launch, Finder app-switch survival, clean quit, `local-tts-cli info` and three atomic temp-inbox JSON command writes, `PlaybackCoordinator.shutdown()` reaping a live Piper child, stop/reap latency, and single-run mic coexistence (v1 baseline used AirPods Pro and the v2 E2E run used MacBook Pro Microphone / Speakers at 48 kHz).

### Known limitations and untested scenarios
- **Live Hugging Face network downloads, inspections & online samples**<br>
  All catalog, Hugging Face resolver, and download/cancel/retry tests use an in-memory mock transport so no new files or models were downloaded. Real `URLSessionVoiceDownloadTransport` streaming (`bytes(from:)`), redirects, and upstream URLs for the remaining 8 catalog voices (only `en_US-ljspeech-medium` and `en_US-joe-medium` exist locally) have not been fetched live during v2 verification.
- **V2 full latency/load re-benchmark**<br>
  The performance tables cover v1. V2 `AVAudioUnitTimePitch` and segmentation overhead have not yet been re-benchmarked under concurrent load.
- **Actual Blender GPU rendering & Adobe Premiere Pro timelines**<br>
  Only synthetic CPU (`x264`) and RAM pressure were benchmarked in v1. GPU/VRAM contention and Premiere's live audio I/O engine were not tested.
- **Live Skydive computer-use loop & live VoiceOver speech testing**<br>
  Controls, accessibility identifiers/labels, key view loop, and inbox CLI were tested via XCTest and LaunchServices, not with a live Skydive session or manual VoiceOver screen-reader walkthrough.
- **Bluetooth HFP/SCO call-mode edge cases**<br>
  Coexistence was tested with an active `AVAudioEngine` input tap while AirPods Pro were default output/input, not during an active Zoom/Teams/FaceTime call or multi-device earbud handoff.
- **Per-segment Python cold start & CPU burst**<br>
  In v2, Piper runs **per segmented sentence/clause** (with up to 3 segments lookahead). Each segment spawns a fresh `.venv/bin/piper-tts` process (~225–390 MiB transient RSS, ~769–1,102% CPU burst in v1). Idle footprint stays low with zero background daemons.
- **Network check scope & abnormal termination**<br>
  Idle `lsof -i` checks cover `LocalTTS.app` at startup/idle (not live packet capture during GUI synthesis), and a forced `kill -9` of the app relies on Piper exiting at its next stdout write (`EPIPE`).
- **macOS 14–26 & signing**<br>
  Deployment target is macOS 14.0+, tested only on macOS 27.3. `build/LocalTTS.app` is ad-hoc signed for local use, not notarized.
- **Deferred**<br>
  Kokoro runtime implementation (`KokoroEnginePlaceholder` only) and optional one-model distribution packaging variant.

</details>

<details>
<summary><strong>V1 benchmark tables · December 20, 2026</strong></summary>

> The tables below were measured on the **v1 baseline** (`benchmark-results/latest.txt`, `2026-12-20T20:34:46Z`) prior to the v2 `AVAudioUnitTimePitch`, segmentation/lookahead, catalog, and inbox changes. **V2 full synthesis/load re-benchmarks have not yet been rerun.**

- **Hardware / OS**<br>
  Apple M4 Max (16 cores: 12 perf / 4 eff), 48.0 GiB RAM, macOS 27.3 (`26C60`, `arm64`)
- **Voice & Playback**<br>
  `en_US-ljspeech-medium` (22,050 Hz) → **`Justin’s AirPods Pro`** (48,000 Hz default output)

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

`Sources/LocalTTSBench/main.swift` supplies the three utterances `short` (11 words), `medium` (42 words), `long` (118 words). `TTFA ms` measures time to **first scheduled audio buffer** (after `AVAudioEngine.start()` and first `enqueueInt16PCM`). Downstream Bluetooth codec/hardware latency is outside CoreAudio. `medium` and `long` audio playback were capped at 8 s in the benchmark harness while measuring full-utterance synthesis. `Piper MiB` / `CPU %` are sampled peaks for the short-lived `piper-tts` child process (`Host MiB` is `LocalTTSBench` RSS).

| Case | Speed | TTFA (ms) | Total Synth (ms) | Audio (s) | RTF | Piper RSS (MiB) | Piper CPU (%) | Host RSS (MiB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `short` (11 w) | 1.00× | 646.6 | 647.0 | 4.04 | 0.160 | 225.1 | 817.8% | 16.0 |
| `short` (11 w) | 1.25× | 509.9 | 510.0 | 3.47 | 0.147 | 228.9 | 824.8% | 16.3 |
| `medium` (42 w) | 1.00× | 498.9 | 499.1 | 15.10 | 0.033 | 270.4 | 882.4% | 17.7 |
| `medium` (42 w) | 1.25× | 457.5 | 457.7 | 13.43 | 0.034 | 265.8 | 865.0% | 17.8 |
| `long` (118 w) | 1.00× | 538.9 | 667.9 | 38.77 | 0.017 | 336.9 | 1060.8% | 18.9 |
| `long` (118 w) | 1.25× | 492.4 | 612.4 | 33.73 | 0.018 | 329.1 | 939.5% | 19.0 |

- **Stop & reap (unloaded)**<br>
  Audio stopped in **34.23 ms**. The `piper-tts` child was reaped in **57.36 ms** (`engine running: false`, **0** lingering Piper children).
- **Microphone coexistence (single run)**<br>
  An independent `AVAudioEngine` input tap (TCC-authorized in this shell, format `48000.0 Hz, 1 ch`) received **2 / 41 / 3** buffers (before / during / after playback). Default device stayed `Justin’s AirPods Pro (48000.0 Hz)` before and after. The playback engine returned to idle.

### 3. Under Concurrent Load (4K30 `libx264` + 4 GiB RAM Pressure, `n=1` per cell)

The synthetic load combined `/opt/homebrew/bin/ffmpeg` encoding `testsrc2` 3840×2160 @ 30 fps (`libx264 -preset fast -threads 10` → `/dev/null`, measured **570.3%–617.5% CPU**, `1,857,632–1,862,896 KB` ≈ **1.77–1.78 GiB RSS**) with a Python process holding **~4.01 GiB** touched memory. The system snapshot before the TTS pass showed `Load Avg: 7.37, 5.57, 5.19`, `CPU usage: 44.53% user, 10.1% sys, 45.44% idle`, `PhysMem: 47G used (5263M wired, 10G compressor), 127M unused`.

| Case | Speed | TTFA (ms) | Total Synth (ms) | Audio (s) | RTF | Piper RSS (MiB) | Piper CPU (%) | Host RSS (MiB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `short` (11 w) | 1.00× | 644.5 | 644.6 | 4.01 | 0.161 | 233.3 | 768.8% | 16.0 |
| `short` (11 w) | 1.25× | 551.8 | 551.9 | 3.49 | 0.158 | 281.7 | 808.6% | 16.4 |
| `medium` (42 w) | 1.00× | 545.5 | 550.2 | 15.59 | 0.035 | 296.4 | 843.7% | 17.8 |
| `medium` (42 w) | 1.25× | 552.1 | 552.2 | 13.28 | 0.042 | 316.2 | 904.2% | 17.8 |
| `long` (118 w) | 1.00× | 525.5 | 865.2 | 39.03 | 0.022 | 389.8 | 1102.0% | 18.2 |
| `long` (118 w) | 1.25× | 528.6 | 918.1 | 33.21 | 0.028 | 321.0 | 946.5% | 18.2 |

- **Stop & reap (under load)**<br>
  Audio stopped in **33.04 ms**. The `piper-tts` child was reaped in **55.04 ms** (`engine running: false`, **0** lingering Piper children).
- **Observation**<br>
  In this single run (with ~45% CPU idle during the load pass), synthesis stayed far faster than real time (`0.022–0.161 RTF`) and `TTFA` remained ~525–645 ms. During the brief synthesis burst (~0.5–0.9 s), `piper-tts` spiked to **~769–1,102% CPU** despite `OMP_NUM_THREADS=4` being set.

</details>

## Licenses and voice models

[Local TTS is MIT-licensed](LICENSE). The external [Piper CLI](https://github.com/OHF-Voice/piper1-gpl) uses **GPL-3.0-or-later**. **No bundled models.** Neither this repository nor `build/LocalTTS.app` contains TTS model weights or configs. Each voice has its own upstream terms, dataset lineage and potential attribution requirements. Review [LICENSES.md](LICENSES.md) before use or redistribution.

**Acknowledging the notice does not resolve, transfer, or waive any developer or distributor legal obligations, and is not legal advice.**

<details>
<summary><strong>Packaging checks, dependencies and redistribution notes</strong></summary>

`scripts/build-app.sh` verifies that `build/LocalTTS.app` contains zero `.onnx`, `.onnx.json` or `*MODEL_CARD*` files. The DMG staging check also excludes these files. When redistributing `build/local-tts-cli`, include `LICENSE` alongside it.

The [dependency inventory](LICENSES.md) records the following versions and notices for the external development environment. Its Piper wheel has its own language assets.

| Component | License or notice in the inventory |
| --- | --- |
| `piper-tts==1.9.2` and embedded patched `espeak-ng` | GPL-3.0-or-later. The redistribution notes cover `COPYING`, Corresponding Source and third-party notices. |
| g2pW, Hebrew and Tashkeel assets | Apache-2.0 for g2pW and MIT for Nakdimon and Tashkeel code. The wheel lacks a separate Tashkeel weight license. |
| Lithuanian data and language rules | CC BY 4.0 attribution, GPL-3.0 and additional Apache-2.0, MIT and Unicode License v3 notices. |
| `onnxruntime` 1.32.0 and `pathvalidate` 3.3.1 | MIT. See also `onnxruntime/ThirdPartyNotices.txt`. |
| `numpy` 2.5.5 | `BSD-3-Clause AND 0BSD AND MIT AND Zlib AND CC0-1.0` |
| `protobuf` 7.37.1, `flatbuffers` 26.12.11 and `packaging` 26.4 | BSD-3-Clause, Apache-2.0 and `Apache-2.0 OR BSD-2-Clause`, respectively. |
| CPython 3.12.11 | PSF-2.0 plus native-library notices. |

The catalog’s repository tag alone cannot establish a voice license. Check the dataset, each fine-tune base and the weights separately. The project tracks these distinctions in [Licenses & Provenance](LICENSES.md).

</details>

---

Built by [Justin Baffico](https://baffico.me/) · [Local TTS case study](https://baffico.me/projects/local-tts/) · [Releases](https://github.com/justinbaffico-svg/local-tts/releases/latest)
