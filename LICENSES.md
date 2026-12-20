# Licenses & Provenance

This document records the license terms verified for `Local TTS`, its prototype TTS engine (`piper-tts`), runtime dependencies, installed voice models, intentionally avoided voices, and the planned future `Kokoro-82M` option.

> **Disclaimer:** This summary is engineering documentation, not legal advice. Verify exact terms before redistributing binaries or model weights.

## Core Application & Engine Stack

| Component | Source / Version | License | Notes |
| --- | --- | --- | --- |
| **Local TTS app** (`Sources/`, `Tests/`, `scripts/`) | This repository | [MIT](LICENSE) | Native Swift/AppKit wrapper. Invokes Piper strictly **out-of-process** via CLI subprocess (`stdin` text → `stdout` raw Int16 PCM); no Piper code is statically or dynamically linked into `LocalTTS.app`. |
| **`piper-tts`** | [`OHF-Voice/piper1-gpl`](https://github.com/OHF-Voice/piper1-gpl) (`1.9.2` on PyPI) | **GPL-3.0-or-later** | Installed locally into `.venv/`. Note the copyleft obligations below if bundling/redistributing. |
| **Bundled `espeak-ng` data & bridge** | Included inside `piper-tts` wheel | **GPL-3.0-or-later** | Used for phonemization inside Piper. |
| **Optional `g2pW` data (Chinese voices)** | Referenced in `piper1-gpl` `setup.py` | Apache-2.0 | Not used by English voices; noted per upstream `licenses/LICENSE.g2pW-Apache-2.0`. |
| **`onnxruntime`** | `1.32.0` (PyPI dependency of `piper-tts`) | MIT | Runs ONNX voice graphs locally on CPU. |
| **`pathvalidate`** | `3.3.1` (PyPI dependency of `piper-tts`) | MIT | Imported by `piper_tts` CLI. |
| **`numpy`** | `2.5.5` (transitive dependency) | BSD-3-Clause AND 0BSD AND MIT AND Zlib AND CC0-1.0 | Numerical runtime dependency (exact `License-Expression` from wheel metadata). |
| **`protobuf`** | `7.37.1` (transitive dependency) | BSD-3-Clause | Transitive dependency of `onnxruntime`. |
| **`flatbuffers`** | `26.12.11` (transitive dependency) | Apache-2.0 | Transitive dependency of `onnxruntime`. |
| **`packaging`** | `26.4` (transitive dependency) | Apache-2.0 OR BSD-2-Clause | Transitive dependency of `onnxruntime`. |

Total local runtime disk footprint measured on disk: `.venv/` = 156 MB, `models/piper/` = 121 MB.

### GPL-3.0 Boundary Note

`piper-tts` (`OHF-Voice/piper1-gpl`) transitioned from the older MIT-licensed `rhasspy/piper` to **GPL-3.0-or-later**. In this repository:

- `LocalTTS.app` and `.venv/` remain cleanly separated; `LocalTTS.app` runs `.venv/bin/piper-tts` as an external subprocess and exchanges plain UTF-8 text and raw PCM bytes over standard pipes.
- For personal local use, running GPL-3.0 software carries no redistribution obligation.
- If you later distribute `LocalTTS.app` **together with** `piper-tts` (or modify `piper-tts`), you must comply with GPL-3.0 requirements (including providing license text and corresponding source code for the GPL components, and reviewing whether your distribution constitutes an aggregate or combined work).

## Installed Voice Models (Selected for Clean Licensing)

While the `rhasspy/piper-voices` repository carries an MIT wrapper license, individual voice checkpoints inherit the terms of their training datasets. The two voices installed by `scripts/setup.sh` were chosen specifically for permissive provenance, non-Siri sound, and local `MODEL_CARD` verification (saved alongside the `.onnx` files in `models/piper/`):

| Voice ID | Sample Rate / Size | Dataset & Upstream Card | Verified License / Lineage |
| --- | --- | --- | --- |
| **`en_US-ljspeech-medium`** *(default)* | 22,050 Hz / 63.5 MB (60.6 MiB) | [LJ Speech Dataset](https://keithito.com/LJ-Speech-Dataset/) — [`MODEL_CARD`](https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/ljspeech/medium/MODEL_CARD) | **Public Domain**. Trained from scratch (1,000 epochs, single US English speaker). Crisp, standard synthetic voice. |
| **`en_US-joe-medium`** *(secondary)* | 22,050 Hz / 63.2 MB (60.3 MiB) | [`OHF-Voice/voice-datasets`](https://github.com/OHF-Voice/voice-datasets) — [`MODEL_CARD`](https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/joe/medium/MODEL_CARD) | **CC0** per `MODEL_CARD` (dataset CC0; finetuned from `rdh` base model listed as CC0 in card). Requires Piper 1.5+. |

## Voices Intentionally Avoided as Defaults

These popular `en_US` Piper voices were checked against upstream Hugging Face `MODEL_CARD` files (not stored locally in this repo) and intentionally **not** selected as defaults due to restrictive or ambiguous dataset licenses:

| Voice(s) | Dataset / Lineage | Upstream Card | Reason Avoided |
| --- | --- | --- | --- |
| `en_US-lessac-low` / `medium` / `high` | Blizzard Challenge 2013 Lessac dataset (`cstr.ed.ac.uk`) | [`MODEL_CARD`](https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/lessac/medium/MODEL_CARD) | Academic / **research-only** license terms (non-commercial restriction). |
| `en_US-ryan-low` / `medium` / `high` | RyanSpeech (Kaggle) | [`MODEL_CARD`](https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/ryan/low/MODEL_CARD) | **CC BY-NC-SA 4.0** (non-commercial, share-alike). |
| `en_US-amy-low`, `en_US-danny-low`, `en_US-kathleen-low` | Finetuned from `en_US-ryan-low` (`MODEL_CARD` lineage) | [`amy`](https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/amy/low/MODEL_CARD), [`kathleen`](https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/kathleen/low/MODEL_CARD) | Inherit potential **CC BY-NC-SA 4.0** restrictions from the `ryan-low` base checkpoint. |
| `en_US-hfc_male-medium`, `en_US-hfc_female-medium` | Hi-Fi Captain (NICT) | [`hfc_male`](https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/hfc_male/medium/MODEL_CARD), [`hfc_female`](https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/hfc_female/medium/MODEL_CARD) | **CC BY-NC-SA 4.0**. |
| `en_US-arctic-medium` | CMU ARCTIC (18 speakers) | [`MODEL_CARD`](https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/arctic/medium/MODEL_CARD) | 7 original speakers (`awb`, `bdl`, `clb`, `jmk`, `ksp`, `rms`, `slt`) use the permissive CMU license, **but** 11 additional speakers lack a license statement in the `MODEL_CARD`, and it is finetuned from `hifi_tts_92` (CC BY 4.0). |

## Future Engine Candidate: Kokoro

| Component | Source | License | Caveat |
| --- | --- | --- | --- |
| **Kokoro-82M** (weights) | Hugging Face / `hexgrad/Kokoro-82M` | **Apache-2.0** | Permissive model weights. |
| **G2P (phonemizer)** | Depends on runtime | Varies | Pairing Kokoro with `espeak-ng` reintroduces **GPL-3.0-or-later** obligations. To stay purely permissive (Apache/MIT), evaluate a permissive G2P such as **Misaki** (e.g. via Swift MLX or CoreML ports). |

`LocalTTSCore` defines the `TTSEngine` protocol and includes `KokoroEnginePlaceholder` in `EngineRegistry` so Kokoro can be wired in later without modifying the UI or `AVAudioEngine` playback layer.
