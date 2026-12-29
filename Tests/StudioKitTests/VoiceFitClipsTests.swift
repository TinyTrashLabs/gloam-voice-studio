import EngineKit
import XCTest
@testable import StudioKit

final class VoiceFitClipsTests: XCTestCase {
    /// Words of half a second each with a tenth between them.
    private func words(_ text: String, from start: Double = 0.2) -> [AlignedWord] {
        text.split(separator: " ").enumerated().map { i, w in
            AlignedWord(w: String(w), start: start + Double(i) * 0.6, end: start + Double(i) * 0.6 + 0.5)
        }
    }

    func testSentencesAndThePassagesTheyMakeUp() {
        let got = VoiceFitClips.pieces(words("One two three. Four five six. Seven eight nine."))
        XCTAssertEqual(got.map(\.text), [
            "One two three. Four five six. Seven eight nine.",
            "One two three.", "Four five six.", "Seven eight nine.",
        ])
    }

    func testPassagesStayUnderTheLimit() {
        let sentence = "a b c d e f g h."   // 4.7 s
        let got = VoiceFitClips.pieces(words(Array(repeating: sentence, count: 4).joined(separator: " ")))
        XCTAssertTrue(got.allSatisfy { $0.seconds <= VoiceFitClips.longestPassage + 0.3 })
        XCTAssertEqual(got.count, 4)
    }

    func testEdgesFallBetweenWordsAndNeverInsideOne() {
        let w = words("One two three. Four five six.")
        let got = VoiceFitClips.pieces(w)
        let second = got.first { $0.text == "Four five six." }!
        XCTAssertGreaterThanOrEqual(second.start, w[2].end)
        XCTAssertLessThanOrEqual(second.start, w[3].start)
        XCTAssertGreaterThanOrEqual(got[0].start, 0)
    }

    func testScrapsAreDroppedUnlessTheyAreAllThereIs() {
        XCTAssertFalse(VoiceFitClips.pieces(words("Hi. This one is long enough to keep.")).contains { $0.text == "Hi." })
        XCTAssertEqual(VoiceFitClips.pieces(words("Hi.")).map(\.text), ["Hi."])
        XCTAssertTrue(VoiceFitClips.pieces([]).isEmpty)
    }

    func testNoPunctuationIsOnePiece() {
        XCTAssertEqual(VoiceFitClips.pieces(words("no punctuation in here at all")).count, 1)
    }

    func testAnHourOfAudioIsCutToTheFirstMinute() {
        let long = VoiceFitClips.pieces(words(Array(repeating: "one two three four.", count: 200).joined(separator: " ")))
        XCTAssertLessThanOrEqual(long.map(\.end).max()!, VoiceFitClips.maximumSeconds + 0.2)
    }

    func testOneSupertonicStyleServesBothEngines() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VoiceLibrary(directory: root)
        let meta = try lib.save(name: "Baked", refWav: nil, refText: "",
                                engines: ["supertonic": ["style.json": Data("{}".utf8)]])
        XCTAssertNotNil(lib.renditionStyleURL(meta.slug, engine: BackendID.supertonic.rawValue))
        XCTAssertEqual(lib.renditionStyleURL(meta.slug, engine: BackendID.supertonicANE.rawValue),
                       lib.renditionStyleURL(meta.slug, engine: BackendID.supertonic.rawValue))
        XCTAssertTrue(lib.capabilities(meta.slug).supports(.supertonicANE))
        XCTAssertTrue(lib.capabilities(meta.slug).carries(.supertonicANE))
        XCTAssertFalse(lib.capabilities(meta.slug).supports(.kokoro))
    }
}
