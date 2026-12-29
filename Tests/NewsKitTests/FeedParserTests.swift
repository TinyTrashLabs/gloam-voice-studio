import Foundation
@testable import NewsKit
import XCTest

final class FeedParserTests: XCTestCase {
    private let fetched = Date(timeIntervalSince1970: 100)
    private func parse(_ xml: String, limits: FeedFetchLimits = .init()) throws -> NewsFeed {
        try NewsFeedParser(limits: limits).parse(data: Data(xml.utf8), sourceID: "source", fetchedAt: fetched)
    }
    func testUnreadableHeadlinesNeverReachMergedSnapshotOrBriefingButLinksRemain() throws {
        let xml = """
        <rss><channel>
        <item><guid>numbers</guid><title>1234 !!!</title></item>
        <item><guid>nonlatin</guid><title>Новости дня сегодня - NASA</title></item>
        <item><guid>valid</guid><title>Webb spots a burst - Новости</title></item>
        </channel></rss>
        """
        let feed = try parse(xml)
        XCTAssertEqual(feed.stories.map(\.title), ["Webb spots a burst - Новости"])
        let link = NewsStory(id: "pasted", sourceID: NewsSource.linksSourceID, title: "1234 !!!", fetched: fetched)
        let snapshot = StoryRules.merge(existing: NewsSnapshot(stories: [link]), incoming: feed.stories,
                                        now: fetched, limits: .standard)
        let expectedIDs = Set([link.id] + feed.stories.map(\.id))
        XCTAssertEqual(Set(snapshot.stories.map(\.id)), expectedIDs)
        let briefing = StoryRules.newStories(snapshot.stories, states: snapshot.states, lastBriefing: nil, now: fetched)
        XCTAssertEqual(Set(briefing.map(\.id)), expectedIDs)
    }

    func testArticleSelectionScalesAcrossManyParagraphsAndCandidates() {
        // This is the HTML body of a large CDATA feed item. Time only container
        // selection so the bound measures scoring rather than unrelated cleanup.
        let paragraph = "A sentence with enough characters to count as article prose for container selection."
        let html = String(repeating: "<article><p>\(paragraph)</p></article>", count: 10_000)
        let clock = ContinuousClock()
        let start = clock.now
        let selected = FeedText.storyContainer(in: html)
        let elapsed = start.duration(to: clock.now)
        XCTAssertEqual(selected, html)
        XCTAssertLessThan(elapsed, .seconds(2), "Article scoring must avoid a paragraph scan per candidate")
    }
    func testRelativeLinkExpansionAndRetainedAttributesConsumeTextBudget() throws {
        let base = "https://example.com/" + String(repeating: "a", count: 80) + "/"
        let entries = (0..<8).map { "<entry><link href=\"p\($0)\"/></entry>" }.joined()
        let xml = "<feed xml:base=\"\(base)\">\(entries)</feed>"
        XCTAssertThrowsError(try parse(xml, limits: .init(maxTextBytes: 300))) { error in
            XCTAssertEqual(error as? FeedParseError, .textLimit)
        }
        let rss = "<rss xml:base=\"\(base)\"><channel>" + (0..<8).map { "<item><link>p\($0)</link></item>" }.joined() + "</channel></rss>"
        XCTAssertThrowsError(try parse(rss, limits: .init(maxTextBytes: 300))) { error in
            XCTAssertEqual(error as? FeedParseError, .textLimit)
        }
        let artwork = "<rss xmlns:media=\"http://search.yahoo.com/mrss/\"><channel><item><media:thumbnail url=\"\(base)\"/></item></channel></rss>"
        XCTAssertThrowsError(try parse(artwork, limits: .init(maxTextBytes: 50))) { error in
            XCTAssertEqual(error as? FeedParseError, .textLimit)
        }
    }
    func testDeclarationLiteralsInCDATAAndCommentsAreAccepted() throws {
        let xml = "<rss><!-- <!DOCTYPE html> <!ENTITY literal> --><channel><item><title><![CDATA[Literal <!DOCTYPE html> and <!ENTITY example>]]></title></item></channel></rss>"
        XCTAssertEqual(try parse(xml).stories.first?.title, "Literal <!DOCTYPE html> and <!ENTITY example>")
        for declaration in ["<!DOCTYPE rss>", "<!DOCTYPE rss SYSTEM \"https://example.com/external.dtd\">", "<!DOCTYPE rss [<!ENTITY x 'expanded'>]>"] {
            for data in [Data((declaration + "<rss/>").utf8), ("<?xml version=\"1.0\" encoding=\"UTF-16\"?>" + declaration + "<rss/>").data(using: .utf16)!] {
                XCTAssertThrowsError(try NewsFeedParser.parse(data: data, sourceID: "s", fetchedAt: fetched)) { error in
                    XCTAssertEqual(error as? FeedParseError, .entitiesForbidden)
                }
            }
        }
    }
    func testArticleProseKeepsParagraphsAndDropsNavigationFooterAndPromotions() throws {
        let first = "First paragraph. " + Array(repeating: "The research team reported several useful findings today.", count: 10).joined(separator: " ")
        let second = "Second paragraph. " + Array(repeating: "The observations will inform further studies in this field.", count: 10).joined(separator: " ")
        let html = "<nav><p>Navigation promotion. Read all our other stories and subscribe today.</p></nav><article><p>\(first)</p><p>\(second)</p><p class='newsletter'>Sign up for our newsletter to get the latest updates every morning.</p><footer><p>Footer promotion. Subscribe to receive our special offers every week.</p></footer></article>"
        let xml = "<feed><subtitle><![CDATA[<p>First line.</p><p>Second line. https://example.com</p>]]></subtitle><entry><title>Article text</title><content><![CDATA[\(html)]]></content></entry></feed>"
        let feed = try parse(xml)
        XCTAssertEqual(feed.summary, "First line. Second line. https://example.com")
        let full = try XCTUnwrap(feed.stories.first?.fullText)
        XCTAssertEqual(full, first + "\n\n" + second)
    }
    func testShortParagraphFallbackAlsoExcludesNonArticleText() throws {
        let paragraphs = (0..<26).map { "Short sentence number \($0) is here." }
        let html = "<nav>Navigation promotion.</nav>" + paragraphs.map { "<p>\($0)</p>" }.joined() + "<footer>Footer promotion.</footer><p>Subscribe to our newsletter today.</p>"
        let xml = "<feed><entry><title>Article text</title><content><![CDATA[\(html)]]></content></entry></feed>"
        XCTAssertEqual(try parse(xml).stories.first?.fullText, paragraphs.joined(separator: "\n\n"))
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
            let feed = try parse("<feed><entry><title>Article text</title><content>\(body)</content></entry></feed>")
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
        <rss><channel><link>file:///secret</link><item><title>Unsafe artwork</title><link>https://user:pass@example.com/a</link>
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
