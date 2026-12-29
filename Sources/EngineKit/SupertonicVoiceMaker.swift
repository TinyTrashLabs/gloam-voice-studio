import Foundation
@preconcurrency import MLX
import MLXAudioCore
import MLXAudioTTS

/// Makes a SuperTonic voice (`style.json`) from pieces of a recording, on this machine.
///
/// The result is a small file the stock model reads, so it speaks on both SuperTonic backends and
/// travels in a `.gvoice` pack as `engines/supertonic/style.json`.
public enum SupertonicVoiceMaker {
    /// The speech encoder only voice making needs, kept apart from the SuperTonic model so people
    /// who never make a voice never download it.
    public static let encoderRepo = "tinytrashlabs/supertonic-3-voice-encoder"
    public static let encoderFile = "speech_encoder.safetensors"
    public static let encoderBytes: Int64 = 88_000_000

    public static func encoderFolder(in models: URL) -> URL {
        models.appendingPathComponent("supertonic-voice-encoder")
    }

    public static func encoderReady(in models: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: encoderFolder(in: models).appendingPathComponent(encoderFile).path)
    }

    /// The language tag SuperTonic should learn the clip in, or nil when it doesn't speak it.
    public static func language(for tag: String?) -> String? {
        guard let tag, !tag.isEmpty, tag != "auto" else { return "en" }
        let base = String(tag.prefix { $0 != "-" && $0 != "_" }).lowercased()
        return SupertonicANEText.availableLangs.contains(base) ? base : nil
    }

    public struct Piece: Sendable {
        public let start: Double
        public let end: Double
        public let text: String
        public init(start: Double, end: Double, text: String) {
            self.start = start; self.end = end; self.text = text
        }
    }

    /// Runs off the caller's actor and stops when the calling task is cancelled. GPU-heavy: hold
    /// the app's model-work permit around it. `progress` is overall completion, 0...1.
    public static func makeStyle(
        audioURL: URL, pieces: [Piece], language: String, modelDirectory: URL, models: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        let encoder = encoderFolder(in: models).appendingPathComponent(encoderFile)
        let work = Task.detached(priority: .userInitiated) { () throws -> Data in
            defer { Memory.clearCache() }
            let model = try await SupertonicModel.fromModelDirectory(modelDirectory)
            let fitter = try SupertonicVoiceFitter(model: model, encoderURL: encoder)
            let rate = SupertonicVoiceFitter.sampleRate
            let (_, audio) = try loadAudioArray(from: audioURL, sampleRate: rate)
            let samples = audio.asArray(Float.self)
            let clips = pieces.compactMap { p -> SupertonicVoiceFitter.Clip? in
                let a = max(0, Int(p.start * Double(rate))), b = min(samples.count, Int(p.end * Double(rate)))
                guard b - a > rate / 2 else { return nil }
                return .init(samples: Array(samples[a ..< b]), text: p.text)
            }
            return try fitter.fit(clips: clips, language: language) { stage, part in
                progress(overall(stage, part))
            }.jsonData()
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Each stage's share of the wait, measured on an M5.
    static func overall(_ stage: SupertonicVoiceFitter.Stage, _ part: Double) -> Double {
        let share: [(SupertonicVoiceFitter.Stage, Double)] = [
            (.listening, 0.07), (.tempo, 0.09), (.mixture, 0.18), (.polish, 0.51), (.settle, 0.15),
        ]
        var before = 0.0
        for (s, w) in share {
            if s == stage { return min(1, before + w * part) }
            before += w
        }
        return before
    }
}
