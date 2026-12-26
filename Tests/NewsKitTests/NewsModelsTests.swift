import Foundation
import NewsKit
import XCTest

final class NewsModelsTests: XCTestCase {
    func testVersionOneRoundTripsPublicModels() throws {
        let fixture = Data(
            #"""
            {
              "schemaVersion": 1,
              "topics": [
                {"id":"science","name":"Science","sourceIDs":["nasa"],"voiceSlug":"dot","followed":true}
              ],
              "sources": [
                {
                  "id":"nasa","title":"NASA","site":"https://www.nasa.gov",
                  "feed":"https://www.nasa.gov/feed/","fullText":true,"summaries":true,
                  "terms":"Credit NASA.","topicID":"science","lastFetched":2,
                  "etag":"W/\"news\"","lastModified":"Sun, 22 Nov 2026 00:00:00 GMT",
                  "logoURL":"https://www.nasa.gov/logo.png","logoFromFeed":true,"summary":"Latest updates"
                }
              ],
              "stories": [
                {
                  "id":"test-flight","sourceID":"nasa","title":"Test flight",
                  "link":"https://www.nasa.gov/story/","excerpt":"The launch is today.",
                  "fullText":"The launch is today. Here is how to watch.",
                  "published":1,"fetched":2,"also":["other"],"language":"en",
                  "imageURL":"https://www.nasa.gov/article.png","logoURL":"https://www.nasa.gov/logo.png",
                  "feedURL":"http://www.nasa.gov/feed/"
                }
              ],
              "states": {
                "test-flight": {
                  "id":"test-flight","heard":true,"passed":false,"heardAt":3,
                  "heardAs":"WHOLE STORY","deleted":true,"voice":"dot","language":"es",
                  "radioEmbed":"https://www.npr.org/player/embed/story/audio"
                }
              },
              "lastBriefing":4,
              "starterVersion":2,
              "removedSourceIDs":["retired"]
            }
            """#.utf8
        )

        let expected = NewsSnapshot(
            topics: [NewsTopic(id: "science", name: "Science", sourceIDs: ["nasa"], voiceSlug: "dot", followed: true)],
            sources: [
                NewsSource(
                    id: "nasa", title: "NASA", site: URL(string: "https://www.nasa.gov")!,
                    feed: URL(string: "https://www.nasa.gov/feed/")!, fullText: true,
                    summaries: true, terms: "Credit NASA.", topicID: "science",
                    lastFetched: Date(timeIntervalSinceReferenceDate: 2),
                    etag: "W/\"news\"", lastModified: "Sun, 22 Nov 2026 00:00:00 GMT",
                    logoURL: URL(string: "https://www.nasa.gov/logo.png")!, logoFromFeed: true,
                    summary: "Latest updates"
                ),
            ],
            stories: [
                NewsStory(
                    id: "test-flight", sourceID: "nasa", title: "Test flight",
                    link: URL(string: "https://www.nasa.gov/story/")!, excerpt: "The launch is today.",
                    fullText: "The launch is today. Here is how to watch.",
                    published: Date(timeIntervalSinceReferenceDate: 1),
                    fetched: Date(timeIntervalSinceReferenceDate: 2), also: ["other"],
                    imageURL: URL(string: "https://www.nasa.gov/article.png")!,
                    logoURL: URL(string: "https://www.nasa.gov/logo.png")!, language: "en",
                    feedURL: URL(string: "http://www.nasa.gov/feed/")!
                ),
            ],
            states: [
                "test-flight": NewsStoryState(
                    id: "test-flight", heard: true, heardAt: Date(timeIntervalSinceReferenceDate: 3),
                    heardAs: "WHOLE STORY", deleted: true, voice: "dot", language: "es",
                    radioEmbed: URL(string: "https://www.npr.org/player/embed/story/audio")!
                ),
            ],
            lastBriefing: Date(timeIntervalSinceReferenceDate: 4),
            starterVersion: 2,
            removedSourceIDs: ["retired"]
        )

        let decoded = try NewsSnapshot.decodeMigrating(fixture)
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(NewsSnapshot.currentSchema, 1)
        XCTAssertEqual(decoded, expected)
        XCTAssertEqual(
            try NewsSnapshot.decodeMigrating(JSONEncoder().encode(decoded)),
            expected
        )
    }

    func testMissingOptionalFieldsHaveExplicitDefaults() throws {
        let fixture = Data(
            #"""
            {
              "schemaVersion": 1,
              "topics": [{"id":"tech","name":"Technology","followed":null}],
              "sources": [{
                "id":"sample","title":"Sample","site":"https://example.com",
                "feed":"https://example.com/feed"
              }],
              "stories": [{"id":"saved-story","sourceID":"sample","title":"Headline","fetched":0}],
              "states": {"saved-story":{"id":"saved-story","deleted":null}}
            }
            """#.utf8
        )

        let snapshot = try NewsSnapshot.decodeMigrating(fixture)
        let topic = try XCTUnwrap(snapshot.topics.first)
        let source = try XCTUnwrap(snapshot.sources.first)
        let story = try XCTUnwrap(snapshot.stories.first)
        let state = try XCTUnwrap(snapshot.states[story.id])

        XCTAssertEqual(topic.id, "tech")
        XCTAssertEqual(topic.sourceIDs, [])
        XCTAssertFalse(topic.followed)
        XCTAssertNil(topic.voiceSlug)

        XCTAssertEqual(source.id, "sample")
        XCTAssertFalse(source.fullText)
        XCTAssertFalse(source.summaries)
        XCTAssertFalse(source.addedByUser)
        XCTAssertFalse(source.playerOnly)
        XCTAssertEqual(source.failures, 0)
        XCTAssertNil(source.lastFetched)
        XCTAssertNil(source.lastError)
        XCTAssertNil(source.etag)
        XCTAssertNil(source.lastModified)

        XCTAssertEqual(story.id, "saved-story")
        XCTAssertEqual(story.excerpt, "")
        XCTAssertEqual(story.also, [])
        XCTAssertNil(story.link)
        XCTAssertNil(story.published)
        XCTAssertNil(story.language)

        XCTAssertEqual(state.id, story.id)
        XCTAssertFalse(state.heard)
        XCTAssertFalse(state.passed)
        XCTAssertFalse(state.deleted)
        XCTAssertFalse(state.radio)
        XCTAssertFalse(state.radioChecked)
        XCTAssertNil(state.voice)
        XCTAssertNil(state.language)

        XCTAssertNil(snapshot.lastBriefing)
        XCTAssertNil(snapshot.starterVersion)
        XCTAssertEqual(snapshot.removedSourceIDs, [])
    }

    func testPartialSnapshotDefaultsToEmptyCollections() throws {
        let snapshot = try NewsSnapshot.decodeMigrating(Data(#"{"schemaVersion":1}"#.utf8))
        XCTAssertTrue(snapshot.topics.isEmpty)
        XCTAssertTrue(snapshot.sources.isEmpty)
        XCTAssertTrue(snapshot.stories.isEmpty)
        XCTAssertTrue(snapshot.states.isEmpty)
        XCTAssertEqual(snapshot.id, NewsSnapshot().id)
    }

    func testFutureSchemaIsRejectedBeforePayloadDecoding() {
        let data = Data(#"{"schemaVersion":2,"topics":"future layout"}"#.utf8)
        XCTAssertThrowsError(try NewsSnapshot.decodeMigrating(data)) { error in
            XCTAssertEqual(error as? NewsModelError, .unsupportedSchema(2))
        }
    }

    func testInvalidVersionOneFieldTypeIsNotSilentlyDefaulted() {
        let data = Data(#"{"schemaVersion":1,"states":[]}"#.utf8)
        XCTAssertThrowsError(try NewsSnapshot.decodeMigrating(data)) { error in
            guard case DecodingError.typeMismatch = error else {
                return XCTFail("Expected a type mismatch for an invalid states value, got \(error)")
            }
        }
    }

    func testSnapshotRejectsInvalidRequiredSourceURLs() throws {
        try assertInvalidURLs(
            in: [
                "id": "source", "title": "Source",
                "site": "https://example.com", "feed": "https://example.com/feed",
            ],
            fields: ["site", "feed"]
        ) { ["sources": [$0]] }
    }

    func testSnapshotRejectsInvalidOptionalURLs() throws {
        try assertInvalidURLs(
            in: [
                "id": "source", "title": "Source",
                "site": "https://example.com", "feed": "https://example.com/feed",
            ],
            fields: ["logoURL"]
        ) { ["sources": [$0]] }
        try assertInvalidURLs(
            in: ["id": "story", "sourceID": "source", "title": "Headline", "fetched": 0],
            fields: ["link", "imageURL", "logoURL", "feedURL"]
        ) { ["stories": [$0]] }
        try assertInvalidURLs(in: ["id": "story"], fields: ["radioEmbed"]) {
            ["states": ["story": $0]]
        }
    }

    func testSnapshotRoundTripsURLFieldsWithPropertyListCodable() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/feed"))
        let snapshot = NewsSnapshot(
            sources: [NewsSource(id: "source", title: "Source", site: url, feed: url)],
            stories: [NewsStory(id: "story", sourceID: "source", title: "Headline", link: url, fetched: .distantPast)]
        )
        let data = try PropertyListEncoder().encode(snapshot)
        XCTAssertEqual(try PropertyListDecoder().decode(NewsSnapshot.self, from: data), snapshot)
    }

    private func assertInvalidURLs(
        in record: [String: Any],
        fields: [String],
        snapshotFields: ([String: Any]) -> [String: Any]
    ) throws {
        let invalidAddresses = [
            "file:///private/story", "javascript:alert(1)", "https:///story", "/story",
            "https://user:secret@example.com/story", "https://@example.com/story",
            "https://%FF@example.com/story", "https://[::1/story",
        ]

        for field in fields {
            for address in invalidAddresses {
                var record = record
                record[field] = address
                var snapshot = snapshotFields(record)
                snapshot["schemaVersion"] = 1
                let data = try JSONSerialization.data(withJSONObject: snapshot)
                XCTAssertThrowsError(try NewsSnapshot.decodeMigrating(data), "\(field): \(address)") { error in
                    XCTAssertEqual(error as? NewsModelError, .invalidURL(field: field))
                }
            }
        }
    }

    func testCanonicalLinkDropsTrackingAndPreservesOtherQueryBytes() throws {
        let link = try XCTUnwrap(URL(string: "HTTPS://EXAMPLE.COM/Story?UTM_source=x&%75tm_medium=y&next=%2Fnews%3Fa%3D1&edition=2#top"))
        XCTAssertEqual(NewsStory.canonicalLink(link), "https://example.com/Story?next=%2Fnews%3Fa%3D1&edition=2")

        let trackingOnly = try XCTUnwrap(URL(string: "https://example.com/story?utm_source=rss#top"))
        XCTAssertEqual(NewsStory.canonicalLink(trackingOnly), "https://example.com/story")
    }

    func testCanonicalLinkRequiresAnHTTPAddressWithoutCredentials() throws {
        for address in ["/story", "file:///private/story", "https://user:pass@example.com/story"] {
            let link = try XCTUnwrap(URL(string: address))
            XCTAssertNil(NewsStory.canonicalLink(link), address)
        }
    }

    func testStoryIDUsesGUIDBeforeCanonicalURL() throws {
        let link = try XCTUnwrap(URL(string: "https://EXAMPLE.COM/story?utm_source=rss#top"))
        XCTAssertEqual(
            NewsStory.makeID(guid: "feed-guid", link: link, title: "Headline", sourceID: "source"),
            "feed-guid"
        )
        XCTAssertEqual(
            NewsStory.makeID(guid: "", link: link, title: "Headline", sourceID: "source"),
            "https://example.com/story"
        )
    }

    func testStoryIDFallbackIsStableAndUsesBothInputs() {
        let id = NewsStory.makeID(guid: nil, link: nil, title: "Headline", sourceID: "source")
        XCTAssertEqual(id, "5f384e8f5d305fb0")
        XCTAssertNotEqual(id, NewsStory.makeID(guid: nil, link: nil, title: "Other headline", sourceID: "source"))
        XCTAssertNotEqual(id, NewsStory.makeID(guid: nil, link: nil, title: "Headline", sourceID: "other"))
    }

    func testStoryIDFallbackMatchesPinnedSHA1Vectors() {
        // These inputs cover Unicode and padding on both sides of a SHA-1 block boundary.
        let cases: [(title: String, sourceID: String, expected: String)] = [
            ("", "", "3eb416223e9e69e6"),
            ("Español — 東京", "Météo", "dbc03b5acf6bc055"),
            (String(repeating: "x", count: 54), "", "38750d43496c8c78"),
            (String(repeating: "x", count: 55), "", "2b6f7b870c76aecc"),
            (String(repeating: "x", count: 62), "", "98207ba69a56e373"),
            (String(repeating: "x", count: 63), "", "47e5db0e5cae09ee"),
            (String(repeating: "x", count: 130), "source", "baba6d61a6e2d7ce"),
        ]

        for (title, sourceID, expected) in cases {
            XCTAssertEqual(NewsStory.makeID(guid: nil, link: nil, title: title, sourceID: sourceID), expected)
        }
    }

    func testPersistedFeedIDsScopeTheSameGUIDToDistinctSources() {
        let first = NewsStory.makePersistedID(guid: "shared-guid", link: nil, title: "Headline", sourceID: "first")
        let second = NewsStory.makePersistedID(guid: "shared-guid", link: nil, title: "Headline", sourceID: "second")
        XCTAssertNotEqual(first, second)
    }

    func testPersistedFeedIDIncludesTheExactLegacyFallback() {
        XCTAssertEqual(
            NewsStory.makePersistedID(guid: nil, link: nil, title: "Headline", sourceID: "source"),
            "v1:6:c291cmNl:fallback:16:NWYzODRlOGY1ZDMwNWZiMA=="
        )
    }

    func testPersistedFeedIDsDistinguishSeparatorsInSourceAndToken() {
        let first = NewsStory.makePersistedID(guid: "c", link: nil, title: "Headline", sourceID: "a#b")
        let second = NewsStory.makePersistedID(guid: "b#c", link: nil, title: "Headline", sourceID: "a")
        XCTAssertNotEqual(first, second)
    }

    func testPersistedFeedIDsDistinguishGUIDFromTheSameCanonicalURLToken() throws {
        let guid = "https://example.com/story"
        let link = try XCTUnwrap(URL(string: "https://example.com/story?utm_source=sample#top"))
        let guidID = NewsStory.makePersistedID(guid: guid, link: nil, title: "Headline", sourceID: "source")
        let urlID = NewsStory.makePersistedID(guid: nil, link: link, title: "Headline", sourceID: "source")

        XCTAssertNotEqual(guidID, urlID)
        XCTAssertEqual(urlID, "v1:6:c291cmNl:url:25:aHR0cHM6Ly9leGFtcGxlLmNvbS9zdG9yeQ==")
    }

    func testPersistedFeedIDLengthsCountUTF8Bytes() {
        XCTAssertEqual(
            NewsStory.makePersistedID(guid: "β:🎙", link: nil, title: "Headline", sourceID: "é#"),
            "v1:3:w6kj:guid:7:zrI68J+OmQ=="
        )
    }

    func testPersistedFeedIDsPreserveDifferentUTF8WithTheSameUnicodeNormalization() {
        let first = "a\u{0301}\u{0323}"
        let second = "a\u{0323}\u{0301}"
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(
            NewsStory.makePersistedID(guid: first, link: nil, title: "Headline", sourceID: "source"),
            NewsStory.makePersistedID(guid: second, link: nil, title: "Headline", sourceID: "source")
        )
    }

    func testPlayerOnlySourcePolicySurvivesSourceCreationAndCoding() throws {
        let npr = try XCTUnwrap(URL(string: "https://feeds.npr.org/news"))
        let site = try XCTUnwrap(URL(string: "https://example.com"))
        let source = NewsSource(id: "npr", title: "NPR", site: site, feed: npr)
        let links = NewsSource(id: NewsSource.linksSourceID, title: "Your links", site: npr, feed: npr)
        let licensed = NewsSource(id: "player", title: "Player", site: site, feed: site, playerOnly: true)

        XCTAssertTrue(source.playerOnly)
        XCTAssertTrue(links.isLinks)
        XCTAssertFalse(links.playerOnly)
        XCTAssertTrue(try JSONDecoder().decode(NewsSource.self, from: JSONEncoder().encode(licensed)).playerOnly)
    }
}
