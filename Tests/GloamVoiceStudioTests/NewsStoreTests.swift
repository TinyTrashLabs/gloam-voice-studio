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

private actor ScriptedFeeds: NewsFetching {
    private(set) var requests: [NewsFetchRequest] = []
    private(set) var peak = 0
    private var active = 0
    private var held: Bool
    private var released: Set<String> = []
    private var status = 200

    init(held: Bool = false) { self.held = held }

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
        while held && !released.contains(id) { try await Task.sleep(for: .milliseconds(5)) }
        if id == "bad" { throw URLError(.notConnectedToInternet) }
        if status == 304 { return .init(data: Data(), finalURL: request.url, statusCode: 304, headers: ["etag": "v2"]) }
        let rss = "<rss><channel><title>Daily</title><item><guid>article</guid><title>Forest research discoveries</title></item></channel></rss>"
        return .init(data: Data(rss.utf8), finalURL: request.url,
                     headers: ["eTaG": "v1", "Last-Modified": "Sun, 22 Nov 2026 13:00:00 GMT"])
    }
}
