import EngineKit
import Foundation
import Speech
import MLX
import MLXFFT
import StudioKit
import SpeechKit
import GVoiceProductionKit
import QwenANE

if CommandLine.arguments.dropFirst().first == "qwen-ane-stress" {
    do {
        try runQwenStress(Array(CommandLine.arguments.dropFirst(2)))
        exit(0)
    } catch {
        die("qwen-ane-stress failed: \(error)")
    }
}

if CommandLine.arguments.dropFirst().first == "qwen-continuity" {
    do {
        try runQwenContinuity(Array(CommandLine.arguments.dropFirst(2)))
        exit(0)
    } catch {
        die("qwen-continuity failed: \(error)")
    }
}

// Prepares a Qwen ANE voice folder (voice.json, ref_codes.npy, spk_embed.npy) from one WAV + its transcript.
if CommandLine.arguments.dropFirst().first == "qwen-prep-wav" {
    var wav: String?, text: String?, models: String?, out: String?
    var it = CommandLine.arguments.dropFirst(2).makeIterator()
    while let a = it.next() {
        switch a {
        case "--wav": wav = it.next()
        case "--text": text = it.next()
        case "--models": models = it.next()
        case "--out": out = it.next()
        default: die("unknown argument \(a)")
        }
    }
    guard let wav, let text, let models, let out else { die("qwen-prep-wav --wav W --text T --models M --out DIR") }
    do {
        let v = try QwenVoicePrep.prepared(referenceWAV: try Data(contentsOf: URL(fileURLWithPath: wav)), transcript: text,
                                           cacheDirectory: URL(fileURLWithPath: out), modelsDirectory: URL(fileURLWithPath: models))
        print("frames \(v.refCodes[0].count)")
        exit(0)
    } catch { die("qwen-prep-wav failed: \(error)") }
}

if CommandLine.arguments.dropFirst().first == "asr-batch" {
    do {
        try await runASRBatch(Array(CommandLine.arguments.dropFirst(2)))
        exit(0)
    } catch {
        die("asr-batch failed: \(error)")
    }
}

if CommandLine.arguments.dropFirst().first == "gvoice-qwen-prep" {
    do {
        try runGVoiceQwenPrep(Array(CommandLine.arguments.dropFirst(2)))
        exit(0)
    } catch {
        die("gvoice-qwen-prep failed: \(error)")
    }
}

if CommandLine.arguments.dropFirst().first == "gvoice-qwen-sections" {
    do {
        try await runGVoiceQwenSections(Array(CommandLine.arguments.dropFirst(2)))
        exit(0)
    } catch {
        die("gvoice-qwen-sections failed: \(error)")
    }
}

if CommandLine.arguments.dropFirst().first == "gvoice-prepare" {
    do {
        try await runGVoicePrepare(Array(CommandLine.arguments.dropFirst(2)))
        exit(0)
    } catch {
        die("gvoice-prepare failed: \(error)")
    }
}

// Times a Dia2 render of one script through the SAME path the app uses, so
// "is MLX faster than the CPU reference" is a measurement and not a belief.
if CommandLine.arguments.dropFirst().first == "dia2-time" {
    let dir = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Group Containers/UT233385J9.fm.gloam/Models/dia2@2b-8bit")
    let line = CommandLine.arguments.dropFirst(2).first
        ?? "[S1] (applause) This article discusses the movement called Birds Aren't Real."
    let cfg = Float(CommandLine.arguments.dropFirst(3).first ?? "2.0") ?? 2.0
    let loadStart = Date()
    let model = try await Dia2Model.load(from: dir)
    print(String(format: "load: %.1fs", Date().timeIntervalSince(loadStart)))
    var config = Dia2GenerationConfig()
    config.cfgScale = cfg
    // Pin the speaker when DIA2_PREFIX names a WAV. Without a prefix Dia2
    // invents a voice per run, so two renders differ in speaker AND in
    // whatever is under test -- which makes an A/B unreadable.
    var prefixes: (speaker1: Dia2PrefixInput?, speaker2: Dia2PrefixInput?) = (nil, nil)
    if let path = ProcessInfo.processInfo.environment["DIA2_PREFIX"] {
        let url = URL(fileURLWithPath: path)
        // Whisper, not AppleTranscriber: only Whisper reports word-level
        // timings, and a prefix without them conditions nothing.
        let whisper = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Caches/Models/whisper/openai_whisper-small")
        let aligner = WhisperWordAligner(transcriber: WhisperTranscriber(modelFolder: whisper))
        let aligned = try await aligner.align(audioURL: url, transcript: nil)
        let samples = try RefAudioCombiner.decodeMono(try Data(contentsOf: url),
                                                     sampleRate: Double(model.sampleRate))
        prefixes.speaker1 = Dia2PrefixInput(
            samples: samples,
            words: aligned.map { Dia2Word(text: $0.w, start: $0.start, end: $0.end) })
        print("prefix: \(aligned.count) words, "
              + String(format: "%.2fs", Double(samples.count) / Double(model.sampleRate)))
    }
    let start = Date()
    let (samples, words) = try await model.generateDialogue(
        script: [line], prefixes: prefixes, config: config)
    let wall = Date().timeIntervalSince(start)
    let seconds = Double(samples.count) / Double(model.sampleRate)
    print(String(format: "cfg %.1f | audio %.2fs | wall %.2fs | %.2fx realtime",
                 cfg, seconds, wall, wall / max(seconds, 0.001)))
    print("words: \(words.map(\.0).joined(separator: " "))")
    if let out = ProcessInfo.processInfo.environment["DIA2_OUT"] {
        let wav = WAVEncoder.encode(pcm16: PCM16.data(from: samples),
                                    sampleRate: model.sampleRate)
        try wav.write(to: URL(fileURLWithPath: out))
        print("wrote \(out)")
    }
    exit(0)
}


// Renders the SAME single-vs-split experiment as the Python reference driver,
// through OUR engine path, so "does our port diverge from the reference" is a
// measurement. Reads the shared turns JSON (identical text on both sides),
// builds Benson(S1)/Midge(S2) prefixes from the pack's CACHED alignment.json
// (no whisper — same timings the reference was fed), splits with the real
// DialoguePlanner, and writes <prefix>_single/_split/_passN.wav.
if CommandLine.arguments.dropFirst().first == "dia2-compare" {
    let a = Array(CommandLine.arguments.dropFirst(2))
    guard a.count >= 3 else { die("dia2-compare <turns.json> <outDir> <namePrefix>") }
    let turnsURL = URL(fileURLWithPath: a[0])
    let outDir = URL(fileURLWithPath: a[1])
    let namePrefix = a[2]
    struct T: Codable { let speaker: Int; let text: String }
    let turns = try JSONDecoder().decode([T].self, from: Data(contentsOf: turnsURL))

    let container = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Group Containers/UT233385J9.fm.gloam")
    let modelDir = container.appendingPathComponent("Models/dia2@2b-8bit")
    let voices = VoiceLibrary(directory: container.appendingPathComponent("Voices"))

    let model = try await Dia2Model.load(from: modelDir)
    let rate = Double(model.sampleRate)

    func prefixInput(_ slug: String) throws -> Dia2PrefixInput {
        guard let words = Dia2Alignment.cached(slug, in: voices), !words.isEmpty else {
            die("no cached alignment.json for \(slug)")
        }
        guard let refURL = try Dia2Alignment.referenceURL(slug, in: voices) else {
            die("no reference audio for \(slug)")
        }
        let samples = try RefAudioCombiner.decodeMono(try Data(contentsOf: refURL), sampleRate: rate)
        print("prefix \(slug): \(words.count)w \(String(format: "%.2fs", Double(samples.count) / rate))")
        return Dia2PrefixInput(
            samples: samples,
            words: words.map { Dia2Word(text: $0.w, start: $0.start, end: $0.end) })
    }
    let prefixes = (speaker1: Optional(try prefixInput("benson")),
                    speaker2: Optional(try prefixInput("midge")))

    // Match the reference driver: cfg 6, text 0.6/50, audio 0.8/50, maxPadding 6.
    var config = Dia2GenerationConfig()
    config.cfgScale = 6
    config.maxPadding = 6

    func tagged(_ idxs: [Int]) -> [String] {
        idxs.map { "[S\(turns[$0].speaker)] \(turns[$0].text)" }
    }
    @discardableResult
    func render(_ script: [String], _ name: String) async throws -> [Float] {
        let started = Date()
        let (samples, _) = try await model.generateDialogue(
            script: script, prefixes: prefixes, config: config)
        let wav = WAVEncoder.encode(pcm16: PCM16.data(from: samples), sampleRate: model.sampleRate)
        try wav.write(to: outDir.appendingPathComponent(name))
        print(String(format: "%@ : audio %.2fs wall %.1fs", name,
                     Double(samples.count) / rate, Date().timeIntervalSince(started)))
        return samples
    }

    let lines = turns.enumerated().map {
        DialogueLine(index: $0.offset, voiceSlug: nil, text: $0.element.text,
                     speakerID: "S\($0.element.speaker)")
    }
    let scenes = DialoguePlanner.scenes(for: lines)
    print("boundaries: \(scenes.map(\.lines)) opens: \(scenes.map { "S\(turns[$0.lines[0]].speaker)" })")

    print("[single]")
    try await render(tagged(Array(turns.indices)), "\(namePrefix)_single.wav")

    print("[split]")
    var joined: [Float] = []
    for (k, sc) in scenes.enumerated() {
        let s = try await render(tagged(sc.lines), "\(namePrefix)_pass\(k + 1).wav")
        joined.append(contentsOf: s)
    }
    let splitWav = WAVEncoder.encode(pcm16: PCM16.data(from: joined), sampleRate: model.sampleRate)
    try splitWav.write(to: outDir.appendingPathComponent("\(namePrefix)_split.wav"))
    print(String(format: "%@_split joined %.2fs", namePrefix, Double(joined.count) / rate))
    exit(0)
}

// Renders a two-voice take through the APP's OWN path -- MLXModelProvider ->
// Dia2SpeechModel -> synthesizeDialogue -- so `DialogueSpeakerBinding` is
// actually exercised. `dia2-compare` above calls the model directly and so
// cannot see the rebinding at all, which is exactly how a pass opening on
// [S2] went unnoticed. Run it once per mode against one spec and one seed:
// `before` reproduces the old behaviour by calling the model directly with the
// script and clips untouched, `after` goes through the provider.
//
//   dia2-bind <spec.json> <outDir> <before|after>
if CommandLine.arguments.dropFirst().first == "dia2-bind" {
    let a = Array(CommandLine.arguments.dropFirst(2))
    guard a.count >= 3, ["before", "after"].contains(a[2]) else {
        die("dia2-bind <spec.json> <outDir> <before|after>")
    }
    struct SpecSpeaker: Decodable { let voice: String }
    struct BindSpec: Decodable {
        let speaker1: SpecSpeaker
        let speaker2: SpecSpeaker
        let seed: UInt64?
        let passes: [[String]]
    }
    let spec = try JSONDecoder().decode(
        BindSpec.self, from: Data(contentsOf: URL(fileURLWithPath: a[0])))
    let outDir = URL(fileURLWithPath: a[1])
    let mode = a[2]

    let container = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Group Containers/UT233385J9.fm.gloam")
    let voices = VoiceLibrary(directory: container.appendingPathComponent("Voices"))
    let rate = BackendID.dia2.spec.defaultSampleRate

    // Same cached alignments the app uses, so the conditioning is identical on
    // both sides and only the binding differs.
    func prefix(_ slug: String) throws -> DialoguePrefix {
        guard let words = Dia2Alignment.cached(slug, in: voices), !words.isEmpty else {
            die("no cached alignment.json for \(slug)")
        }
        guard let refURL = try Dia2Alignment.referenceURL(slug, in: voices) else {
            die("no reference audio for \(slug)")
        }
        let samples = try RefAudioCombiner.decodeMono(try Data(contentsOf: refURL),
                                                     sampleRate: Double(rate))
        return DialoguePrefix(
            samples: samples,
            words: words.map { AlignedWordTiming(text: $0.w, start: $0.start, end: $0.end) })
    }
    let p1 = try prefix(spec.speaker1.voice)
    let p2 = try prefix(spec.speaker2.voice)
    print("prefixes: \(spec.speaker1.voice) \(p1.words.count)w + "
          + "\(spec.speaker2.voice) \(p2.words.count)w | mode \(mode)")

    // `after` goes through the provider the app loads; `before` holds the raw
    // model so it can be called the way the old adapter called it.
    var provider: (any DialogueSpeechModel)?
    var raw: Dia2Model?
    if mode == "after" {
        let modelPath = container.appendingPathComponent("Models/dia2@2b-8bit").path
        let loaded = try await MLXModelProvider(modelPathResolver: { _ in modelPath })
            .loadModel(backend: .dia2)
        guard let dialogue = loaded as? any DialogueSpeechModel else {
            die("dia2 did not load as a dialogue model")
        }
        provider = dialogue
    } else {
        raw = try await Dia2Model.load(
            from: container.appendingPathComponent("Models/dia2@2b-8bit"))
    }

    for (index, pass) in spec.passes.enumerated() {
        let seed = (spec.seed ?? 4242) &+ UInt64(index)
        let started = Date()
        let samples: [Float]
        if let provider {
            samples = try await provider.synthesizeDialogue(
                ProviderDialogueRequest(script: pass, prefixes: [p1, p2],
                                        cfgScale: 6, maxPadding: 6, seed: seed)).samples
        } else {
            // The old adapter: script and clips straight through, untouched.
            var config = Dia2GenerationConfig()
            config.cfgScale = 6
            config.maxPadding = 6
            config.seed = seed
            func input(_ p: DialoguePrefix) -> Dia2PrefixInput {
                Dia2PrefixInput(samples: p.samples,
                                words: p.words.map {
                                    Dia2Word(text: $0.text, start: $0.start, end: $0.end)
                                })
            }
            samples = try await raw!.generateDialogue(
                script: pass, prefixes: (input(p1), input(p2)), config: config).0
        }
        let name = "\(mode).pass\(index + 1).wav"
        try WAVEncoder.encode(pcm16: PCM16.data(from: samples), sampleRate: rate)
            .write(to: outDir.appendingPathComponent(name))
        print(String(format: "pass %d opens %@ seed %llu: %.2fs audio, %.1fs wall -> %@",
                     index + 1, pass.first?.prefix(4).description ?? "?", seed,
                     Double(samples.count) / Double(rate),
                     Date().timeIntervalSince(started), name))
    }
    exit(0)
}


import MLXAudioTTS

// Encodes a few strings with the REAL Dia2 tokenizer and prints the ids, so a
// claim about tag handling is a measurement rather than a reading of the code.
if CommandLine.arguments.dropFirst().first == "dia2-tokens" {
    let dir = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Group Containers/UT233385J9.fm.gloam/Models/dia2@2b-8bit")
    let tokenizer = try await Dia2Tokenizer(modelFolder: dir)
    let samples = [
        "(applause)",
        "(laughs)",
        "[S1] (applause)",
        "[S1] Hello",
        "Real.",
        "can't",
    ]
    for sample in samples {
        print("\(sample.debugDescription) -> \(tokenizer.encode(sample))")
    }
    print("id(of:) (applause) = \(String(describing: tokenizer.id(of: "(applause)")))")
    print("id(of:) (laughs)   = \(String(describing: tokenizer.id(of: "(laughs)")))")
    exit(0)
}


// TEMPORARY debug harness — round-trips a synthetic signal through
// LuxISTFT (forward MLXFFT.rfft, trusted, → LuxISTFT reconstruction, under
// test) to isolate whether the ISTFT+overlap-add math itself is correct,
// independent of the acoustic model. Remove once the LuxTTS vocoder output
// is confirmed to actually sound like speech.
if CommandLine.arguments.dropFirst().first == "test-istft" {
    let nFft = 1024
    let hopLength = 256
    let sr = 24000
    let duration: Float = 2.0
    let n = Int(duration * Float(sr))

    var x = [Float](repeating: 0, count: n)
    for i in 0 ..< n {
        let t = Float(i) / Float(sr)
        x[i] = 0.3 * sin(2 * Float.pi * 220 * t) + 0.2 * sin(2 * Float.pi * 880 * t)
            + 0.05 * Float.random(in: -1 ... 1)
    }
    let signal = MLXArray(x)

    // torch.istft / vocos convention (which LuxISTFT's w/w² normalization
    // assumes): the spectrum is the FFT of a WINDOWED frame, not a raw one —
    // apply the same Hann-ish window LuxISTFT uses to each frame before FFT.
    var winArr = [Float](repeating: 0, count: nFft)
    for i in 0 ..< nFft {
        winArr[i] = 0.5 * (1 - cos(2 * Float.pi * Float(i) / Float(nFft)))
    }
    let win = MLXArray(winArr)

    let frameCount = (n - nFft) / hopLength + 1
    var frames: [MLXArray] = []
    for t in 0 ..< frameCount {
        frames.append(signal[(t * hopLength) ..< (t * hopLength + nFft)] * win)
    }
    let framesArr = stacked(frames, axis: 0).expandedDimensions(axis: 0)  // (1, T, nFft)

    let spec = MLXFFT.rfft(framesArr, axis: -1)
    let specReal = spec.realPart()
    let specImag = spec.imaginaryPart()
    eval(specReal, specImag)

    let istftHead = LuxISTFT(nFft: nFft, hopLength: hopLength)
    let reconstructed = istftHead(specReal, specImag)
    eval(reconstructed)

    let recon = reconstructed.squeezed()
    let reconArr = recon.asArray(Float.self)
    print("reconstructed length: \(reconArr.count), original signal length: \(n)")

    // Search over shifts to see if this is just an alignment-convention
    // mismatch (my test's left-aligned framing vs LuxISTFT's assumed
    // center-padded trim) — for each shift, fit the best least-squares SCALE
    // and report the resulting SNR. A real bug (not just alignment) will show
    // low SNR at EVERY shift; a pure alignment/convention issue will show one
    // shift with high SNR and a scale factor close to some fixed constant.
    let compareCore = 4000
    let midStart = n / 2
    var bestShift = 0
    var bestSNR: Float = -1000
    var bestScale: Float = 0
    for shift in -nFft ... nFft {
        var num: Float = 0
        var den: Float = 0
        var count = 0
        for i in 0 ..< compareCore {
            let xi = midStart + i
            let ri = xi + shift
            guard ri >= 0, ri < reconArr.count, xi < n else { continue }
            num += x[xi] * reconArr[ri]
            den += reconArr[ri] * reconArr[ri]
            count += 1
        }
        guard count > compareCore / 2, den > 1e-9 else { continue }
        let scale = num / den
        var sumSqErr: Float = 0
        var sumSqSig: Float = 0
        for i in 0 ..< compareCore {
            let xi = midStart + i
            let ri = xi + shift
            guard ri >= 0, ri < reconArr.count, xi < n else { continue }
            let err = x[xi] - scale * reconArr[ri]
            sumSqErr += err * err
            sumSqSig += x[xi] * x[xi]
        }
        let snr = 10 * log10(sumSqSig / max(sumSqErr, 1e-12))
        if snr > bestSNR {
            bestSNR = snr
            bestShift = shift
            bestScale = scale
        }
    }
    print("best shift: \(bestShift) samples, best-fit scale: \(bestScale), SNR at best shift: \(bestSNR) dB")
    print("(SNR > 30dB at best shift = correct up to alignment/scale convention; low SNR everywhere = real bug)")
    exit(0)
}

func usage() -> Never {
    // Built as an array rather than one `+` chain: as a single expression this
    // exceeded the type-checker's budget and failed the build outright.
    let llmIDs = LLMBackendID.allCases.map(\.rawValue).joined(separator: "|")
    let lines: [String] = [
        "usage: spike --backend <qwen3-0.6b|qwen3-1.7b|qwen3-design|qwen3-custom|",
        "chatterbox|chatterbox-turbo|fish-s2-pro|breeze-tts-2> --text <text> ",
        "--out <file.wav> [--ref <ref.wav>] [--ref-text <transcript>] ",
        "[--emotion <flat|neutral|warm|excited|hype>] [--speed <s>] [--ack-fish-license] ",
        "[--instruct <natural-language direction>] [--speaker <preset>] [--language <lang>]\n",
        "   or: spike serve-llm <llm-backend-id> [port]   ",
        "(ids: \(llmIDs))\n",
        "   or: spike bakeoff [outPath] [--dry]   ",
        "(default out ./bakeoff-results.md; --dry prints the plan, loads nothing)\n",
        "   or: spike fold-voices --dir <Voices> [--dry]\n",
        "   or: spike gvoice-build --name <name> --slug <slug> --out <path.gvoice> ",
        "[--ref-wav <path>] [--ref-text <text>|--ref-text-file <path>] [--strip-comment-lines] ",
        "[--engine <id>:<file>=<value>]... [--no-source]\n",
        "   or: spike lux-compare --ref <ref.wav> --ref-text <transcript> --text <line> ",
        "--onnx-dir <dir> [--mlx-dir <dir>] [--out-dir <dir>] [--speed <s>]\n",
        "   or: spike pocket --backend <onnx|sherpa> --ref <ref.wav> --text <line> --out <file.wav> ",
        "[--ref-text <transcript>] [--model-dir <dir>] [--seed <n>] ",
        "[--precision <fp32|int8>] [--temp <t>]\n",
    ]
    FileHandle.standardError.write(Data(lines.joined().utf8))
    exit(2)
}

func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

/// Thread-safe last-printed-percent tracker, so the @Sendable progress closure
/// can throttle prints to whole-percent steps without capturing a mutable var.
final class PctTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1
    /// Returns the percent to print, or nil if unchanged since the last print.
    func step(_ fraction: Double) -> Int? {
        let pct = Int(fraction * 100)
        lock.lock(); defer { lock.unlock() }
        guard pct != last else { return nil }
        last = pct
        return pct
    }
}

// MARK: - chat subcommand
//
// `spike chat <llm-backend-id> <llm-model-dir> <prompt> [--speak <tts-model-dir>]`
// — streams a chat reply from a local model dir, printing deltas as they
// arrive. With --speak it also queues each completed sentence through
// synthesizeInterleaved mid-stream, proving the speak-while-generating path
// (paced TokenIterator decode + TTS in the token gaps) against real weights.
if CommandLine.arguments.dropFirst().first == "chat" {
    let sub = Array(CommandLine.arguments.dropFirst(2))
    guard sub.count >= 3, let backend = LLMBackendID(rawValue: sub[0]) else {
        die("chat needs: <llm-backend-id> <llm-model-dir> <prompt> [--speak <tts-model-dir>]")
    }
    let llmDir = URL(fileURLWithPath: sub[1])
    let prompt = sub[2]
    let ttsPath: String? = {
        guard let flag = sub.firstIndex(of: "--speak"), sub.count > flag + 1 else { return nil }
        return sub[flag + 1]
    }()
    let imageURL: URL? = {
        guard let flag = sub.firstIndex(of: "--image"), sub.count > flag + 1 else { return nil }
        return URL(fileURLWithPath: sub[flag + 1])
    }()

    let parallel = sub.contains("--parallel")
    let languageProvider = MLXLanguageModelProvider(modelDirectoryResolver: { _ in llmDir })
    let provider = MLXModelProvider(modelPathResolver: { _ in ttsPath })
    let engine = GloamEngine(provider: provider, languageProvider: languageProvider)
    // --parallel: a SECOND engine owning only the TTS model, so synthesis runs
    // truly concurrently with the first engine's token decode — an experiment
    // probing whether MLX tolerates overlapping inference from two models
    // (loads still don't overlap: we preload TTS before streaming).
    let ttsEngine = parallel
        ? GloamEngine(provider: MLXModelProvider(modelPathResolver: { _ in ttsPath }))
        : engine

    do {
        let request = ChatRequest(
            messages: [ChatTurn(role: .user, content: prompt)], maxTokens: 200,
            imageURLs: imageURL.map { [$0] })
        if parallel, ttsPath != nil {
            // Load TTS up front so only inference overlaps, never loads.
            _ = try await ttsEngine.synthesize(
                backend: .qwen17B, request: SynthesisRequest(text: "warm up."))
            print("[parallel mode: TTS preloaded on second engine]")
        }
        var pendingSpeech = ""
        var synthTasks: [Task<Void, Never>] = []
        let stream = await engine.chatStream(backend: backend, request: request)
        let start = Date()
        for try await event in stream {
            switch event {
            case .delta(let d):
                print(d, terminator: "")
                if ttsPath != nil {
                    pendingSpeech += d
                    let (complete, remainder) = SentenceSplitter.splitStreaming(pendingSpeech)
                    pendingSpeech = remainder
                    for sentence in complete {
                        synthTasks.append(Task {
                            do {
                                let t0 = Date().timeIntervalSince(start)
                                let r = parallel
                                    ? try await ttsEngine.synthesize(
                                        backend: .qwen17B, request: SynthesisRequest(text: sentence))
                                    : try await engine.synthesizeInterleaved(
                                        backend: .qwen17B, request: SynthesisRequest(text: sentence))
                                let t1 = Date().timeIntervalSince(start)
                                print("\n[speak t=\(String(format: "%.1f–%.1f", t0, t1))s "
                                      + "\(r.samples.count) samples] \(sentence)")
                            } catch {
                                print("\n[speak FAILED] \(error)")
                            }
                        })
                    }
                }
            case .finished(let result):
                print("\n---\nfinished: \(result.usage.completionTokens) tokens, "
                      + "\(String(format: "%.1f", result.tokensPerSecond ?? 0)) tok/s, "
                      + "\(String(format: "%.1f", result.wallSeconds))s wall")
            }
        }
        for task in synthTasks { await task.value }
        exit(0)
    } catch {
        die("chat failed: \(error)")
    }
}

// MARK: - serve-llm subcommand
//
// `spike serve-llm <llm-backend-id> [port]` — downloads the LLM if missing,
// then runs the local OpenAI-compatible server on 127.0.0.1:<port> (default
// 8790) so it can be smoke-tested / driven by the Phase 2 bake-off.
if CommandLine.arguments.dropFirst().first == "serve-llm" {
    let sub = Array(CommandLine.arguments.dropFirst(2))
    guard let backendRaw = sub.first else {
        die("serve-llm needs a backend id "
            + "(\(LLMBackendID.allCases.map(\.rawValue).joined(separator: "|")))")
    }
    guard let backend = LLMBackendID(rawValue: backendRaw) else {
        die("unknown llm backend '\(backendRaw)' "
            + "(\(LLMBackendID.allCases.map(\.rawValue).joined(separator: "|")))")
    }
    let port = sub.count > 1 ? (Int(sub[1]) ?? 8790) : 8790

    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Models")
        .appendingPathComponent(backend.diskFolder)

    do {
        let configPresent = FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("config.json").path)
        let weightsPresent = ((try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? [])
            .contains { $0.pathExtension == "safetensors" }
        if !configPresent || !weightsPresent {
            print("downloading \(backend.repoId) → \(dir.path)")
            let tracker = PctTracker()
            try await downloadHFSnapshot(repo: backend.repoId, to: dir) { p in
                if let pct = tracker.step(p) { print("  \(pct)%") }
            }
            print("download complete")
        } else {
            print("model present: \(dir.path)")
        }

        let provider = MLXLanguageModelProvider(modelDirectoryResolver: { _ in dir })
        let voicesDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spike-voices")
        let deps = APIDependencies(
            engine: GloamEngine(provider: MLXModelProvider(), languageProvider: provider),
            voices: VoiceLibrary(directory: voicesDir),
            defaultBackend: .chatterboxTurbo,
            defaultLLM: backend)
        let server = LocalAPIServer(deps: deps)
        try await server.start(port: port)

        // Confirm the listener is actually accepting connections (catches port-in-use).
        try await Task.sleep(for: .milliseconds(700))
        do {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
            req.timeoutInterval = 5
            let (_, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                die("server did not return 200 from /health on port \(port)")
            }
        } catch {
            die("server failed to start on port \(port) (is it already in use?): \(error)")
        }
        print("serving /v1/chat/completions on http://127.0.0.1:\(port)  (model: \(backend.rawValue))")

        // Keep the process alive — start() spawns the server on a detached task.
        while true { try await Task.sleep(for: .seconds(86_400)) }
    } catch {
        die("\(error)")
    }
}

// MARK: - serve-tts subcommand
//
// `spike serve-tts [port] [--voices <dir>] [--models <dir>] [--default <backend-id>] [--prewarm <voice-slug>]
// [--single-lane]` runs the local
// OpenAI-compatible server headlessly with the real MLX provider (and the Neural Engine backend,
// `qwen3-0.6b-ane`, via QwenANEModelLocation), so `/v1/audio/speech` can be measured with curl,
// streamed or not. Voices and models default to the shared Gloam group container the Studio app uses.
if CommandLine.arguments.dropFirst().first == "serve-tts" {
    var port = 8791
    var home = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/UT233385J9.fm.gloam")
    var voicesDir = home.appendingPathComponent("Voices")
    var modelsDir = home.appendingPathComponent("Models")
    var defaultBackend: BackendID = .qwen06BMobile
    var prewarmVoice: String? = nil
    var singleLane = false
    setvbuf(stdout, nil, _IOLBF, 0)      // line-buffer so a redirected log shows the "ready" lines as they happen
    var it = CommandLine.arguments.dropFirst(2).makeIterator()
    while let a = it.next() {
        switch a {
        case "--prewarm": prewarmVoice = it.next()
        case "--single-lane": singleLane = true
        case "--voices": voicesDir = URL(fileURLWithPath: it.next() ?? "")
        case "--models": modelsDir = URL(fileURLWithPath: it.next() ?? "")
        case "--default":
            guard let raw = it.next(), let b = BackendID(rawValue: raw) else { die("--default needs a backend id") }
            defaultBackend = b
        default:
            guard let p = Int(a) else { die("unexpected argument '\(a)'") }
            port = p
        }
    }
    let modelsRoot = modelsDir
    let provider = MLXModelProvider(modelPathResolver: { backend in
        let dir = modelsRoot.appendingPathComponent(backend.diskFolder(quantRaw: nil))
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path) ? dir.path : nil
    })
    // The Neural Engine lane (its own engine and gate) is what lets a qwen3-0.6b-ane request and a GPU
    // request render at once; --single-lane serves everything through one engine, as before.
    let neural = singleLane ? nil : GloamEngine(provider: provider)
    let voiceLibrary = VoiceLibrary(directory: voicesDir)
    let deps = APIDependencies(
        engine: GloamEngine(provider: provider),
        voices: voiceLibrary,
        defaultBackend: defaultBackend,
        neuralEngine: neural)
    let server = LocalAPIServer(deps: deps)
    do {
        try await server.start(port: port)
        if let slug = prewarmVoice {
            // Same as the app's launch prewarm: load the Neural Engine voice and prepare `slug`, in the background.
            let lane = deps.speechLane(for: .qwen06BANE).engine
            Task.detached(priority: .background) {
                let t0 = Date()
                var request = SynthesisRequest(text: "Ready.")
                if let found = try? voiceLibrary.get(slug) { request.refAudioPath = found.refURL.path; request.refText = found.meta.refText }
                do {
                    try await lane.warm(backend: .qwen06BANE, request: request)
                    print(String(format: "prewarm: qwen3-0.6b-ane + voice %@ ready in %.1fs", slug, Date().timeIntervalSince(t0)))
                } catch { print("prewarm failed: \(error)") }
            }
        }
        try await Task.sleep(for: .milliseconds(700))
        print("serving /v1/audio/speech on http://127.0.0.1:\(port)  voices: \(voicesDir.path)  default model: \(defaultBackend.rawValue)")
        while true { try await Task.sleep(for: .seconds(86_400)) }
    } catch {
        die("serve-tts failed: \(error)")
    }
}

// MARK: - lux-phonemes subcommand
//
// `spike lux-phonemes "some text"` — dev aid for the MisakiPhonemizer remap
// table: prints the normalized text, the misaki→espeak-remapped token stream,
// and (when a Homebrew espeak-ng is present) the reference espeak token stream
// for a side-by-side diff.
// MARK: - lux-window subcommand
//
// `spike lux-window --ref <in.wav> --max <seconds> --out <base>`
// Re-cuts a reference clip to a shorter window and writes `<base>.wav` +
// `<base>.txt` with a transcript re-derived from the CUT audio.
//
// Why re-derive rather than truncate the old transcript: LuxTTS sizes its
// output from the prompt's frames-per-token ratio, so a transcript describing
// more speech than the audio contains inflates that ratio and the duration
// prediction runs away with it. Audio and text must describe the same span.
if CommandLine.arguments.dropFirst().first == "lux-window" {
    var refPath: String?, outBase: String?
    var maxSeconds = 15.0
    var it = CommandLine.arguments.dropFirst(2).makeIterator()
    while let flag = it.next() {
        switch flag {
        case "--ref": refPath = it.next()
        case "--out": outBase = it.next()
        case "--max": maxSeconds = Double(it.next() ?? "15") ?? 15
        default: die("lux-window: unknown flag \(flag)")
        }
    }
    guard let refPath, let outBase else {
        die("usage: spike lux-window --ref <in.wav> --out <base> [--max <seconds>]")
    }
    do {
        let samples = try LuxOnnx.loadMono24k(URL(fileURLWithPath: refPath))
        let before = Double(samples.count) / Double(LuxOnnx.sampleRate)
        // Speech Recognition auth: the window's transcript comes from an
        // on-device ASR pass, which needs authorization the first time.
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
            }
        }
        guard let w = await LuxReferenceWindow.pick(
            samples: samples, sampleRate: LuxOnnx.sampleRate,
            refText: "", maxSeconds: maxSeconds)
        else {
            die("lux-window: the reference already fits in \(maxSeconds)s; nothing to window")
        }
        try WAVWriter.write(samples: w.samples, sampleRate: LuxOnnx.sampleRate,
                            to: URL(fileURLWithPath: outBase + ".wav"))
        try w.text.write(to: URL(fileURLWithPath: outBase + ".txt"),
                         atomically: true, encoding: .utf8)
        let words = w.text.split(whereSeparator: { $0.isWhitespace }).count
        print(String(format: "%.2fs -> %.2fs  (%d words, %.2f w/s)  %@.wav/.txt",
                     before, w.seconds, words, Double(words) / w.seconds, outBase))
        print("text: \(w.text)")
    } catch {
        die("lux-window: \(error)")
    }
    exit(0)
}

if CommandLine.arguments.dropFirst().first == "lux-phonemes" {
    guard let text = CommandLine.arguments.dropFirst(2).first else {
        die("usage: spike lux-phonemes \"text\"")
    }
    do {
        let normalized = LuxEnglishTextNormalizer().normalize(text)
        print("normalized: \(normalized)")
        let misaki = try await MisakiPhonemizer.prepared()
        let misakiTokens = try misaki.phonemize(normalized)
        print("misaki : \(misakiTokens.joined())")
        if let espeak = try? EspeakProcessPhonemizer(voice: "en-us") {
            let espeakTokens = try espeak.phonemize(normalized)
            print("espeak : \(espeakTokens.joined())")
        }
    } catch {
        die("\(error)")
    }
    exit(0)
}

// MARK: - lux-compare subcommand
//
// `spike lux-compare --ref <ref.wav> --ref-text <transcript> --text <line>
//      --onnx-dir <dir> [--mlx-dir <dir>] [--out-dir <dir>] [--speed <s>]`
//
// Renders ONE line, from ONE reference, through BOTH LuxTTS engines and writes
// a wav per engine. This exists because the two live in different worlds: MLX
// fp32 here, int8 ONNX on iOS (iOS forbids GPU submission while backgrounded,
// so the phone cannot run the MLX path at all). Every quality argument between
// them was previously made from measurements; this makes it a listening test.
//
// Both paths share LuxTokenizer, so phonemes are identical and the engine is
// the only variable.
if CommandLine.arguments.dropFirst().first == "lux-compare" {
    var refPath: String?, refText: String?, text: String?
    var onnxDir: String?, mlxDir: String?, outDir = "."
    var speed: Float = 1.0
    var it = CommandLine.arguments.dropFirst(2).makeIterator()
    while let flag = it.next() {
        switch flag {
        case "--ref": refPath = it.next()
        case "--ref-text": refText = it.next()
        case "--text": text = it.next()
        case "--onnx-dir": onnxDir = it.next()
        case "--mlx-dir": mlxDir = it.next()
        case "--out-dir": outDir = it.next() ?? "."
        case "--speed": speed = Float(it.next() ?? "1") ?? 1
        default: die("lux-compare: unknown flag \(flag)")
        }
    }
    guard let refPath, let refText, let text else {
        die("usage: spike lux-compare --ref <ref.wav> --ref-text <transcript> --text <line> "
            + "--onnx-dir <dir> [--mlx-dir <dir>] [--out-dir <dir>] [--speed <s>]")
    }

    do {
        // One tokenizer for both engines — the comparison is of inference, not G2P.
        let phonemizer = try await MisakiPhonemizer.prepared()
        let tokenizer = try LuxTokenizer(phonemizer: phonemizer)
        let textIDs = try tokenizer.textToTokenIDs(text).map(Int64.init)
        let promptIDs = try tokenizer.textToTokenIDs(refText).map(Int64.init)
        print("tokens: \(promptIDs.count) prompt, \(textIDs.count) text")

        if let onnxDir {
            let started = Date()
            let engine = try LuxEngine(modelDir: URL(fileURLWithPath: onnxDir))
            let samples24k = try LuxOnnx.loadMono24k(URL(fileURLWithPath: refPath))
            let prompt = try LuxOnnx.encodePrompt(samples24k: samples24k, tokens: promptIDs)
            print("onnx prompt: \(prompt.frames) frames, \(prompt.tokens.count) tokens, "
                  + String(format: "%.2f frames/token", Double(prompt.frames) / Double(max(1, prompt.tokens.count))))
            let (audio, rate) = try engine.synthesize(
                textIDs: textIDs, prompt: prompt, numSteps: 4, speed: speed,
                tShift: 0.5, guidance: 3.0, dualPath48k: true)
            let out = URL(fileURLWithPath: outDir).appendingPathComponent("lux_onnx.wav")
            try WAVWriter.write(samples: audio, sampleRate: rate, to: out)
            print(String(format: "onnx : %.2fs audio @ %d Hz in %.2fs -> %@",
                         Double(audio.count) / Double(rate), rate,
                         Date().timeIntervalSince(started), out.path))
        }

        if let mlxDir {
            let started = Date()
            let model = try await LuxSpeechModel.load(from: URL(fileURLWithPath: mlxDir))
            var req = ProviderRequest(text: text)
            req.refAudioPath = refPath
            req.refText = refText
            req.speed = speed
            let audio = try await model.synthesize(req)
            let out = URL(fileURLWithPath: outDir).appendingPathComponent("lux_mlx.wav")
            // Ask the model its rate. Hardcoding 24 kHz here wrote the MLX take
            // at half its true 48 kHz, which made it play back twice as long and
            // an octave low — and looked exactly like the two engines disagreeing
            // about pace. They do not; both use the same frames-per-token rule.
            let mlxRate = model.sampleRate
            try WAVWriter.write(samples: audio, sampleRate: mlxRate, to: out)
            print(String(format: "mlx  : %.2fs audio @ %d Hz in %.2fs -> %@",
                         Double(audio.count) / Double(mlxRate), mlxRate,
                         Date().timeIntervalSince(started), out.path))
        }
        if onnxDir == nil && mlxDir == nil { die("lux-compare: pass --onnx-dir and/or --mlx-dir") }
    } catch {
        die("lux-compare: \(error)")
    }
    exit(0)
}

// MARK: - lux-bench subcommand
//
// `spike lux-bench --ref <ref.wav> --ref-text <transcript> (--text <line>|--text-file <path>)
//      --onnx-dir <dir> [--max-chunk <n>] [--out <file.wav>] [--stages]`
//
// The chunking bench behind picking `maxChunkChars` for LuxTTS. lux-compare
// renders ONE chunk; the device renders a line as SEVERAL chunks through one
// live engine, re-paying the prompt-region ODE cost per chunk. This replicates
// that loop in-process — same chunker as gloam-dj's SupertonicEngine.chunkText,
// same engine instance across chunks, so peak footprint and total wall time
// mean what they mean on device. `--stages` turns on LuxEngine.stageLog to
// show where each chunk's time goes (text_encoder / fm steps / vocos).
if CommandLine.arguments.dropFirst().first == "lux-bench" {
    var refPath: String?, refText: String?, text: String?
    var onnxDir: String?, outPath: String?
    var maxChunk = 200
    var speed: Float = 1.0
    var stages = false
    var it = CommandLine.arguments.dropFirst(2).makeIterator()
    while let flag = it.next() {
        switch flag {
        case "--ref": refPath = it.next()
        case "--ref-text": refText = it.next()
        case "--text": text = it.next()
        case "--text-file":
            if let p = it.next() {
                text = (try? String(contentsOfFile: p, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        case "--onnx-dir": onnxDir = it.next()
        case "--out": outPath = it.next()
        case "--max-chunk": maxChunk = Int(it.next() ?? "200") ?? 200
        case "--speed": speed = Float(it.next() ?? "1") ?? 1
        case "--stages": stages = true
        default: die("lux-bench: unknown flag \(flag)")
        }
    }
    guard let refPath, let refText, let text, let onnxDir else {
        die("usage: spike lux-bench --ref <ref.wav> --ref-text <transcript> "
            + "(--text <line>|--text-file <path>) --onnx-dir <dir> "
            + "[--max-chunk <n>] [--out <file.wav>] [--stages]")
    }

    // Port of gloam-dj SupertonicEngine.chunkText — sentence split with an
    // abbreviation guard, then greedy packing up to maxLen. Kept verbatim so
    // the bench splits exactly where the device splits.
    func chunkText(_ text: String, maxLen: Int) -> [String] {
        let paras = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let abbrev = ["Mr.", "Mrs.", "Ms.", "Dr.", "Prof.", "Sr.", "Jr.", "Ph.D.",
                      "etc.", "e.g.", "i.e.", "vs.", "Inc.", "Ltd.", "Co.", "Corp.",
                      "St.", "Ave.", "Blvd."]
        var chunks: [String] = []
        for para in paras {
            var sentences: [String] = []
            var current = ""
            let scalars = Array(para)
            var i = 0
            while i < scalars.count {
                current.append(scalars[i])
                let c = scalars[i]
                let atBoundary = (c == "." || c == "!" || c == "?")
                    && i + 1 < scalars.count && scalars[i + 1] == " "
                if atBoundary {
                    let tail = current.split(separator: " ").last.map(String.init) ?? ""
                    let isInitial = tail.count == 2 && tail.hasSuffix(".")
                        && (tail.first?.isUppercase ?? false)
                    if !abbrev.contains(tail) && !isInitial {
                        sentences.append(current.trimmingCharacters(in: .whitespaces))
                        current = ""
                        i += 1
                    }
                }
                i += 1
            }
            let last = current.trimmingCharacters(in: .whitespaces)
            if !last.isEmpty { sentences.append(last) }
            var packed = ""
            for s in sentences {
                if packed.isEmpty {
                    packed = s
                } else if packed.count + s.count + 1 <= maxLen {
                    packed += " " + s
                } else {
                    chunks.append(packed)
                    packed = s
                }
            }
            if !packed.isEmpty { chunks.append(packed) }
        }
        return chunks.isEmpty ? [text] : chunks
    }

    /// Current phys_footprint in GB — the number jetsam actually kills on.
    func footprintGB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / Double(1 << 30)
    }

    do {
        let phonemizer = try await MisakiPhonemizer.prepared()
        let tokenizer = try LuxTokenizer(phonemizer: phonemizer)
        let promptIDs = try tokenizer.textToTokenIDs(refText).map(Int64.init)
        let pieces = chunkText(text, maxLen: maxChunk)
        var chunkIDs: [[Int64]] = []
        for p in pieces {
            let ids = try tokenizer.textToTokenIDs(p).map(Int64.init)
            if !ids.isEmpty { chunkIDs.append(ids) }
        }
        let engine = try LuxEngine(modelDir: URL(fileURLWithPath: onnxDir))
        if stages {
            engine.stageLog = { name, secs in
                print(String(format: "    stage %-14@ %7.3fs", name as NSString, secs))
            }
        }
        let samples24k = try LuxOnnx.loadMono24k(URL(fileURLWithPath: refPath))
        let prompt = try LuxOnnx.encodePrompt(samples24k: samples24k, tokens: promptIDs)
        print("prompt: \(prompt.frames) frames, \(prompt.tokens.count) tokens; "
              + "text \(text.count) chars -> \(chunkIDs.count) chunks @ maxChunk \(maxChunk) "
              + "(\(pieces.map { "\($0.count)" }.joined(separator: "/")) chars)")

        var all: [Float] = []
        var rate = 48_000
        var totalRender = 0.0
        var totalAudio = 0.0
        for (i, ids) in chunkIDs.enumerated() {
            let t0 = Date()
            let (audio, r) = try engine.synthesize(
                textIDs: ids, prompt: prompt, numSteps: 4, speed: speed,
                tShift: 0.5, guidance: 3.0, dualPath48k: true)
            let wall = Date().timeIntervalSince(t0)
            rate = r
            let secs = Double(audio.count) / Double(r)
            totalRender += wall
            totalAudio += secs
            if i > 0 { all.append(contentsOf: [Float](repeating: 0, count: Int(0.3 * Double(r)))) }
            all.append(contentsOf: audio)
            print(String(format: "  chunk %d/%d: %3d tokens, %6.2fs audio in %6.2fs  footprint %.2f GB",
                         i + 1, chunkIDs.count, ids.count, secs, wall, footprintGB()))
        }
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        print(String(format: "TOTAL: %.2fs audio in %.2fs render (RTF %.2f)  peakRSS %.2f GB",
                     totalAudio, totalRender, totalRender / max(0.01, totalAudio),
                     Double(ru.ru_maxrss) / Double(1 << 30)))
        if let outPath {
            try WAVWriter.write(samples: all, sampleRate: rate, to: URL(fileURLWithPath: outPath))
            print("wrote \(outPath)")
        }
    } catch {
        die("lux-bench: \(error)")
    }
    exit(0)
}

// MARK: - pocket subcommand
//
// `spike pocket --backend <onnx|sherpa> --ref <ref.wav> --text <line> --out <file.wav>
//      [--ref-text <transcript>] [--model-dir <dir>] [--seed <n>]
//      [--precision <fp32|int8>] [--temp <t>]`
//
// Renders ONE line from ONE reference through a Pocket TTS backend and writes
// a wav — the headless audition path, sibling to lux-compare. Two backends
// exist ON PURPOSE: `onnx` (PocketOnnxEngine, this repo driving the community
// ONNX graphs directly) and `sherpa` (sherpa-onnx's Pocket driver, which was
// measured chopping ~700 ms of speech off every utterance's start). Both stay
// so the defect remains demonstrable. The seed pins the flow noise for
// reproducible takes; RMS/peak catch silent-wav failures, and LEADING SILENCE
// is printed because the onset chop is exactly what these numbers exist to
// show: sherpa reads ~0 ms, a faithful engine ~100+ ms of natural ramp-in.
if CommandLine.arguments.dropFirst().first == "pocket" {
    var refPath: String?, refText: String?, text: String?, outPath: String?
    var modelDir: String?
    var backend = "onnx"
    var precision = "fp32"
    var seed: UInt64 = 42
    var temp: Float?
    var it = CommandLine.arguments.dropFirst(2).makeIterator()
    while let flag = it.next() {
        switch flag {
        case "--backend": backend = it.next() ?? backend
        case "--ref": refPath = it.next()
        case "--ref-text": refText = it.next()
        case "--text": text = it.next()
        case "--out": outPath = it.next()
        case "--model-dir": modelDir = it.next()
        case "--seed": seed = UInt64(it.next() ?? "42") ?? 42
        case "--precision": precision = it.next() ?? precision
        case "--temp": temp = Float(it.next() ?? "")
        default: die("pocket: unknown flag \(flag)")
        }
    }
    guard let refPath, let text, let outPath, ["onnx", "sherpa"].contains(backend) else {
        die("usage: spike pocket --backend <onnx|sherpa> --ref <ref.wav> --text <line> "
            + "--out <file.wav> [--ref-text <transcript>] [--model-dir <dir>] [--seed <n>] "
            + "[--precision <fp32|int8>] [--temp <t>]")
    }

    /// Milliseconds before the first sample above 2% of peak (floor 0.002) —
    /// the onset metric that makes sherpa's chop visible: real speech ramps
    /// in, a chopped take starts hot at sample 0.
    func leadingSilenceMs(_ audio: [Float], rate: Int) -> Double {
        let peak = audio.reduce(Float(0)) { max($0, abs($1)) }
        let threshold = max(0.002, 0.02 * peak)
        let idx = audio.firstIndex { abs($0) > threshold } ?? audio.count
        return Double(idx) * 1000 / Double(rate)
    }

    func report(_ label: String, _ audio: [Float], rate: Int, started: Date, out: URL) {
        let rms = (audio.reduce(Double(0)) { $0 + Double($1) * Double($1) }
            / Double(max(1, audio.count))).squareRoot()
        let peak = audio.reduce(Float(0)) { max($0, abs($1)) }
        print(String(
            format: "pocket[%@]: %.2fs audio @ %d Hz in %.2fs  lead-in %.0fms  "
                + "rms %.4f  peak %.4f -> %@",
            label, Double(audio.count) / Double(rate), rate,
            Date().timeIntervalSince(started), leadingSilenceMs(audio, rate: rate),
            rms, peak, out.path))
    }

    do {
        let samples24k = try LuxOnnx.loadMono24k(URL(fileURLWithPath: refPath))
        let out = URL(fileURLWithPath: outPath)
        let started = Date()
        if backend == "onnx" {
            guard let prec = PocketOnnx.Precision(rawValue: precision) else {
                die("pocket: --precision must be fp32 or int8")
            }
            let dir = URL(fileURLWithPath: modelDir ?? "Models/pocket-tts/english_2026-04")
            let engine = try PocketOnnxEngine(bundleDir: dir, precision: prec)
            let voice = try engine.makeVoiceState(refSamples24k: samples24k)
            let audio = try engine.synthesize(text: text, voice: voice, seed: seed,
                                              temperature: temp)
            try WAVWriter.write(samples: audio, sampleRate: engine.sampleRate, to: out)
            report("onnx-\(prec.rawValue)", audio, rate: engine.sampleRate,
                   started: started, out: out)
        } else {
            let dir = URL(fileURLWithPath:
                modelDir ?? "Models/pocket-tts/sherpa-onnx-pocket-tts-int8-2026-01-26")
            let engine = try PocketEngine(modelDir: dir)
            let audio = try engine.synthesize(
                text: text, refSamples: samples24k, refSampleRate: LuxOnnx.sampleRate,
                refText: refText, seed: seed)
            try WAVWriter.write(samples: audio, sampleRate: engine.sampleRate, to: out)
            report("sherpa", audio, rate: engine.sampleRate, started: started, out: out)
        }
    } catch {
        die("pocket: \(error.localizedDescription)")
    }
    exit(0)
}

// MARK: - bakeoff subcommand
//
// `spike bakeoff [outPath] [--dry]` — scores the four catalog LLMs on the DJ
// pick-JSON contract grid (4 models × 3 variants × 5 scenarios = 60 cells).
// `--dry` prints the planned matrix + resolved model dirs and exits without
// loading or downloading anything (wiring check). See Bakeoff.swift.
if CommandLine.arguments.dropFirst().first == "bakeoff" {
    let sub = Array(CommandLine.arguments.dropFirst(2))
    let dryRun = sub.contains("--dry")
    let outPath = sub.first(where: { !$0.hasPrefix("--") }) ?? "./bakeoff-results.md"
    let models: [LLMBackendID] = [.qwen3_1_7b, .gemma4_e2b, .gemma4_e4b, .qwen3_8b]
    await Bakeoff.run(models: models, outPath: outPath, dryRun: dryRun)
    exit(0)
}

// MARK: - gvoice-build subcommand
//
// `spike gvoice-build --name <name> --slug <slug> --out <path.gvoice>
//     [--ref-wav <path>] [--ref-text <text> | --ref-text-file <path>] [--strip-comment-lines]
//     [--engine <engineId>:<filename>=<value>]...  [--no-source]`
//
// Builds one reproducible `.gvoice` pack from loose files/values on the
// command line — no interactive prompts, no hardcoded voice data. `--engine`
// may repeat (once per `engines/<id>/<filename>` member); `<value>` is either
// `@<path>` (read that file's raw bytes) or a literal string written as-is
// (UTF-8) — e.g. `--engine kokoro:voice.json=@voice.json` vs.
// `--engine kokoro:voice.json={"speaker":"bf_emma"}`. `--strip-comment-lines`
// drops trailing lines starting with `#` from ref text (some transcript
// exports append `# window:`/`# dur_target:`-style metadata comments).
//
// Follows docs/gvoice-format.md via the same library->export path proven in
// GVoiceTests: build a throwaway VoiceLibrary in a temp dir, `saveAt` the
// voice into it, GVoice.export it, write the Data, remove the temp dir.
// `spike fold-voices --dir <Voices> [--dry]`: fold an old sibling-layout
// voice library into pack folders (a voice's takes inside it). --dry prints
// the plan and touches nothing. The app does this itself at launch; this is
// for checking a library (or a copy of one) first.
if CommandLine.arguments.dropFirst().first == "fold-voices" {
    let sub = Array(CommandLine.arguments.dropFirst(2))
    guard let i = sub.firstIndex(of: "--dir"), i + 1 < sub.count else {
        die("usage: spike fold-voices --dir <Voices folder> [--dry]")
    }
    let lib = VoiceLibrary(directory: URL(fileURLWithPath: sub[i + 1]))
    if sub.contains("--dry") {
        let plan = LegacyVariantFold.plan(in: lib.layout)
        for m in plan { print("\(m.folder) -> \(m.base)/variants/\(m.key)") }
        print("\(plan.count) to fold")
    } else {
        let moved = try lib.foldLegacyVariants(log: { print($0) })
        print("\(moved) folded")
    }
    exit(0)
}

if CommandLine.arguments.dropFirst().first == "gvoice-build" {
    let sub = Array(CommandLine.arguments.dropFirst(2))

    func gvoiceBuildUsage() -> Never {
        die("""
            usage: spike gvoice-build --name <name> --slug <slug> --out <path.gvoice>
                     [--ref-wav <path>] [--ref-text <text> | --ref-text-file <path>] [--provenance-file <path>]
                     [--strip-comment-lines]
                     [--engine <engineId>:<filename>=<value>]...  [--no-source]
                   <value> is @<path> to read a file's raw bytes, or a literal string written as UTF-8.
            """)
    }

    var name: String?
    var slug: String?
    var out: String?
    var refWavPath: String?
    var refText: String?
    var refTextFile: String?
    var provenanceFile: String?
    var stripCommentLines = false
    var includeSource = true
    var engineSpecs: [String] = []

    var it = sub.makeIterator()
    while let flag = it.next() {
        switch flag {
        case "--name": name = it.next()
        case "--slug": slug = it.next()
        case "--out": out = it.next()
        case "--ref-wav": refWavPath = it.next()
        case "--ref-text": refText = it.next()
        case "--ref-text-file": refTextFile = it.next()
        case "--provenance-file": provenanceFile = it.next()
        case "--strip-comment-lines": stripCommentLines = true
        case "--no-source": includeSource = false
        case "--engine":
            guard let spec = it.next() else { gvoiceBuildUsage() }
            engineSpecs.append(spec)
        default: gvoiceBuildUsage()
        }
    }

    guard let name, let slug, let out else { gvoiceBuildUsage() }
    guard refText == nil || refTextFile == nil else {
        die("gvoice-build: pass at most one of --ref-text / --ref-text-file")
    }

    func resolveValue(_ raw: String) throws -> Data {
        if raw.hasPrefix("@") {
            return try Data(contentsOf: URL(fileURLWithPath: String(raw.dropFirst())))
        }
        return Data(raw.utf8)
    }

    do {
        var resolvedRefText = ""
        if let refText {
            resolvedRefText = refText
        } else if let refTextFile {
            resolvedRefText = try String(contentsOf: URL(fileURLWithPath: refTextFile), encoding: .utf8)
        }
        if stripCommentLines {
            var lines = resolvedRefText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            // Trailing blank lines (e.g. a file's final newline) must not stop the
            // strip before it reaches the actual comment lines above them.
            while let last = lines.last {
                let trimmed = last.trimmingCharacters(in: .whitespaces)
                guard trimmed.isEmpty || trimmed.hasPrefix("#") else { break }
                lines.removeLast()
            }
            resolvedRefText = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let refWav: Data? = try refWavPath.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
        let provenance: JSONValue? = try provenanceFile.map {
            try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: URL(fileURLWithPath: $0)))
        }

        // "engineId:filename=value", repeatable.
        var engines: [String: [String: Data]] = [:]
        for spec in engineSpecs {
            guard let colonIdx = spec.firstIndex(of: ":"),
                  let eqIdx = spec[colonIdx...].firstIndex(of: "=")
            else { die("gvoice-build: bad --engine spec '\(spec)', want engineId:filename=value") }
            let engineID = String(spec[spec.startIndex..<colonIdx])
            let filename = String(spec[spec.index(after: colonIdx)..<eqIdx])
            let value = String(spec[spec.index(after: eqIdx)...])
            guard !engineID.isEmpty, !filename.isEmpty else {
                die("gvoice-build: bad --engine spec '\(spec)', want engineId:filename=value")
            }
            engines[engineID, default: [:]][filename] = try resolveValue(value)
        }

        guard refWav != nil || !engines.isEmpty else {
            die("gvoice-build: nothing to pack — pass --ref-wav and/or --engine")
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gvoice-build-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let lib = VoiceLibrary(directory: tempDir)
        try lib.saveAt(slug: slug, name: name, refWav: refWav, refText: resolvedRefText,
                       provenance: provenance, engines: engines)
        let packData = try GVoice.export(slug, from: lib, includeSource: includeSource)
        try packData.write(to: URL(fileURLWithPath: out))
        print("wrote \(out) (\(packData.count) bytes)")
        exit(0)
    } catch {
        die("gvoice-build failed: \(error)")
    }
}

var args: [String: String] = [:]
var ackFish = false
var rest = CommandLine.arguments.dropFirst().makeIterator()
while let flag = rest.next() {
    if flag == "--ack-fish-license" { ackFish = true; continue }
    guard flag.hasPrefix("--"), let value = rest.next() else { usage() }
    args[String(flag.dropFirst(2))] = value
}
guard let backendRaw = args["backend"], let backend = BackendID(rawValue: backendRaw),
      let text = args["text"], let out = args["out"]
else { usage() }

Bakeoff.ensureMetallib()
// `--model-dir <path>`: load the backend's weights from a local directory
// (config.json + safetensors) instead of the HF repo — lets a converted-weights
// checkout (e.g. SuperTonic, LuxTTS) be smoke-tested before the repo is published.
let modelDir = args["model-dir"]
let resolver: (@Sendable (BackendID) -> String?)? =
    modelDir.map { dir in { @Sendable _ in dir } }
let engine = GloamEngine(provider: MLXModelProvider(modelPathResolver: resolver))

do {
    if ackFish { await engine.acknowledgeLicense(for: .fishS2Pro) }
    // A license-gated backend (fish, supertonic) can't synthesize un-acked; the
    // CLI is a dev tool, so acking the selected backend here is the ack.
    if backend.spec.needsLicenseAck { await engine.acknowledgeLicense(for: backend) }
    let request = SynthesisRequest(
        text: text,
        refAudioPath: args["ref"],
        refText: args["ref-text"],
        emotion: args["emotion"].flatMap(Emotion.init(rawValue:)) ?? .neutral,
        speed: args["speed"].flatMap(Float.init) ?? 1.0,
        temperatureOverride: args["temperature"].flatMap(Float.init),
        instruct: args["instruct"],
        speaker: args["speaker"],
        styleURL: args["style"].map { URL(fileURLWithPath: $0) },
        language: args["language"],
        topP: args["top-p"].flatMap(Float.init),
        topK: args["top-k"].flatMap(Int.init),
        repetitionPenalty: args["rep"].flatMap(Float.init),
        numStepsOverride: args["num-steps"].flatMap(Int.init),
        guidanceScaleOverride: args["guidance-scale"].flatMap(Float.init),
        tShiftOverride: args["t-shift"].flatMap(Float.init),
        returnSmoothOverride: args["return-smooth"].flatMap { $0 == "false" ? false : true })
    let result = try await engine.synthesize(backend: backend, request: request)
    try WAVWriter.write(samples: result.samples, sampleRate: result.sampleRate,
                        to: URL(fileURLWithPath: out))
    let audioSeconds = Double(result.samples.count) / Double(result.sampleRate)
    print(String(format: "%@  audio %.2fs  wall %.2fs  rtf %.2fx",
                 out, audioSeconds, result.wallSeconds, audioSeconds / result.wallSeconds))
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
