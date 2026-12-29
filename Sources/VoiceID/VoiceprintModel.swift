import CoreML
import Foundation

/// Turns a stretch of speech into a voiceprint: 192 numbers (unit length) that are close together for one person and far
/// apart for different people. ECAPA-TDNN in Core ML, made by scripts/voice-id/convert.py. Runs on the CPU only: it takes
/// milliseconds, and the Neural Engine stays free for speaking.
///
/// It is a convenience, not a lock: a recording of someone passes.
public actor VoiceprintModel {
    public static let sampleRate = 16_000
    /// Less speech than this says too little about who is talking.
    public static let shortest = 0.8
    static let window = 48_000

    private let model: MLModel

    /// `url`: the compiled model (`VoiceID.mlmodelc`), which the app ships.
    public init(contentsOf url: URL) throws {
        let c = MLModelConfiguration()
        c.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: url, configuration: c)
    }

    /// 16 kHz mono samples. nil when there is too little speech in them.
    public func voiceprint(of samples: [Float]) throws -> [Float]? {
        let speech = Self.speech(in: samples)
        guard Double(speech.count) >= Self.shortest * Double(Self.sampleRate) else { return nil }
        var sum = [Float](repeating: 0, count: 192)
        for part in Self.windows(speech) {
            let input = try MLMultiArray(shape: [1, NSNumber(value: Self.window)], dataType: .float32)
            input.withUnsafeMutableBufferPointer(ofType: Float.self) { p, _ in for i in 0..<Self.window { p[i] = part[i % part.count] } }
            let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": input]))
            guard let print = out.featureValue(for: "voiceprint")?.multiArrayValue, print.count == sum.count else { return nil }
            for i in sum.indices { sum[i] += print[i].floatValue }
        }
        let length = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length > 0, length.isFinite else { return nil }
        return sum.map { $0 / length }
    }

    /// Only the parts with sound in them: pauses and the quiet before and after say nothing about a voice.
    static func speech(in samples: [Float]) -> [Float] {
        let step = 480   // 30 ms
        let levels = stride(from: 0, to: samples.count - step + 1, by: step).map { s in
            (samples[s..<(s + step)].reduce(0) { $0 + $1 * $1 } / Float(step)).squareRoot()
        }
        guard let loud = levels.max(), loud > 0.001 else { return [] }
        var out: [Float] = []
        // 30 dB under the loudest moment; neighbours stay, so words keep their soft edges.
        let keep = levels.map { $0 > loud * 0.03 }
        for i in levels.indices where keep[i] || (i > 0 && keep[i - 1]) || (i + 1 < keep.count && keep[i + 1]) {
            out += samples[(i * step)..<((i + 1) * step)]
        }
        return out
    }

    /// Up to three 3 s pieces, spread over what was said. Shorter speech is one piece (it repeats to fill the window).
    static func windows(_ speech: [Float]) -> [[Float]] {
        guard speech.count > window else { return [speech] }
        let count = min(3, Int((Double(speech.count) / Double(window)).rounded(.up)))
        return (0..<count).map { i in
            let start = (speech.count - window) * i / max(1, count - 1)
            return Array(speech[start..<(start + window)])
        }
    }
}
