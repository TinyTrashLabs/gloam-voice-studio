import Foundation
import NewsKit
import XCTest

final class FeedDiscoveryTests: XCTestCase, @unchecked Sendable {
    func testDirectFeedUsesFinalRedirectURLAndResolvesRelativeStories() async throws {
        let fetcher = FixtureFetcher { request in
            NewsFetchResponse(data: Data("<rss><channel><item><link>/story</link></item></channel></rss>".utf8), finalURL: URL(string: "https://final.example/rss")!)
        }
        let result = try await FeedDiscovery(fetcher: fetcher).discover(URL(string: "https://start.example")!)
        XCTAssertEqual(result.feedURL.absoluteString, "https://final.example/rss")
        XCTAssertEqual(result.feed.stories.first?.link?.absoluteString, "https://final.example/story")
    }
    func testAlternateLinkResolvesAgainstRedirectedPageAndReturnsRedirectedFeed() async throws {
        let fetcher = FixtureFetcher { request in
            if request.url.host == "start.example" {
                return NewsFetchResponse(data: fixture("discovery"), finalURL: URL(string: "https://page.example/home")!)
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
