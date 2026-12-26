import Foundation
import NewsKit
import Observation

protocol NewsFeedDiscovering: Sendable {
    func discover(_ url: URL, sourceID: String, fetchedAt: Date) async throws -> (NewsFeed, NewsFetchResponse)
}

/// Keep the winning response for its validators and for a reparse if discovery finds an existing source ID.
private struct SiteDiscovery: NewsFeedDiscovering {
    let fetcher: any NewsFetching

    private actor Capture: NewsFetching {
        let upstream: any NewsFetching
        var lastResponse: NewsFetchResponse?

        init(_ upstream: any NewsFetching) { self.upstream = upstream }
        func fetch(_ request: NewsFetchRequest) async throws -> NewsFetchResponse {
            let response = try await upstream.fetch(request)
            lastResponse = response
            return response
        }
    }

    func discover(_ url: URL, sourceID: String, fetchedAt: Date) async throws -> (NewsFeed, NewsFetchResponse) {
        let capture = Capture(fetcher)
        let discovery = FeedDiscovery(fetcher: capture, limits: NewsHTTPClient.limits)
        let result = try await discovery.discover(url, sourceID: sourceID, fetchedAt: fetchedAt)
        guard let response = await capture.lastResponse else { throw FeedDiscoveryError.notFound }
        return (result.feed, response)
    }
}

@MainActor @Observable
final class NewsStore {
    private(set) var snapshot: NewsSnapshot
    private(set) var refreshingSourceIDs: Set<String> = []
    private(set) var storageError: String?

    let storage: NewsStorage
    private let fetcher: any NewsFetching
    private let discovery: any NewsFeedDiscovering
    private let now: @Sendable () -> Date
    private let starterIDs: Set<String>
    private let slots = RefreshSlots()
    // Request order is local to this store's lifetime. A clock can repeat or move backwards.
    @ObservationIgnored private var sequence: UInt64 = 0
    @ObservationIgnored private var lastSuccess: [String: UInt64] = [:]
    // Discovery learns the source ID from the response. Count newer failed refreshes per candidate source.
    @ObservationIgnored private var failuresAfterDiscoveryStart: [UInt64: [String: Int]] = [:]
    @ObservationIgnored private var lastRemoval: [URL: UInt64] = [:]

    private func nextSequence() -> UInt64 {
        sequence += 1
        return sequence
    }

    init(storage: NewsStorage = .init(), fetcher: any NewsFetching = NewsHTTPClient(),
         discovery: (any NewsFeedDiscovering)? = nil, now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.storage = storage
        self.fetcher = fetcher
        self.discovery = discovery ?? SiteDiscovery(fetcher: fetcher)
        self.now = now
        var saved = try storage.loadSnapshot()
        let catalog = try StarterPackCatalog.load()
        starterIDs = Set(catalog.topics.flatMap { $0.sources.map(\.id) })
        if (saved.starterVersion ?? 0) < catalog.version {
            Self.install(catalog, in: &saved)
            try storage.saveSnapshot(saved)
        }
        snapshot = saved
    }

    var followedSources: [NewsSource] {
        let followed = Set(snapshot.topics.filter(\.followed).flatMap(\.sourceIDs))
        return snapshot.sources.filter { !$0.isLinks && ($0.addedByUser || followed.contains($0.id)) }
    }

    func needsRefresh(at date: Date? = nil) -> Bool {
        let date = date ?? now()
        return followedSources.contains { source in
            guard let fetched = source.lastFetched else { return true }
            return date.timeIntervalSince(fetched) >= 15 * 60
        }
    }

    func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for source in followedSources {
                group.addTask { await self.refresh(sourceID: source.id) }
            }
        }
    }

    func refresh(sourceID: String) async {
        guard !Task.isCancelled, let source = snapshot.sources.first(where: { $0.id == sourceID }),
              !source.isLinks, refreshingSourceIDs.insert(sourceID).inserted else { return }
        defer { refreshingSourceIDs.remove(sourceID) }
        let order = nextSequence()
        guard await slots.acquire() else { return }
        defer { slots.release() }
        guard !Task.isCancelled, snapshot.sources.contains(where: { $0.id == sourceID }) else { return }
        let fetched = now()
        do {
            let (response, feed) = try await Self.read(source, with: fetcher, at: fetched)
            try Task.checkCancellation()
            // Start from the current snapshot: edits and other sources can settle during the fetch.
            guard order > lastSuccess[sourceID, default: 0],
                  let index = snapshot.sources.firstIndex(where: { $0.id == sourceID }) else { return }
            _ = try? persistSuccess(response, feed: feed, fetched: fetched, order: order, in: snapshot, at: index)
        } catch {
            // Only one refresh runs per source, but a newer discovery may have succeeded meanwhile.
            guard !Task.isCancelled, !(error is CancellationError), order > lastSuccess[sourceID, default: 0],
                  let index = snapshot.sources.firstIndex(where: { $0.id == sourceID }) else { return }
            var next = snapshot
            if next.sources[index].failures < Int.max { next.sources[index].failures += 1 }
            switch error {
            case FeedDiscoveryError.httpStatus(let code): next.sources[index].lastError = "The site returned HTTP \(code)."
            case let error as URLError where error.code == .notConnectedToInternet:
                next.sources[index].lastError = Self.offlineMessage
            case is FeedParseError: next.sources[index].lastError = "The site returned an unreadable feed."
            case FeedDiscoveryError.responseTooLarge: next.sources[index].lastError = "The feed exceeds the size limit."
            default: next.sources[index].lastError = "Couldn’t fetch this feed."
            }
            if save(next) {
                for discoveryOrder in failuresAfterDiscoveryStart.keys where discoveryOrder < order {
                    failuresAfterDiscoveryStart[discoveryOrder]?[sourceID, default: 0] += 1
                }
            }
        }
    }

    private nonisolated static func read(_ source: NewsSource, with fetcher: any NewsFetching, at date: Date)
        async throws -> (NewsFetchResponse, NewsFeed?) {
        let limits = NewsHTTPClient.limits
        var headers: [String: String] = [:]
        headers["If-None-Match"] = source.etag
        headers["If-Modified-Since"] = source.lastModified
        let response = try await fetcher.fetch(.init(url: source.feed, limits: limits, headers: headers))
        try Task.checkCancellation()
        guard FeedDiscoveryPolicy.upgraded(response.finalURL) != nil else { throw FeedDiscoveryError.invalidURL }
        guard response.data.count <= limits.maxResponseBytes else { throw FeedDiscoveryError.responseTooLarge }
        if response.statusCode == 304 { return (response, nil) }
        guard (200..<300).contains(response.statusCode) else { throw FeedDiscoveryError.httpStatus(response.statusCode) }
        let parser = NewsFeedParser(limits: limits, feedURL: response.finalURL)
        return (response, try parser.parse(data: response.data, sourceID: source.id, fetchedAt: date))
    }

    private func persistSuccess(_ response: NewsFetchResponse, feed: NewsFeed?, fetched: Date, order: UInt64,
                                in snapshot: NewsSnapshot, at index: Int) throws -> NewsSource {
        var next = StoryRules.merge(existing: snapshot, incoming: feed?.stories ?? [], now: fetched, limits: .standard)
        var source = next.sources[index]
        source.failures = failuresAfterDiscoveryStart[order]?[source.id] ?? 0
        if source.failures == 0 { source.lastError = nil }
        source.lastFetched = fetched
        // Conditional requests go to the stored feed URL. A redirect target's validators belong to that target.
        if response.finalURL == source.feed {
            source.etag = response.header("ETag") ?? (response.statusCode == 304 ? source.etag : nil)
            source.lastModified = response.header("Last-Modified") ?? (response.statusCode == 304 ? source.lastModified : nil)
        } else {
            source.etag = nil
            source.lastModified = nil
        }
        if let logo = feed?.logoURL {
            source.logoURL = logo
            source.logoFromFeed = true
        }
        if let summary = feed?.summary { source.summary = summary }
        next.sources[index] = source
        try persist(next)
        lastSuccess[source.id] = order
        return source
    }

    static let offlineMessage = "You’re offline. Showing saved stories."

    func follow(topicID: String) { setFollowed(true, topicID: topicID) }

    func setFollowed(_ followed: Bool, topicID: String) {
        guard let index = snapshot.topics.firstIndex(where: { $0.id == topicID }), snapshot.topics[index].followed != followed else { return }
        var next = snapshot
        next.topics[index].followed = followed
        save(next)
    }

    /// A pasted address is a bookmark until the listener requests article text.
    /// Keep the original fetch date and any richer content on repeated pastes.
    func saveLink(_ url: URL, id: String) -> Bool {
        var next = snapshot
        if !next.stories.contains(where: { $0.id == id }) {
            next.stories.append(.init(id: id, sourceID: NewsSource.linksSourceID,
                                      title: url.absoluteString, link: url, fetched: now(), siteName: url.host))
        }
        next.states[id]?.deleted = false
        return save(next)
    }

    @discardableResult
    func addSite(_ url: URL) async throws -> NewsSource {
        guard FeedDiscoveryPolicy.upgraded(url) != nil else { throw FeedDiscoveryError.invalidURL }
        let order = nextSequence()
        failuresAfterDiscoveryStart[order] = [:]
        defer { failuresAfterDiscoveryStart.removeValue(forKey: order) }
        guard await slots.acquire() else { throw CancellationError() }
        defer { slots.release() }
        try Task.checkCancellation()
        guard order > lastRemoval[url, default: 0] else { throw CancellationError() }
        let provisionalID = snapshot.sources.first(where: { $0.feed == url })?.id ?? UUID().uuidString
        let date = now()
        var (feed, response) = try await discovery.discover(url, sourceID: provisionalID, fetchedAt: date)
        try Task.checkCancellation()
        // An alternate page can identify its feed only after discovery. Check both addresses.
        guard order > lastRemoval[url, default: 0], order > lastRemoval[response.finalURL, default: 0] else {
            throw CancellationError()
        }
        var next = snapshot
        let index: Int
        if let existing = next.sources.firstIndex(where: { $0.feed == response.finalURL }) ??
            next.sources.firstIndex(where: { $0.id == provisionalID }) {
            index = existing
            let id = next.sources[index].id
            let promote = !followedSources.contains(where: { $0.id == id })
            if promote {
                next.sources[index].addedByUser = true
                next.sources[index].topicID = nil
                for i in next.topics.indices { next.topics[i].sourceIDs.removeAll { $0 == id } }
            }
            if order < lastSuccess[id, default: 0] {
                // The explicit follow still applies when a newer response already supplied content.
                if promote { try persist(next) }
                return next.sources[index]
            }
            if id != provisionalID {
                let parser = NewsFeedParser(limits: NewsHTTPClient.limits, feedURL: response.finalURL)
                feed = try parser.parse(data: response.data, sourceID: id, fetchedAt: date)
            }
        } else {
            index = next.sources.count
            let fullText = !feed.stories.isEmpty && feed.stories.filter { $0.fullText != nil }.count * 2 >= feed.stories.count
            next.sources.append(.init(id: provisionalID, title: feed.title ?? response.finalURL.host ?? "Site",
                                      site: feed.siteLink ?? url, feed: response.finalURL, fullText: fullText,
                                      summaries: true, addedByUser: true))
        }
        return try persistSuccess(response, feed: feed, fetched: date, order: order, in: next, at: index)
    }

    func removeSource(_ id: String) {
        guard let source = snapshot.sources.first(where: { $0.id == id }) else { return }
        var next = snapshot
        if (starterIDs.contains(id) || !source.addedByUser) && !next.removedSourceIDs.contains(id) { next.removedSourceIDs.append(id) }
        next.sources.removeAll { $0.id == id }
        for i in next.topics.indices { next.topics[i].sourceIDs.removeAll { $0 == id } }
        next.stories.removeAll { $0.sourceID == id }
        for i in next.stories.indices { next.stories[i].also.removeAll { $0 == id } }
        if save(next) {
            lastRemoval[source.feed] = nextSequence()
            lastSuccess.removeValue(forKey: id)
        }
    }

    func updateStoryState(id: String, _ update: (inout NewsStoryState) -> Void) {
        guard snapshot.states[id] != nil || snapshot.stories.contains(where: { $0.id == id }) else { return }
        var next = snapshot
        var state = next.states[id] ?? NewsStoryState(id: id)
        update(&state)
        next.states[id] = state
        if state.deleted { next.stories.removeAll { $0.id == id } }
        save(next)
    }

    func setTopicVoice(_ voice: String?, topicID: String) {
        var next = snapshot
        guard let index = next.topics.firstIndex(where: { $0.id == topicID }) else { return }
        next.topics[index].voiceSlug = voice
        save(next)
    }

    func recordBriefing(at date: Date) {
        var next = snapshot
        next.lastBriefing = date
        save(next)
    }

    private func persist(_ next: NewsSnapshot) throws {
        do {
            try storage.saveSnapshot(next)
            snapshot = next
            storageError = nil
        } catch {
            storageError = "Couldn’t save News changes."
            throw error
        }
    }

    @discardableResult
    private func save(_ next: NewsSnapshot) -> Bool { (try? persist(next)) != nil }

    private static func install(_ pack: StarterPack, in snapshot: inout NewsSnapshot) {
        let retired = Set(pack.retired ?? [])
        let removed = Set(snapshot.sources.filter { !$0.addedByUser && retired.contains($0.id) }.map(\.id))
        snapshot.sources.removeAll { removed.contains($0.id) }
        snapshot.stories.removeAll { removed.contains($0.sourceID) }
        for i in snapshot.topics.indices { snapshot.topics[i].sourceIDs.removeAll(where: removed.contains) }
        let blocked = Set(snapshot.removedSourceIDs).union(retired)
        for topic in pack.topics {
            if !snapshot.topics.contains(where: { $0.id == topic.id }) {
                snapshot.topics.append(.init(id: topic.id, name: topic.name))
            }
            guard let index = snapshot.topics.firstIndex(where: { $0.id == topic.id }) else { continue }
            for entry in topic.sources where !blocked.contains(entry.id) {
                if let existing = snapshot.sources.firstIndex(where: { $0.id == entry.id }) {
                    snapshot.sources[existing].fullText = entry.fullText
                    snapshot.sources[existing].summaries = entry.summaries
                    snapshot.sources[existing].terms = entry.terms
                    if snapshot.sources[existing].topicID != topic.id { continue }
                } else {
                    snapshot.sources.append(.init(id: entry.id, title: entry.title, site: entry.site, feed: entry.feed,
                                                  fullText: entry.fullText, summaries: entry.summaries, terms: entry.terms,
                                                  topicID: topic.id, playerOnly: entry.playerOnly))
                }
                if !snapshot.topics[index].sourceIDs.contains(entry.id) { snapshot.topics[index].sourceIDs.append(entry.id) }
            }
        }
        snapshot.starterVersion = pack.version
    }
}

private extension NewsFetchResponse {
    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// Shared by manual retries and bulk refreshes. A cancelled waiter relinquishes its place immediately.
@MainActor private final class RefreshSlots {
    private var available = 4
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if available > 0 {
            available -= 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor in
                guard let index = self.waiting.firstIndex(where: { $0.id == id }) else { return }
                self.waiting.remove(at: index).continuation.resume(returning: false)
            }
        }
    }

    func release() {
        if waiting.isEmpty { available += 1 }
        else { waiting.removeFirst().continuation.resume(returning: true) }
    }
}
