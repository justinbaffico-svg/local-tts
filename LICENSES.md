# Licenses & Provenance

This document separates licensing for the **Local TTS app**, the **Piper engine and its bundled wheel assets/dependencies**, **separate user-obtained voice models**, and the planned future **Kokoro** option.

> **Disclaimer:** This is engineering documentation, not legal advice. LocalTTS v2 ships with **no bundled TTS model** inside the app bundle or repository. User acknowledgment of separate-model notices does **not** resolve, transfer, or waive any developer or distributor legal obligations.

## 1. Core Application, Engine & Runtime Dependencies

| Component | Source / Exact Version | Verified License | Notes / Bundled Notice Obligations |
| --- | --- | --- | --- |
| **Local TTS app** (`Sources/`, `Tests/`, `scripts/`) | This repository ([`LICENSE`](LICENSE)) | **MIT** | Native Swift/AppKit wrapper. Invokes Piper strictly **out-of-process** via `Process` + `stdin`/`stdout` pipes (`Sources/LocalTTSCore/PiperEngine.swift`). Contains **no** bundled `.onnx` models. |
| **`piper-tts`** *(active engine)* | [`OHF-Voice/piper1-gpl` `v1.9.2`](https://github.com/OHF-Voice/piper1-gpl/releases/tag/v1.9.2) (PyPI wheel) | **GPL-3.0-or-later** | `.dist-info/licenses/COPYING`. Installed locally into `.venv/`. |
| **Embedded `espeak-ng`** | Static build inside `espeakbridge.so` + `espeak-ng-data/` ([`espeak-ng`](https://github.com/espeak-ng/espeak-ng) commit `724808c5a83f9ef95fdd0db886ba7ba537ff224a`, patched in `CMakeLists.txt`) | **GPL-3.0-or-later** | Corresponding Source required if redistributing Piper. |
| **`piper_tts/g2pw_onnx.py`** | Bundled inside wheel ([`GitYCC/g2pW`](https://github.com/GitYCC/g2pW)) | **Apache-2.0** | `.dist-info/licenses/licenses/LICENSE.g2pW-Apache-2.0`. |
| **`piper_tts/hebrew/`** (`nakdimon.onnx`) | Bundled inside wheel ([`elazarg/nakdimon`](https://github.com/elazarg/nakdimon)) | **MIT** | Retain `hebrew/LICENSE` & `hebrew/SOURCE` if redistributing unmodified wheel. |
| **`piper_tts/tashkeel/`** (`model.onnx`, 4.8 MB) | Bundled inside wheel ([`mush42/libtashkeel`](https://github.com/mush42/libtashkeel)) | **MIT** (code) / **model caveat** | Code is MIT (trained on `mush42/hareef` MSA data); no separate model-weight license file is bundled in the wheel. |
| **`piper_tts/lithuanian/`** (`lt_kirciai.tsv` + 2 TSVs) | Bundled inside wheel (`meldynamics/liepa-tts`, `svogunas/g2p-lt-lexicon`) | **CC BY 4.0** (`lt_kirciai.tsv`); **GPL-3.0** (other 2 TSVs) | **Attribution required** if redistributing the unmodified wheel (`lithuanian/LICENSE`, `lithuanian/SOURCE`). |
| **`piper_tts/rules/`** (`xh.json`, `st.json`, `tn.json`) | Bundled inside wheel (`orthography2ipa`, `Epitran`, `Unicode CLDR`) | **GPL-3.0-or-later** w/ **Apache-2.0**, **MIT**, **Unicode License v3** | Notices reproduced in `rules/LICENSE` & `rules/SOURCE`. |
| **`onnxruntime`** | `1.32.0` | **MIT** | Retain `onnxruntime/LICENSE` and `onnxruntime/ThirdPartyNotices.txt` (includes third-party notices & LGPL debug reverse-engineering notice). |
| **`pathvalidate`** | `3.3.1` | **MIT** | `.dist-info/licenses/LICENSE`. |
| **`numpy`** | `2.5.5` | `BSD-3-Clause AND 0BSD AND MIT AND Zlib AND CC0-1.0` | Exact `License-Expression` from wheel metadata. |
| **`protobuf`** | `7.37.1` | **BSD-3-Clause** | Transitive dependency of `onnxruntime`. |
| **`flatbuffers`** | `26.12.11` | **Apache-2.0** | Transitive dependency of `onnxruntime`. |
| **`packaging`** | `26.4` | `Apache-2.0 OR BSD-2-Clause` | Transitive dependency of `onnxruntime`. |
| **CPython** | `3.12.11` (python-build-standalone via `uv`) | **PSF-2.0** | Plus bundled native-library notices (OpenSSL, SQLite, etc.) if shipping a relocatable Python runtime. |

Local dev footprint (gitignored, not in `LocalTTS.app`): `.venv/` = 156 MB, `models/piper/` = 121 MB.

### GPL-3.0 Boundary & Redistribution Notes

- `piper-tts` (`OHF-Voice/piper1-gpl`) is **GPL-3.0-or-later**. LocalTTS runs `.venv/bin/piper-tts` strictly out-of-process over `stdin`/`stdout` pipes carrying UTF-8 text and raw Int16 PCM.
- **Open-sourcing the app alone (MIT, no bundled Piper or models):** MIT is GPL-3.0-compatible, and invoking an external CLI via pipes generally points to separate programs under FSF's GPL FAQ (`#MereAggregation` / `#GPLPlugins`).
- **Redistributing a bundle containing `piper-tts`:** Triggers full GPL-3.0 obligations (GPLv3 §§4–6) — verbatim `COPYING`, **Corresponding Source** for `piper-tts==1.9.2` and patched `espeak-ng` (`724808c5...`), and all bundled third-party notices listed above. For closed-source bundled distribution, obtain legal advice before shipping.

## 2. Voice Models (Separate from Engine — NOT Bundled in v2)

Per [`OHF-Voice/piper1-gpl/docs/LICENSING.md`](https://github.com/OHF-Voice/piper1-gpl/blob/main/docs/LICENSING.md) and [`docs/COMMERCIAL_USE.md`](https://github.com/OHF-Voice/piper1-gpl/blob/main/docs/COMMERCIAL_USE.md):

- Piper grants **no license of its own over voice models**.
- Although [`rhasspy/piper-voices`](https://huggingface.co/rhasspy/piper-voices) carries a repo-level Hugging Face YAML tag `license: mit` (with **no root `LICENSE` file**), **voices do NOT share one license**.
- Each `MODEL_CARD`'s `License:` line covers **that voice's own training dataset only** — not the weights and not fine-tune base models. Always walk the `Training` chain back to `"Trained from scratch"`, and ship the `MODEL_CARD` alongside any redistributed `.onnx`.
- LocalTTS v2 stores user-obtained managed models **outside the app bundle** at `~/Library/Application Support/LocalTTS/models/piper/` (or links existing compatible local files in place).

### Local Dev / Reference Voices (Verified against `rhasspy/piper-voices` commit `496a42ec36e99a5b544de784a102fbbb35b9967d`)

| Voice ID | Size / Rate | Dataset & Upstream Card | Verified Lineage & Caveats |
| --- | --- | --- | --- |
| **`en_US-ljspeech-medium`** | 63.5 MB (60.6 MiB) / 22,050 Hz | [LJ Speech v1.1](https://keithito.com/LJ-Speech-Dataset/) — [`MODEL_CARD`](https://huggingface.co/rhasspy/piper-voices/raw/496a42ec36e99a5b544de784a102fbbb35b9967d/en/en_US/ljspeech/medium/MODEL_CARD) | **Public Domain**. Trained from scratch (1,000 epochs, `piper_version: 1.0.0`). Caveat: trainer site `brycebeattie.com` failed DNS lookup on 2026-12-20; US public-domain dedication status can vary outside the US. |
| **`en_US-joe-medium`** | 63.2 MB (60.3 MiB) / 22,050 Hz | [`OHF-Voice/voice-datasets`](https://github.com/OHF-Voice/voice-datasets) — [`MODEL_CARD`](https://huggingface.co/rhasspy/piper-voices/raw/496a42ec36e99a5b544de784a102fbbb35b9967d/en/en_US/joe/medium/MODEL_CARD) | **CC0-1.0** (`README.md`/`CITATION.cff`; no standalone `LICENSE` file). Retrained `1.5.0` checkpoint fine-tuned from `nl_BE-rdh-medium` ([`r-dh/dutch-vl-tts`](https://github.com/r-dh/dutch-vl-tts), **CC0-1.0** `LICENSE` file). |

### Curated Catalog (`Sources/LocalTTSCore/VoiceCatalog.swift`)

The offline curated catalog includes 10 English Piper voices listed in `OHF-Voice/piper1-gpl/docs/COMMERCIAL_USE.md` (with exact byte sizes verified from `voices.json` on 2026-12-20): `en_US-ljspeech-medium`, `en_US-joe-medium`, `en_US-sam-medium` (Apache-2.0 on CC0 `rdh`), `en_US-norman-medium` (Public Domain), `en_US-kristin-medium` (Public Domain), `en_US-john-medium` (Public Domain on `kristin`), `en_US-mike-medium` (CC0 on CC0 `rdh`), `en_US-kathleen-medium` (CC0 dataset on CC BY 4.0 `hifi_tts_92` — **attribution applies**), `en_US-ljspeech-high` (Public Domain), and `en_GB-cori-medium` (CC BY 4.0 on `hifi_tts_92` — **attribution applies**).

### Voices Intentionally Excluded from the Curated Catalog

| Voice(s) | Dataset / Lineage | Upstream Card | Reason Excluded |
| --- | --- | --- | --- |
| `en_US-lessac-low` / `medium` / `high` | Blizzard Challenge 2013 Lessac | [`MODEL_CARD`](https://huggingface.co/rhasspy/piper-voices/raw/496a42ec36e99a5b544de784a102fbbb35b9967d/en/en_US/lessac/medium/MODEL_CARD) | Academic / **research-only** (excludes commercial use). |
| `en_US-ryan-low` / `medium` / `high` | RyanSpeech (Kaggle) | [`MODEL_CARD`](https://huggingface.co/rhasspy/piper-voices/raw/496a42ec36e99a5b544de784a102fbbb35b9967d/en/en_US/ryan/low/MODEL_CARD) | **CC BY-NC-SA 4.0** (non-commercial). |
| `en_US-amy-low`, `en_US-danny-low`, `en_US-kathleen-low` | Fine-tuned from `en_US-ryan-low` | [`amy`](https://huggingface.co/rhasspy/piper-voices/raw/496a42ec36e99a5b544de784a102fbbb35b9967d/en/en_US/amy/low/MODEL_CARD), [`kathleen-low`](https://huggingface.co/rhasspy/piper-voices/raw/496a42ec36e99a5b544de784a102fbbb35b9967d/en/en_US/kathleen/low/MODEL_CARD) | Inherit potential **CC BY-NC-SA 4.0** restrictions (`kathleen-medium` is the retrained `hifi_tts_92` version). |
| `en_US-hfc_male-medium`, `en_US-hfc_female-medium` | Hi-Fi Captain (NICT) | [`hfc_male`](https://huggingface.co/rhasspy/piper-voices/raw/496a42ec36e99a5b544de784a102fbbb35b9967d/en/en_US/hfc_male/medium/MODEL_CARD), [`hfc_female`](https://huggingface.co/rhasspy/piper-voices/raw/496a42ec36e99a5b544de784a102fbbb35b9967d/en/en_US/hfc_female/medium/MODEL_CARD) | **CC BY-NC-SA 4.0**. |
| `en_US-arctic-medium` | CMU ARCTIC (18 speakers) | [`MODEL_CARD`](https://huggingface.co/rhasspy/piper-voices/raw/496a42ec36e99a5b544de784a102fbbb35b9967d/en/en_US/arctic/medium/MODEL_CARD) | 11 of 18 speakers lack a license statement; fine-tuned from `hifi_tts_92` (CC BY 4.0). |

## 3. Future Engine Candidate: Kokoro

| Component | Source | License | Caveat |
| --- | --- | --- | --- |
| **Kokoro-82M** (weights) | [`hexgrad/Kokoro-82M`](https://huggingface.co/hexgrad/Kokoro-82M) (`f3ff3571791e39611d31c381e3a41a3af07b4987`) | **Apache-2.0** | `base_model: yl4579/StyleTTS2-LJSpeech`. Not installed in v2. |
| **G2P (phonemizer)** | Depends on runtime | Varies | Pairing with `espeak-ng` reintroduces **GPL-3.0-or-later**. Use a permissive G2P (e.g., Misaki) to remain Apache/MIT end-to-end. |

## 4. Open Legal Uncertainties

- Whether trained neural weights (`.onnx`) are legally derivative works of their training corpora (unsettled law).
- Absence of an explicit separate weight-license grant from Piper (`rhasspy/piper-voices` has no root `LICENSE` file; `brycebeattie.com` is unreachable).
- Non-copyright rights (speaker publicity/voice-likeness/biometric rights, missing public individual speaker release forms for `OHF-Voice/voice-datasets` and `r-dh/dutch-vl-tts`, and non-US treatment of US public-domain dedications).
- Exact model-weight / training-data license for `piper_tts/tashkeel/model.onnx` bundled in the unmodified `piper-tts` wheel.
