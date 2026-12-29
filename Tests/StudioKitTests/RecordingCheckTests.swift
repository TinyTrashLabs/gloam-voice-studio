import AVFoundation
@testable import StudioKit
import XCTest

final class RecordingCheckTests: XCTestCase {
    private let rate = 24_000.0

    /// Bursts of tone with pauses: a low voice band, highs `highs` dB below it, and hiss under everything.
    private func speech(highs: Double = -20, hiss: Double = -60, seconds: Double = 20) -> [Float] {
        var random = SystemRandomNumberGenerator()
        let h = pow(10, highs / 20), n = pow(10, hiss / 20)
        return (0 ..< Int(seconds * rate)).map { i in
            let t = Double(i) / rate
            let on = t.truncatingRemainder(dividingBy: 1) < 0.7 ? 1.0 : 0
            var x = 0.0
            for f in stride(from: 250.0, to: 3000, by: 250) { x += sin(2 * .pi * f * t + f) }
            for f in stride(from: 4050.0, to: 7000, by: 250) { x += h * sin(2 * .pi * f * t + f) }
            return Float(on * x * 0.05 + n * Double.random(in: -0.3 ... 0.3, using: &random))
        }
    }

    func testCleanSpeechHasNoProblems() throws {
        let check = try XCTUnwrap(RecordingCheck(samples: speech(), sampleRate: rate))
        XCTAssertEqual(check.problems, [])
        XCTAssertEqual(check.highs, -20, accuracy: 3)
    }

    func testFindsEachProblem() throws {
        XCTAssertEqual(RecordingCheck(samples: speech(highs: -70, hiss: -90), sampleRate: rate)?.problems, [.muffled])
        XCTAssertEqual(RecordingCheck(samples: speech(hiss: -15), sampleRate: rate)?.problems, [.noisy])
        XCTAssertEqual(RecordingCheck(samples: speech(seconds: 9), sampleRate: rate)?.problems, [.short])
    }

    func testSilenceIsNotJudged() {
        XCTAssertNil(RecordingCheck(samples: [Float](repeating: 0, count: 240_000), sampleRate: rate))
    }

    /// RECORDING_CHECK_DIR holds folders of 0.wav, 1.wav… to print real readings for.
    func testRealRecordings() throws {
        guard let dir = ProcessInfo.processInfo.environment["RECORDING_CHECK_DIR"] else { throw XCTSkip("needs RECORDING_CHECK_DIR") }
        for name in try FileManager.default.contentsOfDirectory(atPath: dir).sorted() {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: "\(dir)/\(name)/0.wav"))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            let c = try XCTUnwrap(RecordingCheck(samples: samples, sampleRate: file.processingFormat.sampleRate))
            print(String(format: "[check] %@ highs %.1f clarity %.1f", name, c.highs, c.clarity), c.problems)
        }
    }
}
