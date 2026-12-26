import Foundation
import NewsKit
import XCTest

final class StoryRulesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func story(_ id: String, source: String = "a", title: String? = nil,
                       age: TimeInterval = 0, link: String? = nil) -> NewsStory {
        NewsStory(id: id, sourceID: source, title: title ?? id, link: link.flatMap(URL.init(string:)),
                  published: now.addingTimeInterval(-age), fetched: now)
    }

    func testMergePrunesSevenDayBoundaryAndCapsEachSourceAtTwoHundred() {
        let recent = (0..<201).map { story("a-\($0)", age: Double($0)) }
        let input = recent + [story("at-boundary", source: "b", age: 7 * 86400),
                              story("expired", source: "b", age: 7 * 86400 + 1),
                              story("undated", source: "b")]
        let result = StoryRules.merge(existing: NewsSnapshot(), incoming: input, now: now, limits: .standard)
        XCTAssertEqual(result.stories.filter { $0.sourceID == "a" }.count, 200)
        XCTAssertFalse(result.stories.contains { $0.id == "a-200" || $0.id == "expired" })
        XCTAssertTrue(result.stories.contains { $0.id == "at-boundary" })
    }

    func testInjectedLimitsAndFetchedFallback() {
        var old = story("old", age: 0)
        old.published = nil
        old.fetched = now.addingTimeInterval(-11)
        let result = StoryRules.merge(existing: NewsSnapshot(), incoming: [old, story("new")], now: now,
                                     limits: .init(keepFor: 10, maxStoriesPerSource: 1))
        XCTAssertEqual(result.stories.map(\.id), ["new"])
    }

    func testCanonicalLinkAndHalfSignificantWordOverlapMergeWithAllCredits() {
        let a = story("new", title: "Alpha wolves gather tonight", link: "https://EXAMPLE.com/a?utm_source=rss#x")
        var b = story("middle", source: "b", title: "Completely different headline", age: 1, link: "https://example.com/a")
        b.also = ["d", "a"]
        let c = story("old", source: "c", title: "Alpha wolves travel distant forests", age: 2)
        let result = StoryRules.merge(existing: NewsSnapshot(), incoming: [c, b, a], now: now, limits: .standard)
        XCTAssertEqual(result.stories.map(\.id), ["new"])
        XCTAssertEqual(result.stories.first?.also, ["b", "d", "c"])
        XCTAssertTrue(StoryRules.titlesSimilar("Alpha bravo", "Alpha charlie delta"))
        XCTAssertFalse(StoryRules.titlesSimilar("Alpha bravo charlie", "Alpha delta echoes"))
        XCTAssertFalse(StoryRules.titlesSimilar("A cat", "A dog"))
    }

    func testRefreshPreservesIDsFirstFetchStateAndEveryOtherSnapshotField() {
        let id = NewsStory.makePersistedID(guid: "guid", link: nil, title: "Before", sourceID: "a")
        var old = story(id, title: "Before", age: 100)
        old.fetched = now.addingTimeInterval(-300)
        old.imageURL = URL(string: "https://example.com/image")
        var incoming = story(id, title: "After")
        incoming.published = nil
        incoming.excerpt = "Updated text"
        let state = NewsStoryState(id: id, heard: true, passed: true, voice: "dot", language: "es")
        let snapshot = NewsSnapshot(topics: [.init(id: "space", name: "Space", followed: true)],
                                    stories: [old], states: [id: state, "tombstone": .init(id: "tombstone", deleted: true)],
                                    lastBriefing: now, starterVersion: 4, removedSourceIDs: ["removed"])
        let result = StoryRules.merge(existing: snapshot, incoming: [incoming], now: now, limits: .standard)
        var expected = snapshot
        old.title = "After"
        old.excerpt = "Updated text"
        expected.stories = [old]
        XCTAssertEqual(result, expected)
    }

    func testNewerSyndicatedCopyKeepsEstablishedIdentityAndListenerState() throws {
        let originalID = NewsStory.makePersistedID(guid: "original", link: nil, title: "Election results arrive", sourceID: "first")
        let syndicatedID = NewsStory.makePersistedID(guid: "copy", link: nil, title: "Election results arrive", sourceID: "second")
        XCTAssertNotEqual(originalID, syndicatedID)
        let original = story(originalID, source: "first", title: "Election results arrive", age: 100,
                             link: "https://example.com/election")
        let newerCopy = story(syndicatedID, source: "second", title: "Election results arrive", age: 1,
                             link: "https://example.com/election?utm_source=syndication")
        let state = NewsStoryState(id: originalID, heard: true, passed: true, heardAt: now,
                                   heardAs: "WHOLE STORY", voice: "dot", language: "es", radio: true,
                                   radioDuration: "4:20", radioEmbed: URL(string: "https://example.com/player"),
                                   radioChecked: true)
        let result = StoryRules.merge(existing: NewsSnapshot(stories: [original], states: [originalID: state]),
                                     incoming: [newerCopy], now: now, limits: .standard)
        XCTAssertEqual(result.stories.map(\.id), [originalID])
        XCTAssertEqual(result.stories.first?.also, ["second"])
        let visibleID = try XCTUnwrap(result.stories.first?.id)
        XCTAssertEqual(result.states[visibleID], state)
        XCTAssertTrue(StoryRules.newStories(result.stories, states: result.states, lastBriefing: nil, now: now).isEmpty)

        // Title-only syndication has the same identity guarantee when outlets use distinct URLs.
        var differentURL = newerCopy
        differentURL.link = URL(string: "https://second.example/copy")
        let titleResult = StoryRules.merge(existing: NewsSnapshot(stories: [original], states: [originalID: state]),
                                          incoming: [differentURL], now: now, limits: .standard)
        XCTAssertEqual(titleResult.stories.map(\.id), [originalID])
        XCTAssertEqual(titleResult.states[try XCTUnwrap(titleResult.stories.first?.id)], state)
    }

    func testDeletedStoriesStaySuppressedAcrossRefreshAndFreshnessFiltering() {
        let deleted = story("deleted", title: "Deleted story")
        let snapshot = NewsSnapshot(states: ["deleted": .init(id: "deleted", deleted: true)])
        let result = StoryRules.merge(existing: snapshot, incoming: [deleted], now: now, limits: .standard)
        XCTAssertTrue(result.stories.isEmpty)
        XCTAssertEqual(result.states, snapshot.states)
        XCTAssertTrue(StoryRules.newStories([deleted], states: snapshot.states, lastBriefing: nil, now: now).isEmpty)
    }

    func testLinksNeedNoSourceRecordDoNotExpireOrFoldIntoFeedStories() {
        let link = story("link", source: NewsSource.linksSourceID, title: "Same headline words", age: 20 * 86400,
                         link: "https://example.com/a")
        let feed = story("feed", title: "Same headline words", link: "https://example.com/a")
        let secondLink = story("second-link", source: NewsSource.linksSourceID, title: "Same headline words")
        let result = StoryRules.merge(existing: NewsSnapshot(stories: [link]), incoming: [feed, secondLink], now: now, limits: .standard)
        XCTAssertEqual(result.stories.map(\.id), ["feed", "second-link", "link"])
        XCTAssertTrue(result.sources.isEmpty)
    }

    func testOrderingUsesDateThenStableIDRegardlessOfInputOrder() {
        let input = [story("z"), story("a"), story("m", age: 1)]
        let first = StoryRules.merge(existing: NewsSnapshot(), incoming: input, now: now, limits: .standard)
        let second = StoryRules.merge(existing: NewsSnapshot(), incoming: input.reversed(), now: now, limits: .standard)
        XCTAssertEqual(first.stories.map(\.id), ["a", "z", "m"])
        XCTAssertEqual(first.stories, second.stories)
    }

    func testNewStoriesUsesStrictThirtySixHourAndBriefingBoundariesAndListenerState() {
        let input = [story("window", age: 36 * 3600), story("fresh", age: 1), story("mid", age: 10 * 3600),
                     story("heard", age: 2), story("passed", age: 3)]
        let states = ["heard": NewsStoryState(id: "heard", heard: true), "passed": NewsStoryState(id: "passed", passed: true)]
        XCTAssertEqual(StoryRules.newStories(input, states: states, lastBriefing: nil, now: now).map(\.id), ["fresh", "mid"])
        XCTAssertEqual(StoryRules.newStories(input, states: states, lastBriefing: now.addingTimeInterval(-10 * 3600), now: now).map(\.id), ["fresh"])
    }

    func testReadableTitleIgnoresOutletSuffixAndRejectsNonLatinHeadlines() {
        XCTAssertTrue(StoryRules.readableTitle("Webb spots a burst - Новости"))
        XCTAssertFalse(StoryRules.readableTitle("Новости дня сегодня - NASA"))
        XCTAssertFalse(StoryRules.readableTitle("1234 !!!"))
    }
}
