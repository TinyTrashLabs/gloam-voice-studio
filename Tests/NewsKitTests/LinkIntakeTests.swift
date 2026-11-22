import Foundation
import NewsKit
import XCTest

final class LinkIntakeTests: XCTestCase {
    func testQueryClassifiesPagesSitesWordsAndEmpty() {
        XCTAssertEqual(NewsQuery.classify("  "), .empty)
        XCTAssertEqual(NewsQuery.classify("rivers in cities"), .words("rivers in cities"))
        XCTAssertEqual(NewsQuery.classify("www.Aeon.co"), .site(URL(string: "https://aeon.co")!))
        XCTAssertEqual(NewsQuery.classify("rivian"), .site(URL(string: "https://rivian.com")!))
        XCTAssertEqual(NewsQuery.classify("2026"), .words("2026"))
        XCTAssertEqual(NewsQuery.classify("v1.2"), .words("v1.2"))
        XCTAssertEqual(NewsQuery.classify("example.com/a"), .page(URL(string: "https://example.com/a")!))
        XCTAssertEqual(NewsQuery.classify("192.0.2.1/a"), .page(URL(string: "https://192.0.2.1/a")!))
        XCTAssertEqual(NewsQuery.classify("https://example.com"), .page(URL(string: "https://example.com")!))
        XCTAssertEqual(NewsQuery.classify("http://example.com/a"), .page(URL(string: "http://example.com/a")!))
    }

    func testBareDomainWithRootPathStaysASiteWhileQueriesArePages() {
        XCTAssertEqual(NewsQuery.classify("www.aeon.co/"), .site(URL(string: "https://aeon.co")!))
        XCTAssertEqual(NewsQuery.classify("example.com/?story=1"), .page(URL(string: "https://example.com/?story=1")!))
    }

    func testIntakeAcceptsHTTPAndHTTPSAndNormalizesTracking() {
        XCTAssertEqual(LinkIntakeDecision.decide("http://EXAMPLE.com/a?utm_source=rss#top"),
                       .pasteStory(url: URL(string: "http://example.com/a")!, id: "user-links#5bd48fa66118084c"))
        XCTAssertEqual(LinkIntakeDecision.decide("example.com"), .addSite(URL(string: "https://example.com")!))
        XCTAssertEqual(LinkIntakeDecision.decide("rivers in cities"), .reject)
    }

    func testInvalidAndCredentialBearingAddressesAreRejectedInsteadOfSiteLookups() {
        for input in ["file:///private/story", "javascript:alert(1)", "data:text/html,hello", "/story", "https:///story",
                      "https://user:pass@example.com/a", "https://@example.com/a", "https://%FF@example.com/a",
                      "user:pass@example.com/a", "ftp://example.com/a", "https://example.com/a b",
                      "file:///private/some file", "javascript:alert('two words')"] {
            XCTAssertEqual(NewsQuery.classify(input), .invalid, input)
            XCTAssertEqual(LinkIntakeDecision.decide(input), .reject, input)
        }
    }

    func testCanonicalYourLinksIDUsesIOSHashWithoutLeakingAddress() {
        XCTAssertEqual(LinkIntakeDecision.storyID(for: URL(string: "https://example.com/story?utm_source=rss#top")!),
                       "user-links#ab116c15d8ac8b52")
        XCTAssertEqual(LinkIntakeDecision.storyID(for: URL(string: "https://EXAMPLE.com/story")!),
                       "user-links#ab116c15d8ac8b52")
        XCTAssertNil(LinkIntakeDecision.storyID(for: URL(string: "file:///private/story")!))
    }

    func testTerminalDNSRootDotHonorsNPRPolicyWithoutAdmittingLookalikes() {
        for address in ["https://npr.org./story", "https://WWW.NPR.ORG./story", "https://feeds.npr.org./story"] {
            let url = URL(string: address)!
            let canonical = URL(string: address.lowercased())!
            XCTAssertEqual(LinkIntakeDecision.decide(address), .openPlayerOnly(canonical))
            XCTAssertTrue(NewsSource(id: "npr", title: "NPR", site: url, feed: url).playerOnly)
        }
        for address in ["https://npr.org.evil.example./story", "https://notnpr.org./story"] {
            let url = URL(string: address)!
            guard case .pasteStory = LinkIntakeDecision.decide(address) else { return XCTFail("Not an NPR host") }
            XCTAssertFalse(NewsSource(id: "other", title: "Other", site: url, feed: url).playerOnly)
        }
    }

    func testNPRAndPublisherSourcePolicyReturnPlayerOnly() {
        let source = NewsSource(id: "player", title: "Publisher", site: URL(string: "https://publisher.example")!,
                                feed: URL(string: "https://publisher.example/feed")!, playerOnly: true)
        for input in ["https://npr.org/story", "https://www.npr.org/story", "https://feeds.npr.org/story"] {
            XCTAssertEqual(LinkIntakeDecision.decide(input), .openPlayerOnly(URL(string: input)!))
        }
        XCTAssertEqual(LinkIntakeDecision.decide("https://publisher.example/a", source: source),
                       .openPlayerOnly(URL(string: "https://publisher.example/a")!))
        guard case .pasteStory = LinkIntakeDecision.decide("https://npr.org.evil.example/a") else { return XCTFail("Not NPR") }
    }
}
