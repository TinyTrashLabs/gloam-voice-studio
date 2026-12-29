import Foundation
import XCTest
@testable import QwenANE

/// The prompt through "decode" a row at a time (`prefillOnDecode`, iOS's default: the prefill function would
/// cost a second full copy of the talker's weights on the Neural Engine) against the 64-row "prefill" function.
/// The two compute the same causal rows into the same KV state; they differ only in fp16 rounding.
final class QwenPrefillOnDecodeTests: XCTestCase {
    @available(iOS 18.0, macOS 15.0, *)
    func testPrefillOnDecodeTracksChunkedPrefillAndPython() throws {
        try QwenTestModels.requireSlow()
        let dir = try QwenTestModels.directory()
        let chunked = try QwenTestModels.engine()
        XCTAssertFalse(chunked.talker.prefillsOnDecode)
        let rows = try QwenANEEngine(modelsDirectory: dir, prefillOnDecode: true)
        XCTAssertTrue(rows.talker.prefillsOnDecode)
        let voice = try chunked.loadVoice(named: "jeff")
        let ref = QwenANETests.frames16(try QwenANETests.loadInt16Values("jeff_codes"))

        func forcedPicks(_ e: QwenANEEngine) throws -> [[Int]] {
            e.talker.forced = ref
            defer { e.talker.forced = nil }
            _ = try e.render(text: QwenANETests.jeffText, voice: voice, seed: 7)
            return e.talker.forcedPicks
        }
        let a = try forcedPicks(chunked), b = try forcedPicks(rows)
        XCTAssertEqual(a.count, ref.count); XCTAssertEqual(b.count, ref.count)
        func agree(_ x: [[Int]], _ y: [[Int]]) -> (frames: Double, g0: Double, subs: Double) {
            let n = Double(min(x.count, y.count))
            let f = Double(zip(x, y).filter { $0 == $1 }.count)
            let g = Double(zip(x, y).filter { $0[0] == $1[0] }.count)
            let s = Double(zip(x, y).reduce(0) { $0 + zip($1.0, $1.1).dropFirst().filter { $0 == $1 }.count })
            return (100 * f / n, 100 * g / n, 100 * s / (n * 15))
        }
        let rowsVsChunked = agree(b, a), rowsVsPy = agree(b, ref), chunkedVsPy = agree(a, ref)
        print(String(format: "prefill-on-decode vs chunked: frames %.1f%% g0 %.1f%% subs %.1f%%", rowsVsChunked.frames, rowsVsChunked.g0, rowsVsChunked.subs))
        print(String(format: "prefill-on-decode vs python:  frames %.1f%% g0 %.1f%% subs %.1f%%", rowsVsPy.frames, rowsVsPy.g0, rowsVsPy.subs))
        print(String(format: "chunked vs python:            frames %.1f%% g0 %.1f%% subs %.1f%%", chunkedVsPy.frames, chunkedVsPy.g0, chunkedVsPy.subs))
        // The same gates the chunked path meets against the Python reference (testForcedParityWithPythonCodes).
        XCTAssertGreaterThanOrEqual(rowsVsPy.g0, 95)
        XCTAssertGreaterThanOrEqual(rowsVsPy.subs, 90)
        XCTAssertGreaterThanOrEqual(rowsVsPy.frames, 60)

        // Free-running timing, first line of the voice (no cached prefix) and the next (prefix reused).
        for (name, e) in [("chunked", chunked), ("on-decode", rows)] {
            e.dropCaches()
            let first = try e.render(text: QwenANETests.jeffText, voice: voice, seed: 7)
            let next = try e.render(text: QwenANETests.jeffText, voice: voice, seed: 8)
            print(String(format: "%@: first line prefill %.2fs (rtf %.2f, stop %@), next line prefill %.2fs (reused %d rows)",
                         name, first.timings.prefill, first.timings.total / first.audioSeconds, first.stopReason.rawValue,
                         next.timings.prefill, next.prefixRowsReused))
            XCTAssertEqual(first.stopReason, .eos)
        }
    }
}

extension QwenANETests {
    /// The int16 .npy fixture's values (little-endian, header skipped).
    static func loadInt16Values(_ name: String) throws -> [Int16] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "npy", subdirectory: "Fixtures"))
        let d = try Data(contentsOf: url)
        let hlen = Int(d[8]) | Int(d[9]) << 8
        return d.dropFirst(10 + hlen).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    }

    static func frames16(_ v: [Int16]) -> [[Int]] {
        (0..<(v.count / 16)).map { f in (0..<16).map { Int(v[f * 16 + $0]) } }
    }
}
