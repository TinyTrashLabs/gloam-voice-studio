import Foundation
import NewsKit
import XCTest

final class NewsSearchTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let episodeID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private func snapshot() -> NewsSnapshot {
        let source = NewsSource(id: "science", title: "Médico News", site: URL(string: "https://medico.example")!,
                                feed: URL(string: "https://medico.example/feed")!, topicID: "health")
        return NewsSnapshot(topics: [.init(id: "health", name: "Saúde", sourceIDs: ["science"], followed: true)],
                            sources: [source], stories: [
                                .init(id: "story", sourceID: "science", title: "São Paulo clinics", excerpt: "Vaccines arrive", fetched: now),
                                .init(id: "deleted", sourceID: "science", title: "São Paulo", fetched: now),
                                .init(id: "link", sourceID: NewsSource.linksSourceID, title: "A pasted story", link: URL(string: "https://links.example/a"), fetched: now, siteName: "Link Outlet"),
                                .init(id: "unfollowed", sourceID: "other", title: "São Paulo", fetched: now)
                            ], states: ["deleted": .init(id: "deleted", deleted: true)])
    }

    private func episode() -> NewsSearch.EpisodeDoc {
        .init(id: episodeID, title: "São Paulo clinics", outlet: "Médico News", voices: ["Dot"],
              parts: ["Intro.", "A vacinação começa na próxima semana."], domain: "medico.example", topics: ["Saúde"])
    }

    func testEveryWordMatchesAcrossFoldedFieldsAndEmptyDoesNotMatch() {
        XCTAssertTrue(NewsSearch.matches(NewsSearch.terms("SAO medico"), ["São Paulo", "Médico"]))
        XCTAssertFalse(NewsSearch.matches(NewsSearch.terms("paulo lisboa"), ["São Paulo"]))
        XCTAssertFalse(NewsSearch.matches(NewsSearch.terms("  "), ["anything"]))
        XCTAssertTrue(NewsSearch.query("SAO medico", scope: .all, snapshot: snapshot(), episodes: [episode()]).episodes.count == 1)
    }

    func testStoriesMatchTitleOutletDomainTopicAndExcerptButHideDeletedAndUnfollowed() {
        for query in ["sao paulo", "MEDICO", "medico.example", "saude", "vaccines"] {
            XCTAssertEqual(NewsSearch.query(query, scope: .stories, snapshot: snapshot(), episodes: []).stories.map(\.id), ["story"], query)
        }
        XCTAssertEqual(NewsSearch.query("link outlet", scope: .stories, snapshot: snapshot(), episodes: []).stories.map(\.id), ["link"])
        XCTAssertEqual(NewsSearch.query("links.example", scope: .stories, snapshot: snapshot(), episodes: []).stories.map(\.id), ["link"])
    }

    func testSitesMatchNameDomainAndTopicAndGroupOutletSections() {
        var state = snapshot()
        state.sources.append(.init(id: "second", title: "Médico News", site: URL(string: "https://www.medico.example/section")!,
                                   feed: URL(string: "https://medico.example/second")!, addedByUser: true))
        for query in ["medico", "medico.example", "saude"] {
            let results = NewsSearch.query(query, scope: .sites, snapshot: state, episodes: [])
            XCTAssertEqual(results.sites.count, 1)
            XCTAssertEqual(results.sites.first?.id, "science")
            XCTAssertTrue(results.sites.first?.following == true)
            if query != "saude" { XCTAssertEqual(results.sites.first?.sections, ["science", "second"]) }
        }
    }

    func testHeardMatchesMetadataOrFirstWholeTranscriptPart() {
        for query in ["sao", "medico", "Dot", "medico.example", "saude"] {
            let hit = NewsSearch.query(query, scope: .heard, snapshot: snapshot(), episodes: [episode()]).episodes.first
            XCTAssertEqual(hit?.id, episodeID, query)
            XCTAssertNil(hit?.partIndex)
        }
        let hit = NewsSearch.query("vacinacao proxima", scope: .heard, snapshot: snapshot(), episodes: [episode()]).episodes.first
        XCTAssertEqual(hit?.partIndex, 1)
        XCTAssertEqual(hit?.line, "A vacinação começa na próxima semana.")
        XCTAssertTrue(NewsSearch.query("intro vacinacao", scope: .heard, snapshot: snapshot(), episodes: [episode()]).episodes.isEmpty)
    }

    func testScopesAndInjectedAllSectionLimit() {
        let state = snapshot()
        let all = NewsSearch.query("medico", scope: .all, snapshot: state, episodes: [episode()])
        XCTAssertEqual(all.stories.map(\.id), ["story"])
        XCTAssertEqual(all.sites.count, 1)
        XCTAssertEqual(all.episodes.count, 1)
        for scope in [NewsSearch.Scope.stories, .sites, .heard] {
            let result = NewsSearch.query("medico", scope: scope, snapshot: state, episodes: [episode()])
            XCTAssertEqual(result.stories.isEmpty, scope != .stories)
            XCTAssertEqual(result.sites.isEmpty, scope != .sites)
            XCTAssertEqual(result.episodes.isEmpty, scope != .heard)
        }
        var stateWithMore = state
        stateWithMore.stories += (0..<4).map { .init(id: "extra-\($0)", sourceID: "science", title: "Médico \($0)", fetched: now) }
        let limited = NewsSearch.query("medico", scope: .all, snapshot: stateWithMore, episodes: [], perSection: 2)
        XCTAssertEqual(limited.stories.count, 2)
        XCTAssertTrue(limited.moreStories)
        XCTAssertEqual(NewsSearch.query("medico", scope: .stories, snapshot: stateWithMore, episodes: []).stories.count, 5)
    }

    func testPunctuatedTextStillMatchesExactStoryAndEpisodeTitles() {
        for title in ["Election: results", "Who's ahead? A/B tests", "At home @ noon", "Election:results",
                      "@newsdesk", "Why https://example.com changed", "U.S./Canada trade talks",
                      "U.K./E.U. tariff vote", "/sports season preview", "news@example.com answers readers",
                      "example.com/news changes hands", "U.S./Canada"] {
            let story = NewsStory(id: "punctuated", sourceID: NewsSource.linksSourceID, title: title, fetched: now)
            let doc = NewsSearch.EpisodeDoc(id: episodeID, title: title)
            let result = NewsSearch.query(title, scope: .all, snapshot: NewsSnapshot(stories: [story]), episodes: [doc])
            XCTAssertEqual(NewsQuery.classify(title), .words(title))
            XCTAssertEqual(result.stories.map(\.id), ["punctuated"], title)
            XCTAssertEqual(result.episodes.map(\.id), [episodeID], title)
            XCTAssertNil(result.link)
            XCTAssertNil(result.lookup)
        }
    }

    func testLookupAppearsForUnknownSiteNamesButNotKnownSitesOrPageLinks() {
        XCTAssertNil(NewsSearch.query("medico", scope: .all, snapshot: snapshot(), episodes: []).lookup)
        XCTAssertEqual(NewsSearch.query("aeon", scope: .all, snapshot: snapshot(), episodes: []).lookup, "aeon.com")
        XCTAssertNotNil(NewsSearch.query("https://aeon.co/essay", scope: .all, snapshot: snapshot(), episodes: []).link)
        XCTAssertNil(NewsSearch.query("https://aeon.co/essay", scope: .all, snapshot: snapshot(), episodes: []).lookup)
        XCTAssertTrue(NewsSearch.query("  ", scope: .all, snapshot: snapshot(), episodes: []).isEmpty)
    }
}
