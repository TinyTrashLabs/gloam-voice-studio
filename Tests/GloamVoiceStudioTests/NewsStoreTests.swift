import Foundation
import NewsKit
import XCTest
@testable import GloamVoiceStudio

@MainActor
final class NewsStoreTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 810_000_000)

    private func storage(_ sources: [NewsSource] = []) throws -> NewsStorage {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let storage = NewsStorage(root: root)
        try storage.saveSnapshot(.init(sources: sources))
        return storage
    }

    private func site(_ id: String) -> NewsSource {
        let url = URL(string: "https://example.test/" + id)!
        return .init(id: id, title: id, site: url, feed: url, addedByUser: true)
    }

    func testHTTPPolicyRequestAndResponse() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeedURLProtocol.self]
        let client = NewsHTTPClient(configuration: config)
        for raw in ["file:///tmp/feed", "ftp://example.test/feed", "https://me:pw@example.test/feed"] {
            do {
                _ = try await client.fetch(.init(url: URL(string: raw)!))
                XCTFail("Accepted invalid URL")
            } catch { XCTAssertEqual(error as? FeedDiscoveryError, .invalidURL) }
        }
        let response = try await client.fetch(.init(url: site("headers").feed, headers: ["If-None-Match": "old"]))
        XCTAssertEqual(response.finalURL, site("final").feed)
        XCTAssertEqual(response.statusCode, 203)
        XCTAssertEqual(String(decoding: response.data, as: UTF8.self), "20.0|old")
        XCTAssertEqual(response.headers.first { $0.key.lowercased() == "etag" }?.value, "new")

        for (path, limits) in [("oversize", FeedFetchLimits()), ("declared", FeedFetchLimits()),
                               ("headers", FeedFetchLimits(maxResponseBytes: 2))] {
            do {
                _ = try await client.fetch(.init(url: site(path).feed, limits: limits))
                XCTFail("Accepted oversized body")
            } catch { XCTAssertEqual(error as? FeedDiscoveryError, .responseTooLarge) }
        }
        do {
            _ = try await client.fetch(.init(url: site("unsafe-final").feed))
            XCTFail("Accepted invalid final URL")
        } catch { XCTAssertEqual(error as? FeedDiscoveryError, .invalidURL) }
    }

    func testConditionalRefreshPreservesStateAndHandlesNotModified() async throws {
        let feeds = ScriptedFeeds()
        let disk = try storage([site("one")])
        let date = now
        let store = try NewsStore(storage: disk, fetcher: feeds, now: { date })
        await store.refreshAll()
        let first = try XCTUnwrap(store.snapshot.stories.first)
        store.updateStoryState(id: first.id) { $0.heard = true; $0.voice = "reader" }
        await feeds.setStatus(304)
        await store.refresh(sourceID: "one")

        let request = await feeds.requests.last
        XCTAssertEqual(request?.headers["If-None-Match"], "v1")
        XCTAssertEqual(request?.headers["If-Modified-Since"], "Sun, 22 Nov 2026 13:00:00 GMT")
        var snapshot = try disk.loadSnapshot()
        XCTAssertEqual(snapshot.stories.first, first)
        XCTAssertEqual(snapshot.sources.first?.etag, "v2")
        XCTAssertEqual(snapshot.sources.first?.lastModified, "Sun, 22 Nov 2026 13:00:00 GMT")

        await feeds.setStatus(200)
        await store.refreshAll()
        snapshot = try disk.loadSnapshot()
        XCTAssertEqual(snapshot.stories.count, 1)
        XCTAssertEqual(snapshot.stories.first?.id, first.id)
        XCTAssertEqual(snapshot.states[first.id]?.voice, "reader")
        XCTAssertEqual(snapshot.states[first.id]?.heard, true)
    }

    func testFourGlobalSlotsAndEachSettledSourceIsDurable() async throws {
        let feeds = ScriptedFeeds(held: true)
        let ids = (0..<7).map(String.init) + ["bad"]
        var extra = site("manual")
        extra.addedByUser = false
        let disk = try storage(ids.map(site) + [extra])
        let date = now
        let store = try NewsStore(storage: disk, fetcher: feeds, now: { date })
        let batch = Task { await store.refreshAll() }
        defer { batch.cancel() }
        try await waitUntil { await feeds.requests.count >= 4 }
        let manual = Task { await store.refresh(sourceID: "manual") }
        defer { manual.cancel() }
        let addition = Task { try await store.addSite(site("discovery").site) }
        defer { addition.cancel() }
        let first = await feeds.requests[0].url.lastPathComponent
        await feeds.release(first)
        try await waitUntil { try disk.loadSnapshot().sources.first { $0.id == first }?.lastFetched == date ||
            disk.loadSnapshot().sources.first { $0.id == first }?.failures == 1 }
        await feeds.releaseAll()
        await batch.value
        await manual.value
        _ = try await addition.value
        let peak = await feeds.peak
        XCTAssertEqual(peak, 4)
        let saved = try disk.loadSnapshot()
        XCTAssertEqual(saved.sources.filter { $0.lastFetched == date }.count, 9)
        XCTAssertEqual(saved.sources.first { $0.id == "bad" }?.failures, 1)
        XCTAssertNotNil(saved.sources.first { $0.id == "bad" }?.lastError)
        XCTAssertNil(saved.sources.first { $0.id == "bad" }?.lastFetched)
    }

    func testCancelledBatchAndRemovedInFlightSource() async throws {
        let feeds = ScriptedFeeds(held: true)
        let ids = (0..<6).map(String.init)
        let disk = try storage(ids.map(site))
        let date = now
        let store = try NewsStore(storage: disk, fetcher: feeds, now: { date })
        let batch = Task { await store.refreshAll() }
        defer { batch.cancel() }
        try await waitUntil { await feeds.requests.count == 4 }
        batch.cancel()
        await batch.value
        let count = await feeds.requests.count
        XCTAssertEqual(count, 4)
        XCTAssertTrue(store.snapshot.sources.allSatisfy { $0.failures == 0 && $0.lastFetched == nil })
        let manual = Task { await store.refresh(sourceID: "0") }
        defer { manual.cancel() }
        try await waitUntil { await feeds.requests.count == 5 }
        store.removeSource("0")
        await feeds.releaseAll()
        await manual.value
        XCTAssertFalse(try disk.loadSnapshot().sources.contains { $0.id == "0" })
        XCTAssertTrue(store.snapshot.stories.isEmpty)
    }

    func testRemovalWhileDiscoveryIsHeldWinsForDirectAndAlternateAddresses() async throws {
        for indirect in [false, true] {
            let disk = try storage()
            let feeds = ScriptedFeeds(held: true)
            let store = try NewsStore(storage: disk, fetcher: feeds)
            let starter = try XCTUnwrap(store.snapshot.sources.first)
            let input = indirect ? site("alternate").site : starter.feed
            await feeds.setFinalURL(starter.feed)
            let addition = Task { try await store.addSite(input) }
            defer { addition.cancel() }
            try await waitUntil { await feeds.requests.count == 1 }
            store.removeSource(starter.id)
            let removed = try disk.loadSnapshot()
            await feeds.releaseAll()
            do {
                _ = try await addition.value
                XCTFail("Discovery revived a removed source")
            } catch is CancellationError {}
            XCTAssertTrue(store.snapshot == removed, "Discovery changed the snapshot after removal")
            XCTAssertTrue(try disk.loadSnapshot() == removed, "Discovery persisted a removed source")
        }
    }

    func testOlderDiscoveryCannotOverwriteNewerRefreshAndViceVersa() async throws {
        for discoveryFirst in [true, false] {
            let source = site("one")
            let disk = try storage([source])
            let feeds = ScriptedFeeds(held: true)
            let store = try NewsStore(storage: disk, fetcher: feeds)
            let first = Task {
                if discoveryFirst { _ = try await store.addSite(source.feed) }
                else { await store.refresh(sourceID: source.id) }
            }
            defer { first.cancel() }
            try await waitUntil { await feeds.requests.count == 1 }
            await feeds.setRevision("newer")
            let second = Task {
                if discoveryFirst { await store.refresh(sourceID: source.id) }
                else { _ = try await store.addSite(source.feed) }
            }
            defer { second.cancel() }
            try await waitUntil { await feeds.requests.count == 2 }
            await feeds.releaseRequest(2)
            try await second.value
            let newer = try disk.loadSnapshot()
            XCTAssertEqual(newer.sources.first?.etag, "newer")
            XCTAssertEqual(newer.stories.first?.title, "Forest research discoveries newer")
            await feeds.releaseAll()
            try await first.value
            XCTAssertEqual(store.snapshot.sources.first, newer.sources.first)
            XCTAssertEqual(store.snapshot.stories, newer.stories)
            XCTAssertTrue(try disk.loadSnapshot() == newer, "The older result replaced the newer snapshot")
        }
    }

    func testDiscoveryContentAndLaterRefreshFailurePersistInEitherCompletionOrder() async throws {
        for refreshFinishesFirst in [false, true] {
            let disk = try storage()
            var seed = try NewsStore(storage: disk).snapshot
            seed.sources[0].failures = 2
            seed.sources[0].lastError = "Earlier refresh failed."
            try disk.saveSnapshot(seed)
            let feeds = ScriptedFeeds(held: true)
            let date = now
            let store = try NewsStore(storage: disk, fetcher: feeds, now: { date })
            let starter = try XCTUnwrap(store.snapshot.sources.first)
            let addition = Task { try await store.addSite(starter.feed) }
            defer { addition.cancel() }
            try await waitUntil { await feeds.requests.count == 1 }
            await feeds.setStatus(503)
            let refresh = Task { await store.refresh(sourceID: starter.id) }
            defer { refresh.cancel() }
            try await waitUntil { await feeds.requests.count == 2 }

            if refreshFinishesFirst {
                await feeds.releaseRequest(2)
                await refresh.value
            } else {
                await feeds.releaseRequest(1)
                _ = try await addition.value
            }
            await feeds.releaseAll()
            let added = try await addition.value
            await refresh.value

            let saved = try disk.loadSnapshot()
            XCTAssertEqual(saved, store.snapshot)
            let source = try XCTUnwrap(saved.sources.first { $0.id == starter.id })
            XCTAssertEqual(added.id, source.id)
            XCTAssertTrue(source.addedByUser)
            XCTAssertNil(source.topicID)
            XCTAssertEqual(source.failures, 1)
            XCTAssertEqual(source.lastError, "The site returned HTTP 503.")
            XCTAssertEqual(source.lastFetched, date)
            XCTAssertEqual(source.etag, "v1")
            XCTAssertEqual(saved.stories.map(\.sourceID), [starter.id])
            XCTAssertEqual(saved.stories.first?.title, "Forest research discoveries v1")
        }
    }

    func testRedirectedValidatorsAreConfinedToTheirResource() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RedirectURLProtocol.self]
        for origin in ["original.test", "target.test"] {
            RedirectURLProtocol.reset()
            let feed = URL(string: "https://\(origin)/feed")!
            let originalDate = "Sat, 21 Nov 2026 11:00:00 GMT"
            let source = NewsSource(id: "publisher", title: "Publisher", site: feed, feed: feed, addedByUser: true,
                                    etag: "original-tag", lastModified: originalDate)
            let disk = try storage([source])
            let client = NewsHTTPClient(configuration: config)
            let store = try NewsStore(storage: disk, fetcher: client)
            await store.refresh(sourceID: source.id)
            let relaunch = try NewsStore(storage: disk, fetcher: client)
            await relaunch.refresh(sourceID: source.id)
            let requests = RedirectURLProtocol.requests
            let target = URL(string: "https://target.test/rss")!
            XCTAssertEqual(requests.compactMap(\.url), [feed, target, feed, target])
            XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "If-None-Match"), "original-tag")
            XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "If-Modified-Since"), originalDate)
            for request in requests.dropFirst() {
                XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"), "ETag at \(request.url!)")
                XCTAssertNil(request.value(forHTTPHeaderField: "If-Modified-Since"), "Last-Modified at \(request.url!)")
            }
            XCTAssertEqual(relaunch.snapshot.sources.first?.id, source.id)
            XCTAssertNil(relaunch.snapshot.sources.first?.lastError)
            XCTAssertEqual(relaunch.snapshot.stories.count, 1)
        }
    }

    func testAddingExistingUnfollowedStarterImmediatelyIngestsUnderItsOwnID() async throws {
        let feeds = ScriptedFeeds()
        let disk = try storage()
        let date = now
        let store = try NewsStore(storage: disk, fetcher: feeds, now: { date })
        let starter = try XCTUnwrap(store.snapshot.sources.first)
        let added = try await store.addSite(starter.feed)
        XCTAssertEqual(added.id, starter.id)
        XCTAssertEqual(added.topicID, nil)
        XCTAssertEqual(added.etag, "v1")
        let story = try XCTUnwrap(store.snapshot.stories.first)
        XCTAssertEqual(story.sourceID, starter.id)
        XCTAssertEqual(story.id, NewsStory.makePersistedID(guid: "article", link: nil, title: story.title, sourceID: starter.id))
        XCTAssertEqual(added.lastFetched, date)
        let requests = await feeds.requests
        XCTAssertEqual(requests.count, 1)
        store.removeSource(starter.id)
        XCTAssertTrue(try disk.loadSnapshot().removedSourceIDs.contains(starter.id))
    }

    func testFollowStalenessAddAndRemoveAcrossRelaunch() async throws {
        let feeds = ScriptedFeeds()
        let disk = try storage()
        let date = now
        let store = try NewsStore(storage: disk, fetcher: feeds, now: { date })
        XCTAssertFalse(store.needsRefresh())
        let topic = try XCTUnwrap(store.snapshot.topics.first)
        store.follow(topicID: topic.id)
        XCTAssertTrue(store.needsRefresh())
        let id = try XCTUnwrap(topic.sourceIDs.first)
        store.removeSource(id)
        let added = try await store.addSite(site("added").site)
        XCTAssertEqual(store.snapshot.stories.first?.sourceID, added.id)
        let duplicate = try await store.addSite(site("added").site)
        XCTAssertEqual(added.id, duplicate.id)
        let relaunched = try NewsStore(storage: disk, fetcher: feeds, now: { date })
        XCTAssertEqual(relaunched.snapshot, store.snapshot)
        XCTAssertTrue(relaunched.snapshot.removedSourceIDs.contains(id))
        XCTAssertFalse(relaunched.snapshot.sources.contains { $0.id == id })

        let freshDisk = try storage([site("fresh")])
        let fresh = try NewsStore(storage: freshDisk, fetcher: feeds, now: { date })
        await fresh.refreshAll()
        XCTAssertFalse(fresh.needsRefresh(at: date.addingTimeInterval(899)))
        XCTAssertTrue(fresh.needsRefresh(at: date.addingTimeInterval(900)))
    }

    private func waitUntil(_ ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try await !ready() {
            if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class FeedURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.lastPathComponent
        let url = URL(string: path == "unsafe-final" ? "file:///private/feed" : "https://example.test/final")!
        let headers = path == "declared" ? ["Content-Length": "4194305"] : ["ETag": "new"]
        let response = HTTPURLResponse(url: url, statusCode: 203, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if path == "oversize" {
            let chunk = Data(repeating: 65, count: 64 * 1024)
            for _ in 0..<64 { client?.urlProtocol(self, didLoad: chunk) }
            client?.urlProtocol(self, didLoad: Data([65]))
        } else {
            let body = "\(request.timeoutInterval)|\(request.value(forHTTPHeaderField: "If-None-Match") ?? "")"
            client?.urlProtocol(self, didLoad: Data(body.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Drives the URLSession redirect callback and records each actual request on both origins.
private final class RedirectURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [URLRequest] = []
    static var requests: [URLRequest] { lock.withLock { recorded } }
    static func reset() { lock.withLock { recorded.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.recorded.append(request) }
        let url = request.url!
        if url.path == "/feed" {
            let target = URL(string: "https://target.test/rss")!
            let redirect = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.absoluteString])!
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: redirect)
        } else {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["ETag": "target-tag", "Last-Modified": "Sun, 22 Nov 2026 13:00:00 GMT"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("<rss><channel><item><title>Local research story</title></item></channel></rss>".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

private actor ScriptedFeeds: NewsFetching {
    private(set) var requests: [NewsFetchRequest] = []
    private(set) var peak = 0
    private var active = 0
    private var held: Bool
    private var released: Set<String> = []
    private var status = 200
    private var revision = "v1"
    private var finalURL: URL?
    private var releasedRequests: Set<Int> = []

    init(held: Bool = false) { self.held = held }

    func setRevision(_ revision: String) { self.revision = revision }
    func setFinalURL(_ finalURL: URL) { self.finalURL = finalURL }
    func releaseRequest(_ number: Int) { releasedRequests.insert(number) }
    func setStatus(_ status: Int) { self.status = status }
    func release(_ id: String) { released.insert(id) }
    func releaseAll() { held = false }

    func fetch(_ request: NewsFetchRequest) async throws -> NewsFetchResponse {
        try Task.checkCancellation()
        requests.append(request)
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        let id = request.url.lastPathComponent
        let number = requests.count
        let status = status
        let revision = revision
        let finalURL = finalURL ?? request.url
        while held && !released.contains(id) && !releasedRequests.contains(number) { try await Task.sleep(for: .milliseconds(5)) }
        if id == "bad" { throw URLError(.notConnectedToInternet) }
        if status == 304 { return .init(data: Data(), finalURL: request.url, statusCode: 304, headers: ["etag": "v2"]) }
        let rss = "<rss><channel><title>Daily</title><item><guid>article</guid><title>Forest research discoveries \(revision)</title></item></channel></rss>"
        return .init(data: Data(rss.utf8), finalURL: finalURL, statusCode: status,
                     headers: ["eTaG": revision, "Last-Modified": "Sun, 22 Nov 2026 13:00:00 GMT"])
    }
}
