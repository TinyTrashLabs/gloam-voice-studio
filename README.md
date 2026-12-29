# Gloam Voice Studio

Clone a voice from a few seconds of speech and hear anything read back in it, entirely on your device. No account, nothing uploaded. Native macOS voice cloning studio for Apple Silicon, built on MLX and the Neural Engine, with an optional OpenAI-compatible API server.

![Gloam Voice Studio on the Mac](store/screenshots/mac/en-US/01-studio.png)

| | |
|---|---|
| **Mac app (this repo)** | Free, no in-app purchases, [MIT license](LICENSE). [Mac App Store](https://apps.apple.com/app/id6786521434) · [gloam.fm/studio/mac](https://gloam.fm/studio/mac/) |
| **iPhone and iPad app** | Free to download, with seven included voices. Cloning your own voice is free to try; keeping it is a one-time $2.99, with no subscription. **Closed source**, built on the open-source libraries in this repo (see below). [App Store](https://apps.apple.com/app/id6786521434) · [gloam.fm/studio](https://gloam.fm/studio/) |

A voice made in one opens in the other as a `.gvoice` pack (AirDrop works).

**Documentation:** [App Guide](docs/app-guide.md) · [HTTP API](docs/api.md) · [MCP Server](docs/mcp.md)

## Overview

Gloam Voice Studio is a SwiftUI macOS app that clones voices using optimized ML models on Apple Silicon (M-series chips). All processing happens locally—no audio leaves your Mac. Several synthesis backends are available:

- **Chatterbox** — Fast, lightweight real-time factor (RTF) ~2–3×
- **Chatterbox-Turbo** — Higher quality, RTF ~1–2×
- **Fish S2-Pro** — Premium quality, research/personal use license
- **Breeze TTS 2** — BreezeBlue's 3B English + Chinese model: clone a voice, design one from a description, or do both at once to direct a cloned voice's tone and pace (`breeze-tts-2`). Inline `(laugh)`-style sounds. Non-commercial license that covers the generated audio too.
- **Qwen3-TTS** — A multilingual family: clone a voice (`qwen3-0.6b` / `qwen3-1.7b`), invent one from a natural-language description (`qwen3-design`), or direct a preset speaker with natural-language instructions (`qwen3-custom`). See [`docs/gloam-fm-qwen-controls-handoff.md`](docs/gloam-fm-qwen-controls-handoff.md) for the API control surface.
- **SuperTonic 3** — Very fast, on the GPU or the Neural Engine. Make a voice from 20 to 40 seconds of speech in about a minute, on your Mac; you get a normal SuperTonic style file. Open RAIL-M license with use restrictions.
- **Dia2** — Two speakers in one streaming pass: a whole exchange with real turn-taking, overlaps and nonverbal tags like `(laughs)`, rather than two single-voice takes stitched together. English only, 24 kHz, Apache-2.0. Defaults to the 2B tier with a lighter 1B tier for smaller machines. Reachable over the [HTTP API](docs/api.md) as well as Script mode and Chat.

Chatterbox and Chatterbox-Turbo use MIT-licensed weights. Fish S2-Pro weights are under the Fish Audio Research License; the app downloads them from HuggingFace under your own acceptance of the license terms.

## The iPhone app and what is open

The iPhone and iPad app is **not** open source. It is built on libraries from this repo, which it pulls in as Swift packages by URL. They are published under this repo's MIT license:

- **EngineKit**: the synthesis engine and model loading.
- **GVoiceKit**: the `.gvoice` voice-pack format, so a pack reads and writes the same on both devices.
- **QwenANE**: Qwen3-TTS 0.6B on the Apple Neural Engine through Core ML.
- **GloamVoiceEditing**: the shared voice-editing rules (takes, reference window, recording and render checks).

The iPhone app's screens, News, summaries and the rest of its interface are closed source. Model weights keep their own licenses (see [License](#license)).

## Features

- **Chat with your voices** — an on-device LLM answers as a voice's persona and speaks while the reply generates; push-to-talk input, vision models, per-voice personas. See the [App Guide](docs/app-guide.md).
- **Agent integration** — OpenAI-compatible [HTTP API](docs/api.md) plus an [MCP server](docs/mcp.md) so agents like Claude Code can speak in your voices.
- **Voice Import & Export** — Create, edit, and export voices as `.gvoice` packs (interchange format with the Python sibling project).
- **Reference Audio & Transcription** — Record or drop reference clips; optional transcript hints improve quality.
- **Emotion & Speed Control** — Generate with five emotion variants (flat, neutral, warm, excited, hype); adjust playback speed 0.5× to 2.0×.
- **A/B Variants** — Generate two takes side-by-side; compare waveforms and playback.
- **History** — Browse all generated takes with metadata (backend, voice, emotion, RTF). Play or delete entries. Reuse any entry to repopulate the studio editor.
- **Model Downloads** — Download weights in-app with progress indication. Automatic preflight storage check.
- **Local API Server** — Optional OpenAI-compatible HTTP + MCP server (off by default; loopback-only, port 8790 by default, when enabled). A separate "Allow other devices on this network" opt-in binds all interfaces instead and requires a bearer token on every request.
- **Sandbox** — Minimal entitlements; data lives entirely in the Application Support directory.
- **Speech-to-text, fully on-device** — reference clips auto-transcribe when you
  record or drop them, every editor has a dictate button, and File → Transcribe
  Audio… (⇧⌘T) converts any audio file to text. Apple's built-in recognizer by
  default; downloadable Whisper models (Settings → Speech) for harder audio.
  Audio never leaves the Mac.

### Voice Lab

- **Script sessions** — Multi-line script editor with per-line voice and emotion direction; lines can be reordered at will.
- **Persistent takes** — Each generated take is saved to disk (WAV + JSON session); takes survive app relaunches and are browsable per line.
- **Batch generation** — Generate all lines in a script session serially with a single click; per-line status indicators (queued → generating → done/failed).
- **Stitched export** — Export the full script as one WAV: starred (or newest) take per line, configurable silence gap between lines, optional peak normalization to −0.18 dBFS.
- **Direction overrides** — Per-session temperature and exaggeration knobs that override emotion presets for capable backends (Fish S2-Pro: temperature; Chatterbox: exaggeration).
- **History reuse** — One-click "Reuse" in the history browser repopulates the studio editor (text, voice, emotion, backend) from any past generation.

## Architecture

```
App (SwiftUI)
  ├─ EngineKit (synthesis engine, model loading)
  ├─ StudioKit (voice library, history store, .gvoice I/O, WAV encoding)
  │    └─ mlx-audio-swift + EngineKit/MLXSpeechModel (on-device synthesis)
  │    └─ HuggingFace (model downloading)
  └─ SpeechKit (on-device speech-to-text: Apple speech / WhisperKit)
```

The `AppModel` owns the engine, voices store, history store, and optional API server. UI-test mode swaps in a fake provider for fast XCUITest runs without weights.

## Build & Install

### Requirements

- macOS 14+ (Apple Silicon only)
- Xcode 16+
- `xcodegen` 2.45.4+

### Steps

```bash
# Install xcodegen if not present
brew install xcodegen

# Generate Xcode project from project.yml
xcodegen generate

# Build (Debug)
xcodebuild build -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio \
  -configuration Debug -destination 'platform=macOS' -derivedDataPath build-app \
  CODE_SIGN_IDENTITY=- 2>&1 | tail -5

# Or build Release
xcodebuild build -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio \
  -configuration Release -destination 'platform=macOS' -derivedDataPath build-app \
  CODE_SIGN_IDENTITY=- 2>&1 | tail -5

# Run (opens the app)
open build-app/Build/Products/Debug/GloamVoiceStudio.app
# or
open build-app/Build/Products/Release/GloamVoiceStudio.app
```

### Package Tests

The underlying EngineKit and StudioKit packages have unit test suites. The default run is the fast one:

```bash
swift test
```

Model-backed Qwen tests run only with `QWEN_ANE_MODELS` pointing at a model set (e.g.
`~/Library/Application Support/GloamVoiceStudio/Models/qwen3-0.6b-ane`), and even then the default run keeps only
the fast checks (pure logic, RNG parity, header/table parsing, a few frame-capped smoke renders on one shared engine).
Full-line renders, Python/ORT parity, timing/measurement runs and the ~60 s Benson session render are opt-in with
`QWEN_SLOW_TESTS=1`. Run the full model suite, optimised, before merging any engine change:

```bash
QWEN_SLOW_TESTS=1 QWEN_ANE_MODELS=... GLOAM_QWEN_ANE_MODELS=... swift test -c release --filter QwenANE
```

(Lux/Supertonic live tests are likewise opt-in with `ENGINEKIT_LIVE_TESTS=1`.)

### UI Tests

```bash
xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio \
  -destination 'platform=macOS' -derivedDataPath build-app CODE_SIGN_IDENTITY=-
```

## Integration with gloam-voice-engine

The Python sibling project `gloam-voice-engine` (published separately) is a backend server and a source of voice data.

**Interchange Format:** Both projects use `.gvoice` packs (ZIP archives containing `meta.json` and `ref.wav`). You can:
- Export a voice from the macOS app and import it into the Python project.
- Export voices from the Python project and import them into the macOS app.

**API Contract:** Both projects offer OpenAI-compatible `/synthesize` endpoints so they can drive each other programmatically.

## Data Storage

All app data is stored in the macOS sandbox container:

- `~/Library/Application Support/Gloam Voice Studio/Voices/` — Voice library (one folder per voice, containing `meta.json` and `ref.wav`).
- `~/Library/Application Support/Gloam Voice Studio/History/` — Generated audio clips and metadata.
- `~/Library/Application Support/Gloam Voice Studio/Models/` — Downloaded ML weights (chatterbox, chatterbox-turbo, fish-s2-pro, and other backend folders).

No data is uploaded or synced to external services.

## License

Gloam Voice Studio itself is published under the [MIT License](LICENSE).

Model weights are licensed separately:
- **Chatterbox & Chatterbox-Turbo:** MIT
- **Qwen3-TTS:** [Apache-2.0](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-Base) (commercial use permitted)
- **Fish S2-Pro:** [Fish Audio Research License](https://huggingface.co/fishaudio/fish-speech-1.5) (personal/research use; commercial use requires a license from business@fish.audio)
- **Breeze TTS 2:** [BreezeBlue Research and Non-Commercial License](https://huggingface.co/BreezeBlue/Breeze-TTS-2) — weights *and* the audio you generate locally are research/non-commercial only; a BreezeBlue subscription does not grant commercial rights to self-hosted output. The app downloads the [mlx-community conversions](https://huggingface.co/mlx-community/Breeze-TTS-2-mlx-8bit) and requires an explicit in-app acknowledgement first.
- **Kokoro:** [Apache-2.0](https://huggingface.co/hexgrad/Kokoro-82M) (commercial use permitted)
- **Dia2:** [Apache-2.0](https://huggingface.co/nari-labs/Dia2) (commercial use permitted)
- **SuperTonic:** [BigScience Open RAIL-M](https://huggingface.co/Supertone/supertonic-3) — permissive on IP, but carries use-based restrictions (no impersonation/deepfakes without consent, no harassment or disinformation, and more); the app requires an explicit in-app acknowledgement before downloading. See [`docs/supertonic-licensing.md`](docs/supertonic-licensing.md). Making a SuperTonic voice also downloads [Flávio De Melo's speech encoder](https://huggingface.co/fdemelo/open-supertonic2-pytorch), [converted to MLX](https://huggingface.co/tinytrashlabs/supertonic-3-voice-encoder), under the same license; some of its training recordings carry non-commercial terms, and it is unsettled whether those reach the weights.
- **pocket-tts (Kyutai Pocket TTS):** weights are CC-BY-4.0; the bundled sherpa-onnx runtime library that runs them (`App/Vendor/sherpa-onnx/`) is Apache-2.0 and ships inside the app bundle — see [`App/Vendor/sherpa-onnx/README.md`](App/Vendor/sherpa-onnx/README.md).
- **LuxTTS:** not currently downloadable in-app (requires pre-converted local weights).

## Contributing

Contributions are welcome! Please read [CONTRIBUTING.md](CONTRIBUTING.md) for
build instructions and conventions, and note our [Code of
Conduct](CODE_OF_CONDUCT.md). Open issues or pull requests on GitHub.

## Acknowledgments

- Built with [SwiftUI](https://developer.apple.com/swiftui/), [MLX (Apple)](https://github.com/ml-explore/mlx-swift), and [mlx-audio-swift](https://github.com/TinyTrashLabs/mlx-audio-swift).
- Voice synthesis models from [Fish Audio](https://fish.audio), [CoquiTTS](https://github.com/coqui-ai/TTS), and community contributors.
