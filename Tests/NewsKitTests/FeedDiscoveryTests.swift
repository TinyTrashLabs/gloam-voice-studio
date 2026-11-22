import Foundation
import NewsKit
import XCTest

final class FeedDiscoveryTests: XCTestCase, @unchecked Sendable {
    func testFetcherThrownTerminalErrorsEscapeFirstFallbackUnchanged() async throws {
        let errors: [any Error & Sendable] = [FeedDiscoveryError.responseTooLarge, FeedParseError.responseTooLarge,
                                             FeedParseError.entitiesForbidden, FeedParseError.depthLimit,
                                             FeedParseError.itemLimit, FeedParseError.textLimit]
        for expected in errors {
            let fetcher = ThrowingLimitFetcher(error: expected)
            do {
                _ = try await FeedDiscovery(fetcher: fetcher).discover(URL(string: "https://example.com/start")!)
                XCTFail("terminal fetch error was swallowed")
            } catch {
                if let expected = expected as? FeedParseError { XCTAssertEqual(error as? FeedParseError, expected) }
                else { XCTAssertEqual(error as? FeedDiscoveryError, .responseTooLarge) }
            }
            let count = await fetcher.count
            XCTAssertEqual(count, 2)
        }
    }
    func testHTML5AlternateDiscoveryWithOmittedHTMLStartTag() async throws {
        let page = "<!DOCTYPE html><head><link rel='alternate' type='application/rss+xml' href='/updates'></head><body>Home"
        let fetcher = FixtureFetcher { request in
            if request.url.path == "/start" { return NewsFetchResponse(data: Data(page.utf8), finalURL: request.url) }
            guard request.url.path == "/updates" else { throw TestFailure.unexpectedRequest }
            return NewsFetchResponse(data: fixture("rdf"), finalURL: request.url)
        }
        let result = try await FeedDiscovery(fetcher: fetcher).discover(URL(string: "https://example.com/start")!)
        XCTAssertEqual(result.feedURL.absoluteString, "https://example.com/updates")
        XCTAssertEqual(result.feed.stories.first?.title, "One")
    }
    func testTerminalParserRejectionsStopDiscoveryWithoutFurtherRequests() async throws {
        let cases: [(Data, FeedFetchLimits, FeedParseError)] = [
            (fixture("hostile"), .init(), .entitiesForbidden),
            (Data("<rss><channel><item/></channel></rss>".utf8), .init(maxXMLDepth: 2), .depthLimit),
            (Data("<rss><channel><item/><item/></channel></rss>".utf8), .init(maxItems: 1), .itemLimit),
            (Data("<rss><channel><title>long title</title></channel></rss>".utf8), .init(maxTextBytes: 3), .textLimit)
        ]
        for (data, limits, expected) in cases {
            for fallback in [false, true] {
                let fetcher = RejectedFeedFetcher(data: data, firstPage: fallback)
                do {
                    _ = try await FeedDiscovery(fetcher: fetcher, limits: limits).discover(URL(string: "https://example.com/start")!)
                    XCTFail("rejected feed was accepted")
                } catch { XCTAssertEqual(error as? FeedParseError, expected) }
                let count = await fetcher.count
                XCTAssertEqual(count, fallback ? 2 : 1)
            }
        }
        let oversized = RejectedFeedFetcher(data: Data(repeating: 65, count: 9), firstPage: true)
        do {
            _ = try await FeedDiscovery(fetcher: oversized, limits: .init(maxResponseBytes: 8)).discover(URL(string: "https://example.com/start")!)
            XCTFail("oversized fallback was accepted")
        } catch { XCTAssertEqual(error as? FeedDiscoveryError, .responseTooLarge) }
        let count = await oversized.count
        XCTAssertEqual(count, 2)
    }
    func testDirectFeedUsesFinalRedirectURLAndResolvesRelativeStories() async throws {
        let fetcher = FixtureFetcher { request in
            NewsFetchResponse(data: Data("<rss><channel><item><title>Relative story</title><link>/story</link></item></channel></rss>".utf8), finalURL: URL(string: "https://final.example/rss")!)
        }
        let result = try await FeedDiscovery(fetcher: fetcher).discover(URL(string: "https://start.example")!)
        XCTAssertEqual(result.feedURL.absoluteString, "https://final.example/rss")
        XCTAssertEqual(result.feed.stories.first?.link?.absoluteString, "https://final.example/story")
    }
    func testAlternateLinkResolvesAgainstRedirectedPageAndReturnsRedirectedFeed() async throws {
        let fetcher = FixtureFetcher { request in
            if request.url.host == "start.example" {
                return NewsFetchResponse(data: Data("<!DOCTYPE html>".utf8) + fixture("discovery"), finalURL: URL(string: "https://page.example/home")!)
            }
            guard request.url.absoluteString == "https://page.example/updates?x=1&y=2" else { throw TestFailure.unexpectedRequest }
            return NewsFetchResponse(data: fixture("rdf"), finalURL: URL(string: "https://feed.example/final")!)
        }
        let result = try await FeedDiscovery(fetcher: fetcher).discover(URL(string: "https://start.example")!)
        XCTAssertEqual(result.feedURL.absoluteString, "https://feed.example/final")
        XCTAssertEqual(result.feed.stories.first?.title, "One")
    }
    func testFallbackPathsInOrderUntilLastCandidateSucceeds() async throws {
        let fetcher = OrderedFetcher()
        let result = try await FeedDiscovery(fetcher: fetcher).discover(URL(string: "https://example.com/article")!)
        XCTAssertEqual(result.feedURL.absoluteString, "https://example.com/feed.xml")
        let visited = await fetcher.visited
        XCTAssertEqual(visited, ["/article", "/feed", "/rss", "/rss.xml", "/atom.xml", "/index.xml", "/feed.xml"])
        XCTAssertEqual(FeedDiscoveryPolicy.candidateURLs(for: URL(string: "http://example.com:80/a?q=1")!).map(\.absoluteString), [
            "https://example.com/feed", "https://example.com/rss", "https://example.com/rss.xml", "https://example.com/atom.xml", "https://example.com/index.xml", "https://example.com/feed.xml"])
    }
    func testUnsafeInputAndRedirectFailWithoutFurtherFetching() async {
        let fetcher = FixtureFetcher { _ in throw TestFailure.unexpectedRequest }
        for raw in ["file:///tmp/a", "javascript:alert(1)", "https://u:p@example.com", "https:/missing"] {
            do {
                _ = try await FeedDiscovery(fetcher: fetcher).discover(URL(string: raw)!)
                XCTFail("unsafe input accepted")
            } catch { XCTAssertEqual(error as? FeedDiscoveryError, .invalidURL) }
        }
        let redirect = FixtureFetcher { _ in NewsFetchResponse(data: fixture("rdf"), finalURL: URL(string: "file:///private")!) }
        do {
            _ = try await FeedDiscovery(fetcher: redirect).discover(URL(string: "https://example.com")!)
            XCTFail("unsafe redirect accepted")
        } catch { XCTAssertEqual(error as? FeedDiscoveryError, .invalidURL) }
    }
    func testCancellationIsNotSwallowedByFallback() async {
        let fetcher = FixtureFetcher { request in
            if request.url.path == "/feed" { throw CancellationError() }
            return NewsFetchResponse(data: Data("<html/>".utf8), finalURL: request.url)
        }
        do {
            _ = try await FeedDiscovery(fetcher: fetcher).discover(URL(string: "https://example.com")!)
            XCTFail("cancellation swallowed")
        } catch { XCTAssertTrue(error is CancellationError) }
    }
    func testResponseLimitAndStatusAreEnforced() async {
        for response in [NewsFetchResponse(data: Data(repeating: 65, count: 11), finalURL: URL(string: "https://example.com")!), NewsFetchResponse(data: fixture("rdf"), finalURL: URL(string: "https://example.com")!, statusCode: 500)] {
            let fetcher = FixtureFetcher { _ in response }
            do {
                _ = try await FeedDiscovery(fetcher: fetcher, limits: .init(maxResponseBytes: 10)).discover(URL(string: "https://example.com")!)
                XCTFail("invalid response accepted")
            } catch { XCTAssertTrue(error is FeedDiscoveryError) }
        }
    }
}
private enum TestFailure: Error { case unexpectedRequest }
private struct FixtureFetcher: NewsFetching {
    let handler: @Sendable (NewsFetchRequest) async throws -> NewsFetchResponse
    init(_ handler: @escaping @Sendable (NewsFetchRequest) async throws -> NewsFetchResponse) { self.handler = handler }
    func fetch(_ request: NewsFetchRequest) async throws -> NewsFetchResponse { try await handler(request) }
}
private actor OrderedFetcher: NewsFetching {
    var visited: [String] = []
    func fetch(_ request: NewsFetchRequest) async throws -> NewsFetchResponse {
        visited.append(request.url.path)
        return NewsFetchResponse(data: request.url.path == "/feed.xml" ? fixture("rdf") : Data("<html/>".utf8), finalURL: request.url)
    }
}

private actor RejectedFeedFetcher: NewsFetching {
    let data: Data
    let firstPage: Bool
    var count = 0
    init(data: Data, firstPage: Bool) { self.data = data; self.firstPage = firstPage }
    func fetch(_ request: NewsFetchRequest) async throws -> NewsFetchResponse {
        count += 1
        let body = firstPage && count == 1 ? Data("<html/>".utf8) : data
        return NewsFetchResponse(data: body, finalURL: request.url)
    }
}

private actor ThrowingLimitFetcher: NewsFetching {
    let error: any Error & Sendable
    var count = 0
    init(error: any Error & Sendable) { self.error = error }
    func fetch(_ request: NewsFetchRequest) async throws -> NewsFetchResponse {
        count += 1
        if count == 1 { return NewsFetchResponse(data: Data("<html/>".utf8), finalURL: request.url) }
        throw error
    }
}
