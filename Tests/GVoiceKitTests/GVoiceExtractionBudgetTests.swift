import XCTest
import ZIPFoundation
@testable import GVoiceKit

/// `.gvoice` members are inflated against real byte budgets, not the sizes a
/// (possibly hostile) zip header declares.
final class GVoiceExtractionBudgetTests: XCTestCase {
    /// A pack whose `name` member's headers claim `declared` uncompressed bytes,
    /// whatever it really inflates to — the zip-bomb shape. ZIPFoundation inflates
    /// by compressed size, so the lie survives into extraction.
    static func lyingPack(_ entries: [(name: String, data: Data)], lieAbout name: String,
                          declared: UInt32) throws -> Data {
        var bytes = [UInt8](try GVoice.makeArchive(entries: entries))
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func put32(_ value: UInt32, at: Int) {
            for i in 0..<4 { bytes[at + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
        }
        let target = Array(name.utf8)
        var patched = 0
        var i = 0
        while i + 46 <= bytes.count {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 0x01, bytes[i + 3] == 0x02 {
                // Central directory header: uncompressed size at +24, name at +46.
                let n = u16(i + 28)
                if Array(bytes[(i + 46)..<(i + 46 + n)]) == target { put32(declared, at: i + 24); patched += 1 }
            } else if bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 0x03, bytes[i + 3] == 0x04 {
                // Local file header: uncompressed size at +22, name at +30.
                let n = u16(i + 26)
                if i + 30 + n <= bytes.count, Array(bytes[(i + 30)..<(i + 30 + n)]) == target {
                    put32(declared, at: i + 22)
                }
            }
            i += 1
        }
        XCTAssertEqual(patched, 1, "central directory entry for \(name) not found")
        return Data(bytes)
    }

    private func entry(_ pack: Data, _ name: String) throws -> (Archive, Entry) {
        let archive = try Archive(data: pack, accessMode: .read)
        return (archive, try XCTUnwrap(archive[name]))
    }

    func testLyingHeaderIsStoppedByTheRealByteCount() throws {
        let bomb = Data(repeating: 0, count: 1_000_000)   // deflates to ~1 KB
        let pack = try Self.lyingPack([("source/ref.wav", bomb)], lieAbout: "source/ref.wav", declared: 10)
        let (archive, member) = try entry(pack, "source/ref.wav")
        XCTAssertEqual(member.uncompressedSize, 10, "the header lies")
        XCTAssertThrowsError(try GVoice.extract(member, from: archive, limit: 64_000)) {
            XCTAssertEqual($0 as? GVoice.ExtractionOverflow, .entry("source/ref.wav"))
        }
    }

    func testDeclaredOversizeIsRefusedBeforeInflating() throws {
        let pack = try GVoice.makeArchive(entries: [("a.bin", Data(repeating: 1, count: 5_000))])
        let (archive, member) = try entry(pack, "a.bin")
        XCTAssertThrowsError(try GVoice.extract(member, from: archive, limit: 4_999)) {
            XCTAssertEqual($0 as? GVoice.ExtractionOverflow, .entry("a.bin"))
        }
        XCTAssertEqual(try GVoice.extract(member, from: archive, limit: 5_000).count, 5_000)
    }

    func testSharedBudgetCapsTheTotal() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("a.bin", Data(repeating: 1, count: 4_000)),
            ("b.bin", Data(repeating: 2, count: 4_000)),
        ])
        let archive = try Archive(data: pack, accessMode: .read)
        let budget = GVoice.ExtractionBudget(6_000)
        XCTAssertEqual(try GVoice.extract(try XCTUnwrap(archive["a.bin"]), from: archive,
                                          limit: 10_000, budget: budget).count, 4_000)
        XCTAssertEqual(budget.remaining, 2_000)
        XCTAssertThrowsError(try GVoice.extract(try XCTUnwrap(archive["b.bin"]), from: archive,
                                                limit: 10_000, budget: budget)) {
            XCTAssertEqual($0 as? GVoice.ExtractionOverflow, .budget)
        }
    }

    func testOversizedManifestIsAnInvalidPackEvenWhenItsHeaderLies() throws {
        let padding = String(repeating: " ", count: 1_200_000)
        let manifest = Data(#"{"gvoice":2,"name":"X"\#(padding)}"#.utf8)
        let pack = try Self.lyingPack([("manifest.json", manifest)], lieAbout: "manifest.json", declared: 40)
        for read in [{ try GVoice.manifest(ofPack: pack) }, { try GVoice.manifest(of: pack) }] {
            XCTAssertThrowsError(try read()) {
                guard case .invalidArchive(let m) = $0 as? StudioError else {
                    return XCTFail("expected invalidArchive, got \($0)")
                }
                XCTAssertTrue(m.contains("manifest.json is larger"), m)
            }
        }
    }

    func testRealPacksFitTheLimits() throws {
        let packs = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("packs")
        let urls = try FileManager.default.contentsOfDirectory(at: packs, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "gvoice" }
        XCTAssertFalse(urls.isEmpty)
        for url in urls {
            let archive = try Archive(data: try Data(contentsOf: url), accessMode: .read)
            let budget = GVoice.ExtractionBudget()
            for member in archive where member.type == .file {
                let limit = member.path == "manifest.json" ? GVoice.maxManifestBytes : GVoice.maxEntryBytes
                XCTAssertNoThrow(try GVoice.extract(member, from: archive, limit: limit, budget: budget),
                                 "\(url.lastPathComponent): \(member.path)")
            }
        }
    }
}
