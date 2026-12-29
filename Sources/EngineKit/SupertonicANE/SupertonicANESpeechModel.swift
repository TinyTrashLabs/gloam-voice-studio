import CoreML
import Foundation
import os

private let stLog = Logger(subsystem: "fm.gloam.enginekit", category: "supertonic-ane")

/// SuperTonic 3 on the Neural Engine (Core ML). No MLX and no GPU, so it runs beside a GPU-bound LLM.
///
/// The pipeline is the upstream one (`supertonic` `core.py`): text → duration predictor → text encoder →
/// `steps` flow-matching Euler steps of the vector estimator (classifier-free guidance is inside the graph)
/// → vocoder, at 44.1 kHz. The Neural Engine needs fixed shapes, so every network is compiled at sizes 64,
/// 128 and 256 (`b64`/`b128`/`b256` functions of one multi-function model) and a line is padded up to the
/// smallest size that holds both its text and its audio frames (one frame = 3072 samples ≈ 70 ms, so 256
/// frames ≈ 17.8 s). Upstream pads its convolutions by repeating the edge frame, which made a padded run
/// differ from an unpadded one; the converted graphs fill the padded tail with the last real frame first,
/// so padding changes nothing (scripts/supertonic-ane/fixpad.py). The duration predictor and text encoder
/// run on the CPU in fp32 (tiny, and fp16 shifts the duration by a frame); the vector estimator and the
/// vocoder run in fp16 on the Neural Engine. Measured on an M-series Mac: a 9 s line in about 140 ms at 8
/// steps, within 1.5–2.5 dB (log-spectrogram) of the ONNX reference on the same noise.
///
/// Streaming: SuperTonic renders a whole utterance in one pass, so `synthesizeStream` yields one sentence
/// at a time; the first sentence plays while the rest render.
@available(macOS 15.0, iOS 18.0, *)
public final class SupertonicANESpeechModel: SpeechModel, @unchecked Sendable {
    public let sampleRate = 44100
    static let hop = 3072                 // samples per latent frame (base chunk 512 × compress 6)
    static let latentChannels = 144       // latent dim 24 × compress 6
    static let sizes = [64, 128, 256]
    /// Euler steps when a request names none. 5 is upstream's default; 8 is its best quality.
    public static let defaultSteps = 5
    /// Upstream's recommended speaking rate; a request's `speed` multiplies it (1 = upstream's natural pace).
    public static let defaultSpeed: Float = 1.05

    private struct Nets { let dp, te, ve, voc: MLModel }
    private struct Style { let ttl: MLMultiArray; let dp: MLMultiArray }

    let directory: URL
    private let text: SupertonicANEText
    private let nets: [Int: Nets]
    private let styleLock = NSLock()
    private var styles: [String: (style: Style, changed: Date?)] = [:]

    private init(directory: URL, text: SupertonicANEText, nets: [Int: Nets]) {
        self.directory = directory
        self.text = text
        self.nets = nets
    }

    /// Loads the set from `directory`, or from wherever `QwenANEModelSet.supertonic3` resolves it.
    public static func load(directory: URL? = nil) async throws -> SupertonicANESpeechModel {
        let dir = try directory ?? QwenANEModelSet.supertonic3.resolve()
        let start = Date()
        let text = try SupertonicANEText(indexerURL: dir.appendingPathComponent("unicode_indexer.json"))
        func net(_ name: String, _ size: Int, neuralEngine: Bool) async throws -> MLModel {
            let config = MLModelConfiguration()
            config.computeUnits = neuralEngine ? .cpuAndNeuralEngine : .cpuOnly
            config.functionName = "b\(size)"
            return try await MLModel.load(contentsOf: dir.appendingPathComponent("coreml/\(name).mlmodelc"),
                                          configuration: config)
        }
        var nets: [Int: Nets] = [:]
        for size in sizes {
            nets[size] = Nets(dp: try await net("duration_predictor", size, neuralEngine: false),
                              te: try await net("text_encoder", size, neuralEngine: false),
                              ve: try await net("vector_estimator", size, neuralEngine: true),
                              voc: try await net("vocoder", size, neuralEngine: true))
        }
        stLog.log("loaded \(dir.lastPathComponent, privacy: .public) in \(String(format: "%.2f", Date().timeIntervalSince(start)), privacy: .public)s")
        return SupertonicANESpeechModel(directory: dir, text: text, nets: nets)
    }

    // MARK: - SpeechModel

    public func synthesize(_ request: ProviderRequest) async throws -> [Float] {
        var out: [Float] = []
        for sentence in Self.sentences(request.text) {
            try Task.checkCancellation()
            out += try await render(sentence, request)
        }
        return out
    }

    public func synthesizeStream(_ request: ProviderRequest) -> AsyncThrowingStream<[Float], Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for sentence in Self.sentences(request.text) {
                        try Task.checkCancellation()
                        continuation.yield(try await self.render(sentence, request))
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Runs every size once so the Neural Engine has compiled and loaded them before the first line.
    public func warm(_ request: ProviderRequest) async throws {
        let start = Date()
        let style = try style(for: request)
        for size in Self.sizes {
            try Task.checkCancellation()
            var r = request
            r.numSteps = 1
            _ = try await renderSized(ids: [Int](repeating: SupertonicANEText.unk, count: 8), frames: size / 2,
                                      size: size, style: style, request: r)
        }
        stLog.log("warm \(String(format: "%.2f", Date().timeIntervalSince(start)), privacy: .public)s")
    }

    // MARK: - Rendering

    /// One utterance. Splits it when its text or its audio does not fit the largest size.
    private func render(_ utterance: String, _ request: ProviderRequest) async throws -> [Float] {
        let ids = try text.encode(utterance, lang: Self.language(request.language))
        let style = try style(for: request)
        let largest = Self.sizes.last!
        if ids.count > largest, let (a, b) = Self.split(utterance) {
            return try await render(a, request) + render(b, request)
        }
        guard let textSize = Self.size(for: ids.count) else {
            throw EngineError.generationFailed(backend: .supertonicANE, message: "a word run too long to speak (\(ids.count) characters)")
        }
        let seconds = try await duration(ids: ids, size: textSize, style: style) / (Self.defaultSpeed * (request.speed ?? 1))
        let wavLength = Int(Double(seconds) * Double(sampleRate))
        let frames = max(1, (wavLength + Self.hop - 1) / Self.hop)
        guard let size = Self.size(for: max(ids.count, frames)) else {
            if let (a, b) = Self.split(utterance) { return try await render(a, request) + render(b, request) }
            throw EngineError.generationFailed(backend: .supertonicANE, message: "a line too long to speak in one breath")
        }
        let wav = try await renderSized(ids: ids, frames: frames, size: size, style: style, request: request)
        return Array(wav.prefix(wavLength))
    }

    private func duration(ids: [Int], size: Int, style: Style) async throws -> Float {
        let out = try await nets[size]!.dp.prediction(from: features([
            "text_ids": Self.ints(ids, size: size),
            "style_dp": style.dp,
            "text_mask": Self.mask(ids.count, size: size),
        ]))
        return Self.floats(Self.first(out)).first ?? 0
    }

    private func renderSized(ids: [Int], frames: Int, size: Int, style: Style, request: ProviderRequest) async throws -> [Float] {
        let n = nets[size]!
        let textMask = Self.mask(ids.count, size: size)
        let latentMask = Self.mask(frames, size: size)
        var emb = Self.floats(Self.first(try await n.te.prediction(from: features([
            "text_ids": Self.ints(ids, size: size), "style_ttl": style.ttl, "text_mask": textMask,
        ]))))
        Self.zeroTail(&emb, rows: 256, size: size, keep: ids.count)
        let textEmb = Self.array(emb, [1, 256, size])
        var rng = SplitMix64(seed: request.seed ?? UInt64.random(in: 0...UInt64.max))
        var x = [Float](repeating: 0, count: Self.latentChannels * size)
        for c in 0..<Self.latentChannels { for t in 0..<frames { x[c * size + t] = rng.gaussian() } }
        let steps = max(1, request.numSteps ?? Self.defaultSteps)
        let total = Self.array([Float(steps)], [1])
        for step in 0..<steps {
            try Task.checkCancellation()
            let out = try await n.ve.prediction(from: features([
                "noisy_latent": Self.array(x, [1, Self.latentChannels, size]), "text_emb": textEmb,
                "style_ttl": style.ttl, "latent_mask": latentMask, "text_mask": textMask,
                "current_step": Self.array([Float(step)], [1]), "total_step": total,
            ]))
            x = Self.floats(Self.first(out))
            Self.zeroTail(&x, rows: Self.latentChannels, size: size, keep: frames)
        }
        let wav = try await n.voc.prediction(from: features(["latent": Self.array(x, [1, Self.latentChannels, size])]))
        return Self.floats(Self.first(wav))
    }

    // MARK: - Voices

    private func style(for request: ProviderRequest) throws -> Style {
        let url: URL
        if let custom = request.styleURL {
            url = custom
        } else {
            let name = request.speaker ?? "F1"
            url = directory.appendingPathComponent("voice_styles/\(name).json")
        }
        styleLock.lock(); defer { styleLock.unlock() }
        // A custom style can be remade in place, so its path alone doesn't identify it.
        let changed = request.styleURL == nil ? nil
            : (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        if let hit = styles[url.path], hit.changed == changed { return hit.style }
        guard let data = try? Data(contentsOf: url),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ttl = Self.styleTensor(obj["style_ttl"], [1, 50, 256]),
              let dp = Self.styleTensor(obj["style_dp"], [1, 8, 16]) else {
            throw EngineError.generationFailed(backend: .supertonicANE, message: "no usable voice style at \(url.lastPathComponent)")
        }
        let style = Style(ttl: ttl, dp: dp)
        styles[url.path] = (style, changed)
        return style
    }

    private static func styleTensor(_ value: Any?, _ shape: [Int]) -> MLMultiArray? {
        guard let dict = value as? [String: Any], let data = dict["data"] else { return nil }
        var flat: [Float] = []
        func walk(_ v: Any) {
            if let a = v as? [Any] { a.forEach(walk) } else if let n = v as? NSNumber { flat.append(n.floatValue) }
        }
        walk(data)
        guard flat.count == shape.reduce(1, *) else { return nil }
        return array(flat, shape)
    }

    // MARK: - Text

    static func language(_ hint: String?) -> String {
        guard let hint, hint != "auto", SupertonicANEText.availableLangs.contains(hint) else { return "en" }
        return hint
    }

    /// Sentences, each with its closing punctuation; text without any comes back whole.
    static func sentences(_ text: String) -> [String] {
        // A sentence ends at the first whitespace after terminal punctuation, so "Wait..." and "what?!" and
        // a closing quote stay whole.
        var out: [String] = []
        var current = ""
        var ended = false
        for ch in text {
            if ended, ch.isWhitespace {
                let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.contains(where: { $0.isLetter || $0.isNumber }) { out.append(t); current = "" }
                ended = false
            }
            current.append(ch)
            if ".!?…".contains(ch) { ended = true } else if !"\"')]”’»".contains(ch), !ch.isWhitespace { ended = false }
        }
        let rest = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.contains(where: { $0.isLetter || $0.isNumber }) { out.append(rest) }
        else if !rest.isEmpty, let last = out.popLast() { out.append(last + rest) }
        return out
    }

    /// Two halves split at the boundary nearest the middle: a comma or semicolon first, else a space.
    static func split(_ text: String) -> (String, String)? {
        let chars = Array(text)
        let mid = chars.count / 2
        func best(_ isBreak: (Character) -> Bool) -> Int? {
            chars.indices.filter { isBreak(chars[$0]) && $0 > 0 && $0 < chars.count - 1 }
                .min { abs($0 - mid) < abs($1 - mid) }
        }
        guard let i = best({ ",;:".contains($0) }) ?? best({ $0 == " " }) else { return nil }
        let a = String(chars[...i]).trimmingCharacters(in: .whitespaces)
        let b = String(chars[(i + 1)...]).trimmingCharacters(in: .whitespaces)
        return a.isEmpty || b.isEmpty ? nil : (a, b)
    }

    static func size(for length: Int) -> Int? { sizes.first { $0 >= length } }

    // MARK: - Tensors

    private func features(_ values: [String: MLMultiArray]) throws -> MLDictionaryFeatureProvider {
        try MLDictionaryFeatureProvider(dictionary: values.mapValues { MLFeatureValue(multiArray: $0) })
    }

    static func array(_ values: [Float], _ shape: [Int]) -> MLMultiArray {
        MLMultiArray(MLShapedArray<Float>(scalars: values, shape: shape))
    }

    static func ints(_ ids: [Int], size: Int) -> MLMultiArray {
        var v = [Int32](repeating: 0, count: size)
        for (i, id) in ids.prefix(size).enumerated() { v[i] = Int32(id) }
        return MLMultiArray(MLShapedArray<Int32>(scalars: v, shape: [1, size]))
    }

    static func mask(_ valid: Int, size: Int) -> MLMultiArray {
        array((0..<size).map { $0 < valid ? 1 : 0 }, [1, 1, size])
    }

    static func first(_ out: MLFeatureProvider) -> MLMultiArray {
        out.featureValue(for: out.featureNames.sorted().first!)!.multiArrayValue!
    }

    /// Contiguous Float32 scalars of any Core ML output (fp16 or fp32, any strides).
    static func floats(_ a: MLMultiArray) -> [Float] {
        #if arch(arm64)   // Release archives also compile packages for Intel, which has no Float16.
        if a.dataType == .float16 { return MLShapedArray<Float16>(a).scalars.map(Float.init) }
        #endif
        return MLShapedArray<Float>(a).scalars
    }

    /// Zeroes `rows × size` values past column `keep` (the padded tail).
    static func zeroTail(_ v: inout [Float], rows: Int, size: Int, keep: Int) {
        guard keep < size, v.count >= rows * size else { return }
        for r in 0..<rows { for t in keep..<size { v[r * size + t] = 0 } }
    }
}

/// Small seedable generator for the flow-matching start noise (a given `seed` renders the same take).
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    private var spare: Float?
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Standard normal sample (Box–Muller).
    mutating func gaussian() -> Float {
        if let s = spare { spare = nil; return s }
        let u1 = max(Double.random(in: 0..<1, using: &self), 1e-12)
        let u2 = Double.random(in: 0..<1, using: &self)
        let r = (-2 * log(u1)).squareRoot()
        spare = Float(r * sin(2 * .pi * u2))
        return Float(r * cos(2 * .pi * u2))
    }
}
