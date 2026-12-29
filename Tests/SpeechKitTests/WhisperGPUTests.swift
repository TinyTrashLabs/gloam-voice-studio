import XCTest
@testable import SpeechKit

final class WhisperGPUTests: XCTestCase {
    /// WHISPER_MODEL_DIR and WHISPER_CLIP point at a downloaded model and a spoken recording.
    func testWordTimingsWithoutTheNeuralEngine() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let model = env["WHISPER_MODEL_DIR"], let clip = env["WHISPER_CLIP"] else {
            throw XCTSkip("needs WHISPER_MODEL_DIR and WHISPER_CLIP")
        }
        let started = Date()
        let words = try await WhisperTranscriber(modelFolder: URL(fileURLWithPath: model), gpuOnly: true)
            .transcribeWords(audioURL: URL(fileURLWithPath: clip), languageHint: "en")
        print("[whisper] \(words.count) words in \(Int(Date().timeIntervalSince(started))) s: "
              + words.prefix(12).map(\.text).joined(separator: " "))
        XCTAssertGreaterThan(words.count, 5)
        XCTAssertTrue(zip(words, words.dropFirst()).allSatisfy { $0.start <= $1.start })
    }
}
