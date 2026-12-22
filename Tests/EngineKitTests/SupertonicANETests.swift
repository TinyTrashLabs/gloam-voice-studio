import XCTest
@testable import EngineKit

@available(macOS 15.0, iOS 18.0, *)
final class SupertonicANETests: XCTestCase {
    // MARK: Backend

    func testBackendRunsOnTheNeuralEngineWithThePresetVoices() {
        let b = BackendID.supertonicANE
        XCTAssertEqual(b.rawValue, "supertonic-3-ane")
        XCTAssertEqual(b.speechFamily, .neuralEngine)
        XCTAssertFalse(b.isQwenANE)
        XCTAssertEqual(b.controls.presetSpeakers, BackendID.supertonicVoices)
        XCTAssertEqual(b.controls.knobs.numSteps, 1...8)
        XCTAssertNotNil(b.controls.knobs.speed)
        XCTAssertTrue(b.spec.needsLicenseAck)
        XCTAssertEqual(b.spec.defaultSampleRate, 44100)
        XCTAssertEqual(QwenANEModelSet.neuralEngine(b)?.folderName, "supertonic-3-ane")
        XCTAssertNil(QwenANEModelSet.of(b), "the Qwen-only list must not gain the Supertonic set")
    }

    // MARK: Text

    func testSentencesKeepTheirPunctuation() {
        XCTAssertEqual(SupertonicANESpeechModel.sentences("Ooh, really? I found a berry! It was big."),
                       ["Ooh, really?", "I found a berry!", "It was big."])
        XCTAssertEqual(SupertonicANESpeechModel.sentences("no punctuation here"), ["no punctuation here"])
        XCTAssertEqual(SupertonicANESpeechModel.sentences("Wait... what?!"), ["Wait...", "what?!"])
        XCTAssertEqual(SupertonicANESpeechModel.sentences("Hi. \"Yes.\""), ["Hi.", "\"Yes.\""])
        XCTAssertEqual(SupertonicANESpeechModel.sentences("  "), [])
    }

    func testSplitPrefersACommaNearTheMiddle() throws {
        let (a, b) = try XCTUnwrap(SupertonicANESpeechModel.split("one two three, four five six"))
        XCTAssertEqual(a, "one two three,")
        XCTAssertEqual(b, "four five six")
        let (c, d) = try XCTUnwrap(SupertonicANESpeechModel.split("alpha beta gamma delta"))
        XCTAssertEqual(c + " " + d, "alpha beta gamma delta")
        XCTAssertNil(SupertonicANESpeechModel.split("word"))
    }

    func testSizeIsTheSmallestBucketThatFits() {
        XCTAssertEqual(SupertonicANESpeechModel.size(for: 1), 64)
        XCTAssertEqual(SupertonicANESpeechModel.size(for: 64), 64)
        XCTAssertEqual(SupertonicANESpeechModel.size(for: 65), 128)
        XCTAssertEqual(SupertonicANESpeechModel.size(for: 256), 256)
        XCTAssertNil(SupertonicANESpeechModel.size(for: 257))
    }

    func testLanguageFallsBackToEnglish() {
        XCTAssertEqual(SupertonicANESpeechModel.language(nil), "en")
        XCTAssertEqual(SupertonicANESpeechModel.language("auto"), "en")
        XCTAssertEqual(SupertonicANESpeechModel.language("de"), "de")
        XCTAssertEqual(SupertonicANESpeechModel.language("xx"), "en")
    }

    func testSeededNoiseRepeatsAndIsStandardNormal() {
        var a = SplitMix64(seed: 7), b = SplitMix64(seed: 7)
        let xs = (0..<20_000).map { _ in a.gaussian() }
        XCTAssertEqual(xs.prefix(5).map { $0 }, (0..<5).map { _ in b.gaussian() })
        let mean = xs.reduce(0, +) / Float(xs.count)
        let variance = xs.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(xs.count)
        XCTAssertEqual(mean, 0, accuracy: 0.03)
        XCTAssertEqual(variance, 1, accuracy: 0.05)
    }

    // MARK: Real model set (GLOAM_SUPERTONIC_ANE_MODELS)

    private func installedSet() throws -> URL {
        guard let p = ProcessInfo.processInfo.environment[QwenANEModelSet.supertonic3.environmentKey], !p.isEmpty else {
            throw XCTSkip("\(QwenANEModelSet.supertonic3.environmentKey) is not set")
        }
        return URL(fileURLWithPath: p)
    }

    func testTextIdsMatchTheUpstreamFrontend() throws {
        let dir = try installedSet()
        let text = try SupertonicANEText(indexerURL: dir.appendingPathComponent("unicode_indexer.json"))
        // supertonic 1.x TextProcessor(["Ooh, really?"], "en")
        XCTAssertEqual(try text.encode("Ooh, really?", lang: "en"),
                       [29, 64, 73, 31, 47, 74, 67, 13, 2, 77, 64, 60, 71, 71, 84, 32, 29, 16, 64, 73, 31])
    }

    func testRendersALineAtTheRightLengthAndStreamsBySentence() async throws {
        let model = try await SupertonicANESpeechModel.load(directory: try installedSet())
        var r = ProviderRequest(text: "Ooh, really? I found the biggest berry this morning.")
        r.speaker = "F4"; r.numSteps = 4; r.seed = 1
        var chunks: [[Float]] = []
        for try await c in model.synthesizeStream(r) { chunks.append(c) }
        XCTAssertEqual(chunks.count, 2)
        let seconds = chunks.map { Double($0.count) / 44100 }
        XCTAssertEqual(seconds[0], 1.2, accuracy: 0.6)
        XCTAssertEqual(seconds[1], 2.7, accuracy: 1.2)
        for c in chunks {
            let rms = (c.map { $0 * $0 }.reduce(0, +) / Float(c.count)).squareRoot()
            XCTAssertGreaterThan(rms, 0.01, "speech, not silence")
            XCTAssertLessThan(c.map(abs).max() ?? 0, 1.5)
        }
        let same = try await model.synthesize(r)
        XCTAssertEqual(same.count, chunks.joined().count, "a seed renders the same take")
    }
}
