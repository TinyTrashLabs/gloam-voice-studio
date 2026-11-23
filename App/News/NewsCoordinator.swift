import Foundation
import NewsKit
import Observation

enum NewsRoute: Hashable {
    case home, topics, more, making, heard, links, search
    case site(String), story(String)
}

enum NewsStoryContent: Equatable {
    case publisherOnly, savedLink, headline
    case feedText(String), preview(String)
}

enum NewsSheet: Identifiable, Hashable {
    case add(String), paste(String)
    var id: Self { self }
}

@MainActor @Observable
final class NewsCoordinator {
    let store: NewsStore
    let fixture: NewsFixture?
    private let clock: () -> Date
    private var selection: NewsRoute = .home
    var sheet: NewsSheet?
    var query = ""
    var scope: NewsSearch.Scope = .all
    var topicFilter: String?

    init(store: NewsStore, fixture: NewsFixture? = nil, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.fixture = fixture
        self.clock = now
    }

    var now: Date { clock() }
    var sidebarSites: [NewsSource] { store.followedSources }
    var links: [NewsStory] { stories(for: NewsSource.linksSourceID) }
    var followedTopics: [NewsTopic] { store.snapshot.topics.filter(\.followed) }

    private var home: NewsRoute {
        followedTopics.isEmpty && sidebarSites.isEmpty && links.isEmpty ? .topics : .home
    }

    var route: NewsRoute {
        switch selection {
        case .home: return home
        case .story(let id) where story(id) == nil: return home
        case .site(let id) where source(id) == nil: return home
        default: return selection
        }
    }

    private var history: [NewsRoute] = []
    var canGoBack: Bool { !history.isEmpty }
    func show(_ route: NewsRoute) {
        guard route != selection else { return }
        history.append(selection)
        selection = route
    }
    func goBack() { selection = history.popLast() ?? .home }

    func source(_ id: String) -> NewsSource? { store.snapshot.sources.first { $0.id == id } }
    func story(_ id: String) -> NewsStory? { store.snapshot.stories.first { $0.id == id } }

    func outlet(for story: NewsStory) -> String {
        story.siteName ?? source(story.sourceID)?.title ?? story.link?.host ?? "Unknown site"
    }

    func content(for story: NewsStory) -> NewsStoryContent {
        let site = source(story.sourceID)
        if site?.playerOnly == true { return .publisherOnly }
        if let url = story.link, case .openPlayerOnly = linkDecision(url.absoluteString) { return .publisherOnly }
        if site?.fullText == true, let text = story.fullText, !text.isEmpty { return .feedText(text) }
        if !story.excerpt.isEmpty { return .preview(story.excerpt) }
        return story.sourceID == NewsSource.linksSourceID ? .savedLink : .headline
    }

    func stories(for sourceID: String) -> [NewsStory] {
        StoryRules.newestFirst(store.snapshot.stories.filter { $0.sourceID == sourceID || $0.also.contains(sourceID) })
    }

    var latest: [NewsStory] {
        let filteredTopic = followedTopics.first { $0.id == topicFilter }
        let ids = Set(filteredTopic?.sourceIDs ?? (sidebarSites.map(\.id) + [NewsSource.linksSourceID]))
        return StoryRules.newestFirst(store.snapshot.stories.filter {
            ids.contains($0.sourceID) || !ids.isDisjoint(with: $0.also)
        })
    }

    var newCount: Int {
        let ids = Set(sidebarSites.map(\.id))
        return StoryRules.newStories(store.snapshot.stories.filter { ids.contains($0.sourceID) }, states: store.snapshot.states,
                                    lastBriefing: store.snapshot.lastBriefing, now: now).count
    }

    func setFollowed(_ followed: Bool, topicID: String) {
        store.setFollowed(followed, topicID: topicID)
        if !followed && topicFilter == topicID { topicFilter = nil }
    }

    var heardEpisodes: [NewsSearch.EpisodeDoc] {
        guard fixture == .heard else { return [] }
        return [.init(id: UUID(uuidString: "98C599E6-86D1-4DF0-AEF5-C875CF86AF4A")!,
                      title: "Space briefing", outlet: "NASA", topics: ["Space"])]
    }

    var results: NewsSearch.Results {
        NewsSearch.query(query, scope: scope, snapshot: store.snapshot, episodes: heardEpisodes)
    }

    func linkDecision(_ text: String) -> LinkIntakeDecision {
        let address: URL
        switch NewsQuery.classify(text) {
        case .site(let url), .page(let url): address = url
        default: return .reject
        }
        let publisher = store.snapshot.sources.first {
            $0.playerOnly && $0.site.host?.caseInsensitiveCompare(address.host ?? "") == .orderedSame
        }
        return LinkIntakeDecision.decide(text, source: publisher)
    }

    @discardableResult
    func saveLink(_ text: String) -> String? {
        guard case let .pasteStory(url, id) = linkDecision(text), store.saveLink(url, id: id) else { return nil }
        sheet = nil
        show(.story(id))
        return id
    }

    static func browserURL(_ url: URL?) -> URL? {
        guard let url, NewsStory.canonicalLink(url) != nil else { return nil }
        return url
    }
}

enum NewsFixture: String { case empty, home, offline, failed, making, heard }

struct NewsLaunchOptions {
    static let current = NewsLaunchOptions(arguments: ProcessInfo.processInfo.arguments)
    // An absolute preferences domain keeps the fixture plist in the temporary directory.
    @MainActor static let defaults = current.fixture == nil ? UserDefaults.standard
        : UserDefaults(suiteName: FileManager.default.temporaryDirectory
            .appending(path: "gloam-news-preferences-" + UUID().uuidString).path)!

    let section: StudioSection?
    let fixture: NewsFixture?
    let storyID: String?
    private let uiTest: Bool

    init(arguments: [String]) {
        func value(_ key: String) -> String? {
            guard let index = arguments.firstIndex(of: key), index + 1 < arguments.count,
                  !arguments[index + 1].hasPrefix("--") else { return nil }
            return arguments[index + 1]
        }
        uiTest = arguments.contains("--uitest")
        storyID = value("--news-story")
        // A story ID on its own also selects the deterministic Home dataset.
        fixture = value("--news-fixture").flatMap(NewsFixture.init(rawValue:))
            ?? (storyID != nil || arguments.contains("--news-fixture") ? .home : nil)
        section = fixture == nil ? value("--section").flatMap(StudioSection.init(rawValue:)) : .news
    }

    @MainActor func makeCoordinator(fixtureRoot: URL? = nil) throws -> NewsCoordinator {
        // An ordinary Studio UI test can also switch to News through the section picker.
        guard let fixture = fixture ?? (uiTest ? .empty : nil) else { return NewsCoordinator(store: try NewsStore()) }
        let storage = NewsStorage(root: fixtureRoot ?? FileManager.default.temporaryDirectory
            .appending(path: "gloam-news-" + UUID().uuidString))
        let date = Date(timeIntervalSince1970: 1_795_363_200)
        let storeFactory = { try NewsStore(storage: storage, fetcher: FixtureFeeds(fixture: fixture), now: { date }) }
        var snapshot = try storeFactory().snapshot
        if fixture != .empty {
            if let index = snapshot.topics.firstIndex(where: { $0.id == "space" }) { snapshot.topics[index].followed = true }
            for index in snapshot.sources.indices where snapshot.sources[index].topicID == "space" {
                snapshot.sources[index].lastFetched = date
                if fixture == .offline || (fixture == .failed && snapshot.sources[index].id == "noirlab") {
                    snapshot.sources[index].failures = 1
                    snapshot.sources[index].lastError = fixture == .offline ? NewsStore.offlineMessage : "The site returned HTTP 503."
                }
            }
            snapshot.stories = [
                .init(id: "moon", sourceID: "nasa", title: "Mapping the Moon’s south pole",
                      link: URL(string: "https://science.nasa.gov/moon/"), excerpt: "A new map reveals the shape of the lunar terrain.",
                      published: date.addingTimeInterval(-3600), fetched: date),
                .init(id: "stars", sourceID: "noirlab", title: "A closer look at newborn stars",
                      link: URL(string: "https://noirlab.edu/public/"), published: date.addingTimeInterval(-7200), fetched: date)
            ]
            try storage.saveSnapshot(snapshot)
        }
        let coordinator = NewsCoordinator(store: try storeFactory(), fixture: fixture, now: { date })
        if fixture == .making { coordinator.show(.making) }
        if fixture == .heard { coordinator.show(.heard) }
        if let storyID { coordinator.show(.story(storyID)) }
        return coordinator
    }
}

/// No URLSession is reachable through a fixture, including explicit retries and Add site.
private struct FixtureFeeds: NewsFetching {
    let fixture: NewsFixture
    func fetch(_ request: NewsFetchRequest) async throws -> NewsFetchResponse {
        if fixture == .offline { throw URLError(.notConnectedToInternet) }
        if fixture == .failed && request.url.host == "noirlab.edu" {
            return .init(data: Data(), finalURL: request.url, statusCode: 503)
        }
        let xml = "<rss version='2.0'><channel><title>Fixture feed</title></channel></rss>"
        return .init(data: Data(xml.utf8), finalURL: request.url)
    }
}
