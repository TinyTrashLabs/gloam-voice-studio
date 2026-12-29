// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "gloam-voice-studio",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "EngineKit", targets: ["EngineKit"]),
        .library(name: "StudioKit", targets: ["StudioKit"]),
        // The .gvoice format, on its own so an app can read and write packs
        // without dragging in MLX, ONNX, WhisperKit or an HTTP server. This is
        // what gloam-voice-studio-ios depends on.
        .library(name: "GVoiceKit", targets: ["GVoiceKit"]),
        .library(name: "GVoiceProductionKit", targets: ["GVoiceProductionKit"]),
        .library(name: "GVoiceDemucsKit", targets: ["GVoiceDemucsKit"]),
        .library(name: "SpeechKit", targets: ["SpeechKit"]),
        .library(name: "NewsKit", targets: ["NewsKit"]),
        // Qwen3-TTS 0.6B on the Neural Engine (Core ML). Foundation + CoreML +
        // Accelerate ONLY: no MLX, no ONNX Runtime, so the iOS radio app and
        // the Studio apps can link it alone.
        .library(name: "QwenANE", targets: ["QwenANE"]),
        // Character-voice effects. Foundation + Accelerate + one C shim ONLY —
        // deliberately no EngineKit, so the Furby control app (and anything
        // else) can get a voice changer without linking a TTS stack.
        .library(name: "VoiceFXKit", targets: ["VoiceFXKit"]),
        // Who is talking: speech -> voiceprint. Foundation + CoreML only; the app ships the model.
        .library(name: "VoiceID", targets: ["VoiceID"]),
        // The shared voice-editing API every app uses (iPhone, Mac Studio,
        // radio): the rules (recording/render checks, takes, reference window,
        // clip import, user-facing errors), the `VoiceLibraryStore` protocol a
        // host implements, `VoiceEditorCapabilities` and the headless models.
        // No SwiftUI, no views: apps own their screens; behaviour lives here.
        // GVoiceKit + Foundation/AVFoundation/Accelerate -- no EngineKit, so
        // it links on iOS and macOS without MLX.
        .library(name: "GloamVoiceEditing", targets: ["GloamVoiceEditing"]),
        // Reference SwiftUI screens over GloamVoiceEditing (re-exported):
        // detail/advanced screens, takes, reference window, avatar, pack share.
        // An app may use them or draw its own over the same API.
        .library(name: "GloamVoiceUI", targets: ["GloamVoiceUI"]),
    ],
    dependencies: [
        // Vendored fork of Blaizzy/mlx-audio-swift with the Chatterbox regular-model
        // reference-parity fixes (rounds 1–3): dropped S3Gen attn biases, RNG clobber,
        // eval-mode, S3Tokenizer rotary, ODE steps, stft center, HiFT lrelu slope, the
        // torchaudio-matching 16k/24k resampler, and fresh flow noise; plus the
        // T3 token cap on the reference-clip path so a high-exaggeration line can't
        // run away past EOS (PR #3). See TinyTrashLabs/mlx-audio-swift and
        // docs/chatterbox-quality-todo.md.
        // Pinned to the merge commit of TinyTrashLabs/mlx-audio-swift#5 (merged into
        // main), which adds the native-MLX SuperTonic 3 model (model_type "supertonic").
        // Bumped 2026-08-23 to the paced-vocoder-decode merge (our #6): the Qwen
        // batch path now decodes in 50-token passes with 20ms gaps BY DEFAULT —
        // the end-of-generation 24s-per-pass Metal bursts audibly glitched any
        // co-resident audio playback (gloam-dj #297; A/B'd 3/3 crackle → 3/3
        // clean). Tunable via qwenDecodeChunkTokens/qwenDecodePaceMs defaults
        // or MLX_AUDIO_QWEN_DECODE_* env; explicit paceMs=0 disables.
        // Bumped 2026-08-25 to the custom-style-path merge (our #7): supertonic
        // accepts an absolute {style_ttl, style_dp} .json path as `voice`, so
        // .gvoice packs' baked supertonic renditions actually drive synthesis.
        // Bumped 2026-09-02 to the Dia2 merge (our #8): Nari Labs' streaming
        // two-speaker dialogue model (model_type "dia2"), English only, Mimi
        // codec at 24 kHz, with prefix conditioning driven by word timings.
        // Includes our #9: the 8-bit tier — the one this app downloads by
        // default — did not load at all before it.
        // Bumped 2026-09-03 to the Dia2 parity fix (our #10): top-k sampling
        // now retains the complete candidate set, BOS fallback matches the
        // reference, and delayed codebooks are gathered from the right frame.
        // Then to our #11, which is what makes prefix conditioning work at
        // all: local Dia2 directories load, the reference audio no longer
        // bleeds into the opening, Mimi stays warm across that boundary, and
        // -- the one that mattered -- the forced new-word schedule is derived
        // from the same clamped word start the entry is built from. Without
        // that clamp a fifth of a prefix's words were dropped from the text
        // stream while their audio was still being teacher-forced, so a
        // speaker never bound firmly to its voice: an 8s male reference came
        // back at 200 Hz, or as the other speaker outright.
        // NOTE: this is #11's branch head, not main. Repin to the merge
        // commit once TinyTrashLabs/mlx-audio-swift#11 lands.
        // Pinned to fix/dia2-rope-context-overflow's head (pushed 2026-09-07):
        // the revision the iOS engine spike measured EngineKit's LuxTTS against,
        // and the one gloam-voice-studio-ios pins this package at by URL. A
        // path override here breaks every URL consumer (SwiftPM resolves the
        // path relative to the checkout, which has no sibling), so for LOCAL
        // Dia2 work add `.package(path: "../mlx-audio-swift")` above this line
        // — SwiftPM prefers a path over a URL pin for the same identity — and
        // drop it again before pushing.
        // spike/qwen-ios-speed head (2026-09-09): fused RoPE, greedy sub-codes
        // and the hybrid fused decoder step (Qwen3TTSModel.fusedLayers) that
        // put Qwen3-TTS 0.6B at real time on the iPhone 15 Pro. All behind
        // statics that default off, so the Mac app is unchanged.
        // a206f70 (2026-09-26) adds the 8-bit fused step,
        // frame pipelining and the async-decode silence-stop fix.
        // e6b2a99 (2026-10-03, feat/breeze-tts) is a206f70 plus Breeze TTS 2
        // (upstream Blaizzy/mlx-audio-swift#255, model_type "breeze") — the
        // `breeze-tts-2` backend — with an adjustable CFG scale
        // (BreezeTTSModel.cfgScaleOverride), a cached reference prefix,
        // static sampler defaults and tested guidance rules. No other model
        // touched.
        // eac586e (2026-10-03, feat/breeze-tts) defaults Breeze's repetition
        // penalty to upstream's 1.1: at 1.0 a take could loop on a silent
        // frame and leave 10 s+ of dead air at a "(clears throat)".
        // b4c683a (2026-10-03, feat/breeze-tts) adds identity strength
        // (BreezeTTSModel.referenceGuidanceOverride, upstream's dual CFG).
        // cf35145 (2026-10-03) is the fork's main merging #13 (Breeze, all of
        // the above) onto 60c05fe, #14's fix for the first-word crack in
        // streamed Qwen (the decoder is primed with the ICL reference codes).
        // 233c0d7 (2026-10-04, #16) adds part-to-part continuation for MLX
        // Qwen (`continuing(_:previousText:previousCodes:)`, `lastGeneratedCodes`,
        // `framesPerTextToken`), additive: the iPhone app renders a long read as
        // one performance like QwenTalkSession.
        // afac37c (2026-12-28, #21) makes SuperTonic voices from a recording
        // (`SupertonicVoiceFitter`) and reloads a style remade in place.
        .package(
            url: "https://github.com/TinyTrashLabs/mlx-audio-swift.git",
            revision: "afac37cd0a19bd1e4a82e44c4924c51f6e60a8db"),
        .package(url: "https://github.com/ml-explore/mlx-swift.git", .upToNextMajor(from: "0.30.6")),
        // Pinned to the commit that merges upstream #390 (the Gemma4 VLM
        // kvSharedOnly fix so QAT checkpoints — gemma-4-e2b/e4b — load; our own
        // #402 was closed as a duplicate in favor of #390). No tagged release
        // includes it yet, so pin the exact commit rather than wait; repin to a
        // real release once ml-explore/mlx-swift-lm cuts one past 2026-07-10.
        // mlx-audio-swift's own mlx-swift-lm dependency (above) is pinned to the
        // same commit (TinyTrashLabs/mlx-audio-swift#4) so both chains agree —
        // otherwise SwiftPM sees two remotes for one package identity.
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git",
                revision: "09deb8c4e9056fcd76b60718bb50325d1730572b"),
        // HuggingFace Hub client + Tokenizers — back the mlx-swift-lm #huggingFace…
        // macros (mlx-swift-lm 3.x ships the integration as macros the consumer
        // wires to concrete impls, not a bundled dependency). Both are already in
        // the resolved graph transitively (via mlx-audio-swift / WhisperKit).
        .package(url: "https://github.com/huggingface/swift-huggingface.git", .upToNextMinor(from: "0.9.0")),
        .package(url: "https://github.com/huggingface/swift-transformers.git", .upToNextMinor(from: "1.3.3")),
        // Pin swift-jinja below 2.4.0. 2.4.0 re-keyed `Jinja.Value.object` from
        // `[String: Value]` to `[ObjectKey: Value]`, which swift-transformers 1.3.3's
        // Config.swift does not compile against (String vs ObjectKey). Our own lock
        // and the macOS app hold 2.3.6, but a fresh consumer resolve (the iOS app)
        // grabbed 2.4.0 and broke the build. Constrain here so EVERY consumer's
        // resolution lands on the compatible 2.3.6.
        .package(url: "https://github.com/huggingface/swift-jinja.git", "2.0.0" ..< "2.4.0"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", .upToNextMinor(from: "0.9.19")),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", .upToNextMajor(from: "2.5.0")),
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", .upToNextMajor(from: "1.0.0")),
        // ONNX Runtime, so LuxTTS can run the SAME int8 graphs the iOS apps ship
        // (gloam-voice-studio-ios, gloam-dj) alongside this repo's native MLX
        // implementation. Without it there is no way to A/B the two on one
        // machine, and every quality question about the iOS port has to be
        // argued from measurements instead of listened to.
        // TinyTrashLabs mirror: microsoft's repo and download.onnxruntime.ai
        // stopped serving in 2026-11 (see the mirror's TTL-MIRROR.md).
        .package(url: "https://github.com/TinyTrashLabs/onnxruntime-swift-package-manager.git",
                 exact: "1.20.1"),
    ],
    targets: [
        .target(
            name: "NewsKit",
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "NewsKitTests",
            dependencies: ["NewsKit"],
            resources: [.copy("Fixtures")]
        ),
        // Header-only: vendors sherpa-onnx's c-api.h for the C struct layouts.
        // The dylib is fetched by scripts/fetch-pocket-tts.sh and dlopen'd at
        // runtime — see Sources/CSherpaOnnx/shim.c for why it isn't linked.
        .target(
            name: "CSherpaOnnx",
            path: "Sources/CSherpaOnnx"
        ),
        // Header-only: vendors ONNX Runtime's onnxruntime_c_api.h so
        // LuxOnnxEngine can reach the C API's memory-lifecycle knobs
        // (DisableCpuMemArena etc.) that the ObjC surface hides. The symbols
        // come from the same onnxruntime.xcframework linked below — see
        // Sources/COnnxRuntime/shim.c.
        .target(
            name: "COnnxRuntime",
            path: "Sources/COnnxRuntime"
        ),
        // signalsmith-stretch (MIT) behind a C API. Headers are vendored under
        // Sources/CSignalsmithStretch/vendor by scripts/fetch-signalsmith.sh —
        // committed, like CSherpaOnnx's include/. Accelerate backs its FFT.
        .target(
            name: "CSignalsmithStretch",
            path: "Sources/CSignalsmithStretch",
            exclude: [
                // Multi-arch xsimd dispatch shim — only meant to be compiled
                // when SIGNALSMITH_USE_XSIMD_DISPATCH is set; unconditionally
                // #errors otherwise. We use the Accelerate backend instead.
                "vendor/signalsmith-linear/platform/linear-xsimd-dispatch.cpp",
            ],
            cxxSettings: [
                .define("SIGNALSMITH_USE_ACCELERATE", to: "1", .when(platforms: [.macOS, .iOS])),
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
            ]
        ),
        .target(
            name: "VoiceFXKit",
            dependencies: ["CSignalsmithStretch"],
            path: "Sources/VoiceFXKit",
            resources: [.process("Resources")]
        ),
        .target(
            name: "EngineKit",
            dependencies: [
                // ReferenceStandard / ReferenceTail live in GVoiceKit now;
                // EngineKit re-exports it so existing callers compile unchanged.
                "GVoiceKit",
                // qwen3-0.6b-ane: Qwen3-TTS on the Neural Engine (Core ML only).
                "QwenANE",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXRandom", package: "mlx-swift"),
                .product(name: "MLXFFT", package: "mlx-swift"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                // MoE Gemma-4 (gemma-4-26b-a4b) is a `Gemma4ForConditionalGeneration`
                // whose expert/router text stack is implemented only in the VLM
                // factory — the LLM factory's dense Gemma4 dies on its MoE weights.
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                // Linked (though used transitively via Tokenizers) so the swift-jinja
                // < 2.4.0 constraint above is RETAINED when EngineKit is consumed as a
                // dependency. SPM prunes a non-root package's unused dependency
                // declarations, which silently dropped the pin for the iOS app and let
                // jinja float to the incompatible 2.4.0.
                .product(name: "Jinja", package: "swift-jinja"),
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "MLXAudioTTS", package: "mlx-audio-swift"),
                // On-device ASR (AppleTranscriber, zero downloads/network) backs
                // LuxTTS's generate-then-verify retry loop — see LuxOutputVerifier.swift.
                "SpeechKit",
                // The ORT C API, for LuxOnnxEngine — the int8 ONNX LuxTTS path
                // that mirrors what iOS ships, so both can be compared here.
                // macOS ONLY. gloam-dj consumes EngineKit as a local package and
                // vendors its own ONNX Runtime 1.27 xcframework (sherpa-onnx needs
                // that version); pulling this one in unconditionally made Xcode
                // fail with "Multiple commands produce onnxruntime.framework" and
                // broke every iOS build in the sibling repo. The ONNX LuxTTS path
                // exists here to A/B against MLX on a desktop — iOS already has
                // its own ONNX engines and needs nothing from this.
                .product(name: "onnxruntime", package: "onnxruntime-swift-package-manager",
                         condition: .when(platforms: [.macOS])),
                // ORT C API struct layouts for LuxOnnxEngine (header-only).
                "COnnxRuntime",
                // sherpa-onnx C struct layouts for the Pocket TTS backend
                // (PocketSpeechModel dlopens the actual library at runtime).
                "CSherpaOnnx",
                "VoiceFXKit",
            ],
            path: "Sources/EngineKit",
            // convert_weights.py is a one-time dev tool (LuxTTS torch -> safetensors),
            // not compiled or shipped.
            exclude: ["LuxTTS/convert_weights.py"],
            resources: [
                // LuxTTS phoneme vocab (360 entries) consumed by LuxTokenizer.
                .copy("LuxTTS/Resources/tokens.txt")
            ]
        ),
        .testTarget(
            name: "EngineKitTests",
            dependencies: ["EngineKit", "VoiceFXKit"],
            path: "Tests/EngineKitTests"
        ),
        .executableTarget(
            name: "spike",
            dependencies: ["EngineKit", "StudioKit", "GVoiceProductionKit", "GVoiceDemucsKit", "GVoiceKit", "QwenANE"],
            path: "Sources/spike"
        ),
        // The `.gvoice` pack format and nothing else: manifest, zip layout,
        // entry limits, pace/gain rules and the reference loudness standard.
        // Foundation + ZIPFoundation ONLY -- deliberately no EngineKit, so a
        // client gets the format without the engines. docs/gvoice-format.md is
        // normative; this is its only Swift implementation.
        .target(
            name: "GVoiceKit",
            dependencies: [
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ],
            path: "Sources/GVoiceKit"
        ),
        .testTarget(
            name: "GVoiceKitTests",
            dependencies: ["GVoiceKit"],
            path: "Tests/GVoiceKitTests"
        ),
        .target(
            name: "GloamVoiceEditing",
            dependencies: ["GVoiceKit"],
            path: "Sources/GloamVoiceEditing",
            exclude: ["README.md"],
            // Swift 5 mode, as the apps that host it build: the moved code was
            // written under it (global statics, non-Sendable captures).
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "GloamVoiceEditingTests",
            dependencies: ["GloamVoiceEditing", "GVoiceKit"],
            path: "Tests/GloamVoiceEditingTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "GloamVoiceUI",
            dependencies: ["GloamVoiceEditing", "GVoiceKit"],
            path: "Sources/GloamVoiceUI",
            // Swift 5 mode, as the apps that host it build: the moved code was
            // written under it (global statics, non-Sendable captures).
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "GloamVoiceUITests",
            dependencies: ["GloamVoiceUI", "GloamVoiceEditing", "GVoiceKit"],
            path: "Tests/GloamVoiceUITests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "GVoiceProductionKit",
            dependencies: [
                "GVoiceKit",
            ],
            path: "Sources/GVoiceProductionKit"
        ),
        // The in-process MLX Demucs adapter for VoiceStemSeparating. macOS
        // tooling only; an MLX-free iOS app links GVoiceProductionKit alone.
        .target(
            name: "GVoiceDemucsKit",
            dependencies: ["GVoiceProductionKit", "SwiftDemucs"],
            path: "Sources/GVoiceDemucsKit"
        ),
        // MIT-licensed native HTDemucs v4 implementation, vendored from
        // xocialize/demucs-mlx-swift at b490cc1. Compiled here so the portable
        // package keeps its macOS 14 deployment floor (upstream's manifest
        // unnecessarily declares macOS 15; the source uses no 15-only API).
        .target(
            name: "SwiftDemucs",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXFFT", package: "mlx-swift"),
                .product(name: "MLXRandom", package: "mlx-swift"),
            ],
            path: "Sources/SwiftDemucs"
        ),
        .testTarget(
            name: "GVoiceProductionKitTests",
            dependencies: ["GVoiceProductionKit", "GVoiceKit"],
            path: "Tests/GVoiceProductionKitTests"
        ),
        .testTarget(
            name: "GVoiceDemucsKitTests",
            dependencies: ["GVoiceDemucsKit", "GVoiceProductionKit"],
            path: "Tests/GVoiceDemucsKitTests"
        ),
        .target(
            name: "StudioKit",
            dependencies: [
                "GVoiceKit",
                "EngineKit",
                "VoiceFXKit",
                // StudioVoiceEditorStore: the library as the shared editor's store.
                "GloamVoiceEditing",
                // Dia2 needs word timings for a conditioning clip, and the
                // transcriber that produces them lives in SpeechKit.
                "SpeechKit",
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
                .product(name: "Hummingbird", package: "hummingbird"),
            ],
            path: "Sources/StudioKit",
            // Prose about a vendored file, not something to ship in the bundle.
            exclude: ["Article/Resources/README-Readability.md"],
            resources: [
                // Mozilla Readability, run against the rendered DOM by
                // ReadabilityArticleReader. Vendored deliberately: article
                // extraction must work without fetching and evaluating a
                // script off the network at runtime.
                .copy("Article/Resources/Readability.js")
            ]
        ),
        .testTarget(
            name: "StudioKitTests",
            dependencies: [
                "StudioKit",
                "GVoiceKit",
                "GloamVoiceEditing",
                .product(name: "HummingbirdTesting", package: "hummingbird"),
            ],
            path: "Tests/StudioKitTests"
        ),
        // One-off maintenance tool: brings references that are ALREADY on disk up
        // to the loudness standard. VoiceLibrary applies the standard at its
        // write sites, so new voices meet it automatically — existing library
        // voices and the bundled .gvoice packs need this run over them once.
        .executableTarget(
            name: "voice-level",
            dependencies: [
                "StudioKit",
                "EngineKit",   // ReferenceStandard / ReferenceTail
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ],
            path: "Sources/voice-level"
        ),
        .target(
            name: "SpeechKit",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
            ],
            path: "Sources/SpeechKit"
        ),
        .target(
            name: "QwenANE",
            // Voice prep: ReferenceTail (GVoiceKit) and the cleanup pipeline's
            // PreparedReference (GVoiceProductionKit). Both are MLX-free.
            dependencies: ["GVoiceKit", "GVoiceProductionKit"],
            path: "Sources/QwenANE",
            exclude: ["README.md"]
        ),
        .testTarget(
            name: "QwenANETests",
            dependencies: ["QwenANE", "GVoiceKit"],
            path: "Tests/QwenANETests",
            exclude: ["make_reference.py", "make_voice_prep_reference.py"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "SpeechKitTests",
            dependencies: ["SpeechKit"],
            path: "Tests/SpeechKitTests"
        ),
        .target(name: "VoiceID", path: "Sources/VoiceID"),
        .testTarget(name: "VoiceIDTests", dependencies: ["VoiceID"], path: "Tests/VoiceIDTests"),
        .testTarget(
            name: "VoiceFXKitTests",
            dependencies: ["VoiceFXKit"],
            path: "Tests/VoiceFXKitTests"
        ),
    ],
    cxxLanguageStandard: .cxx17
)
