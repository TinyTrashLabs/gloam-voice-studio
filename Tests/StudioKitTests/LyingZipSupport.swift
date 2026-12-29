import XCTest
@testable import GVoiceKit

/// Copy of `GVoiceExtractionBudgetTests.lyingPack` (GVoiceKitTests), which this
/// target can't import: builds a zip whose headers misstate one member's size.
enum GVoiceExtractionBudgetTestsSupport {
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
}
