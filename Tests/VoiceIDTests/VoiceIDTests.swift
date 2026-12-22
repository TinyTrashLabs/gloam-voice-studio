import XCTest
@testable import VoiceID

final class VoiceIDTests: XCTestCase {
    private func tone(_ seconds: Double, _ level: Float = 0.3) -> [Float] {
        (0..<Int(seconds * 16_000)).map { level * sin(Float($0) * 0.08) }
    }
    func testQuietPartsAreLeftOut() {
        let quiet = [Float](repeating: 0.0001, count: 32_000)
        let n = VoiceprintModel.speech(in: quiet + tone(1) + quiet).count
        XCTAssertEqual(Double(n), 16_000, accuracy: 1_600)
        XCTAssertTrue(VoiceprintModel.speech(in: quiet).isEmpty)
        XCTAssertTrue(VoiceprintModel.speech(in: []).isEmpty)
    }
    func testWindowsCoverLongSpeech() {
        XCTAssertEqual(VoiceprintModel.windows(tone(1)).map(\.count), [16_000])
        XCTAssertEqual(VoiceprintModel.windows(tone(3)).map(\.count), [48_000])
        XCTAssertEqual(VoiceprintModel.windows(tone(4)).map(\.count), [48_000, 48_000])
        XCTAssertEqual(VoiceprintModel.windows(tone(30)).count, 3)
    }
}
