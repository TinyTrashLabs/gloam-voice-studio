import Foundation
import NewsKit
import XCTest

final class FeedParserTests: XCTestCase {
    private let fetched = Date(timeIntervalSince1970: 100)
    private func parse(_ xml: String, limits: FeedFetchLimits = .init()) throws -> NewsFeed {
        try NewsFeedParser(limits: limits).parse(data: Data(xml.utf8), sourceID: "source", fetchedAt: fetched)
    }
    func testRSSPreservesCDATAContentDateArtworkAndScopedIdentity() throws {
        let feed = try NewsFeedParser(feedURL: URL(string: "https://www.nasa.gov/feed")!).parse(
            data: fixture("rss"), sourceID: "nasa", fetchedAt: fetched)
        XCTAssertEqual(feed.title, "NASA")
        XCTAssertEqual(feed.summary, "Space news.")
        XCTAssertEqual(feed.language, "en-US")
        XCTAssertEqual(feed.siteLink?.absoluteString, "https://www.nasa.gov")
        XCTAssertEqual(feed.logoURL?.absoluteString, "https://www.nasa.gov/logo.png")
        let story = try XCTUnwrap(feed.stories.first)
        XCTAssertEqual(story.title, "Webb & the farthest burst")
        XCTAssertEqual(story.id, "v1:4:bmFzYQ==:guid:2:ZzE=")
        XCTAssertEqual(story.sourceID, "nasa")
        XCTAssertEqual(story.link?.absoluteString, "https://www.nasa.gov/a")
        XCTAssertEqual(story.excerpt, "Short teaser.")
        XCTAssertNotNil(story.fullText)
        XCTAssertEqual(story.language, "en-US")
        XCTAssertEqual(story.fetched, fetched)
        XCTAssertEqual(story.published, ISO8601DateFormatter().date(from: "2026-10-09T14:00:00Z"))
        XCTAssertEqual(story.imageURL?.absoluteString, "https://www.nasa.gov/thumb.jpg")
    }
    func testAtomXHTMLRelativeBaseLanguageAndFractionalDate() throws {
        let feed = try NewsFeedParser.parse(data: fixture("atom"), sourceID: "atom", fetchedAt: fetched)
        let story = try XCTUnwrap(feed.stories.first)
        XCTAssertEqual(story.title, "Hello <world>")
        XCTAssertEqual(story.link?.absoluteString, "https://atom.example/journal/2026/e")
        XCTAssertEqual(story.excerpt, "A short teaser.")
        XCTAssertTrue(story.fullText?.contains("& more here.") == true)
        XCTAssertNotNil(story.published)
        XCTAssertEqual(story.language, "fr")
        XCTAssertEqual(story.imageURL?.absoluteString, "https://atom.example/pic.jpg")
        XCTAssertEqual(feed.logoURL?.absoluteString, "https://atom.example/icon.png")
    }
    func testRDFAndMissingDate() throws {
        let feed = try NewsFeedParser.parse(data: fixture("rdf"), sourceID: "rdf", fetchedAt: fetched)
        XCTAssertEqual(feed.stories.map(\.title), ["One"])
        XCTAssertNotNil(feed.stories.first?.published)
        XCTAssertNil(try parse("<rss><channel><item><title>No date</title></item></channel></rss>").stories.first?.published)
    }
    func testFullTextFloorAndExcerptCap() throws {
        for (count, full) in [(119, false), (120, true)] {
            let body = Array(repeating: "word", count: count).joined(separator: " ")
            let feed = try parse("<feed><entry><content>\(body)</content></entry></feed>")
            XCTAssertEqual(feed.stories.first?.fullText != nil, full)
            XCTAssertEqual(feed.stories.first?.excerpt.split(separator: " ").count, 60)
        }
    }
    func testRejectsMalformedNonFeedsAndEntitiesWithoutBodyDiagnostics() throws {
        for data in [fixture("hostile"), Data("<rss><channel>SECRET".utf8), Data("<html/>".utf8)] {
            XCTAssertThrowsError(try NewsFeedParser.parse(data: data, sourceID: "s", fetchedAt: fetched)) { error in
                XCTAssertFalse(String(describing: error).contains("SECRET"))
            }
        }
    }
    func testDepthItemAndTextLimitsRejectWholeFeed() {
        let cases: [(String, FeedFetchLimits)] = [
            ("<rss><channel><item><title>deep</title></item></channel></rss>", .init(maxXMLDepth: 3)),
            ("<rss><channel><item/><item/></channel></rss>", .init(maxItems: 1)),
            ("<rss><channel><title>too much</title></channel></rss>", .init(maxTextBytes: 3))
        ]
        for (xml, limits) in cases { XCTAssertThrowsError(try parse(xml, limits: limits)) }
    }
    func testOversizeResponseFailsBeforeParsingAndOtherSourceStillSucceeds() throws {
        let parser = NewsFeedParser(limits: .init(maxResponseBytes: 4 * 1024 * 1024))
        XCTAssertThrowsError(try parser.parse(data: Data(repeating: 65, count: 4 * 1024 * 1024 + 1), sourceID: "bad", fetchedAt: fetched)) { error in
            XCTAssertEqual(error as? FeedParseError, .responseTooLarge)
        }
        XCTAssertEqual(try parser.parse(data: fixture("rdf"), sourceID: "good", fetchedAt: fetched).stories.count, 1)
    }
    func testUnsafeURLsAndTrackingPixelsAreDropped() throws {
        let feed = try parse("""
        <rss><channel><link>file:///secret</link><item><link>https://user:pass@example.com/a</link>
        <description><![CDATA[<img src="https://x.example/t.gif" width="1"><img src="http://x.example/a.jpg"><img src="https://x.example/p.jpg">]]></description>
        </item></channel></rss>
        """)
        XCTAssertNil(feed.siteLink)
        XCTAssertNil(feed.stories.first?.link)
        XCTAssertEqual(feed.stories.first?.imageURL?.absoluteString, "https://x.example/p.jpg")
    }
}

func fixture(_ name: String) -> Data {
    let url = Bundle.module.url(forResource: name, withExtension: "xml", subdirectory: "Fixtures")!
    return try! Data(contentsOf: url)
}
