import Foundation
import NewsKit
import XCTest

final class StarterPacksTests: XCTestCase {
    func testBundledCatalogHasUniqueIDsSafeURLsAndLicensingNotes() throws {
        let pack = try StarterPackCatalog.load()
        XCTAssertEqual(pack.version, 4)
        XCTAssertGreaterThanOrEqual(pack.topics.count, 3)
        XCTAssertEqual(pack.topics.count, Set(pack.topics.map(\.id)).count)
        let sources = pack.topics.flatMap(\.sources)
        XCTAssertEqual(sources.count, Set(sources.map(\.id)).count)
        for source in sources {
            XCTAssertEqual(source.site.scheme, "https")
            XCTAssertEqual(source.feed.scheme, "https")
            XCTAssertNotNil(source.site.host)
            XCTAssertNil(source.feed.user)
            XCTAssertLessThanOrEqual(source.title.count, 22)
            XCTAssertFalse(source.terms?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        XCTAssertTrue(pack.retired?.contains("bbc-science") == true)
        XCTAssertTrue(pack.retired?.contains("npr-world") == true)
    }
    func testSourceDecodingPreservesPlayerOnlyTermsAndDefaults() throws {
        let data = Data(#"{"id":"npr","title":"NPR","site":"https://npr.org","feed":"https://npr.org/feed","fullText":false,"summaries":false,"terms":"Player only","playerOnly":true}"#.utf8)
        let source = try JSONDecoder().decode(StarterPack.Source.self, from: data)
        XCTAssertTrue(source.playerOnly)
        XCTAssertEqual(source.terms, "Player only")
        let defaultSource = try JSONDecoder().decode(StarterPack.Source.self, from: Data(#"{"id":"x","title":"X","site":"https://example.com","feed":"https://example.com/rss","fullText":true,"summaries":true}"#.utf8))
        XCTAssertFalse(defaultSource.playerOnly)
    }
}
