import Foundation
import NewsKit
import XCTest
@testable import GloamVoiceStudio

@MainActor
final class NewsCoordinatorTests: XCTestCase {
    private func temporaryRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func fixture(_ name: String, story: String? = nil, root: URL? = nil) throws -> NewsCoordinator {
        var args = ["studio", "--section", "news", "--news-fixture", name]
        if let story { args += ["--news-story", story] }
        return try NewsLaunchOptions(arguments: args).makeCoordinator(fixtureRoot: root ?? temporaryRoot())
    }

    func testFirstVisitFollowAndUnfollowChangeHomeAndSidebar() throws {
        let news = try fixture("empty")
        XCTAssertEqual(news.route, .topics)
        news.setFollowed(true, topicID: "space")
        news.show(.home)
        XCTAssertEqual(news.route, .home)
        XCTAssertTrue(news.sidebarSites.contains { $0.id == "nasa" })
        XCTAssertFalse(news.sidebarSites.contains { $0.id == "usgs-news" })
        news.setFollowed(false, topicID: "space")
        XCTAssertEqual(news.route, .topics)
        XCTAssertTrue(news.sidebarSites.isEmpty)
    }

    func testRoutesAndSelectionSurviveSourceRemoval() throws {
        let news = try fixture("home")
        XCTAssertEqual(news.route, .home)
        for route: NewsRoute in [.more, .site("nasa"), .story("moon"), .heard, .making, .home] {
            news.show(route)
            XCTAssertEqual(news.route, route)
        }
        news.show(.story("moon"))
        news.store.removeSource("noirlab")
        XCTAssertEqual(news.route, .story("moon"))
        news.store.removeSource("nasa")
        XCTAssertEqual(news.route, .home)
        news.show(.site("nasa"))
        XCTAssertEqual(news.route, .home)
    }

    func testSearchScopesAndCanonicalURLAction() throws {
        let news = try fixture("home")
        news.query = "space"
        news.scope = .stories
        XCTAssertTrue(news.results.stories.contains { $0.id == "moon" })
        XCTAssertTrue(news.results.sites.isEmpty)
        news.scope = .sites
        XCTAssertTrue(news.results.sites.contains { $0.id == "nasa" })
        XCTAssertTrue(news.results.stories.isEmpty)
        news.scope = .heard
        XCTAssertTrue(news.results.stories.isEmpty)
        XCTAssertTrue(news.results.sites.isEmpty)
        XCTAssertTrue(news.results.episodes.isEmpty)
        let heard = try fixture("heard")
        heard.scope = .heard
        heard.query = "space briefing"
        XCTAssertEqual(heard.results.episodes.count, 1)
        news.scope = .all
        XCTAssertFalse(news.results.stories.isEmpty)
        XCTAssertFalse(news.results.sites.isEmpty)
        news.query = "https://example.test/story?utm_source=feed#top"
        XCTAssertEqual(news.results.link?.absoluteString, "https://example.test/story")
        news.query = "example.test"
        XCTAssertEqual(news.results.lookup, "example.test")
    }

    func testPastedStoryIsDurableAttributedAndDoesNotFollowPublisher() throws {
        let root = temporaryRoot()
        let news = try fixture("empty", root: root)
        let url = URL(string: "https://example.test/story")!
        let id = try XCTUnwrap(news.saveLink(url.absoluteString + "#top"))
        XCTAssertEqual(news.route, .story(id))
        XCTAssertTrue(news.sidebarSites.isEmpty)
        XCTAssertEqual(news.saveLink(url.absoluteString), id)
        XCTAssertEqual(news.store.snapshot.stories.count, 1)
        let story = try XCTUnwrap(news.store.snapshot.stories.first)
        XCTAssertEqual(story.sourceID, NewsSource.linksSourceID)
        XCTAssertEqual(story.siteName, "example.test")
        XCTAssertEqual(story.link, url)
        XCTAssertEqual(try NewsStorage(root: root).loadSnapshot().stories, [story])
        XCTAssertNil(news.saveLink("https://www.npr.org/story"))
        news.show(.home)
        XCTAssertEqual(news.route, .home)
    }

    func testStoryPresentationHonorsFeedContentAndPlayerOnlyLinks() throws {
        let news = try fixture("home")
        var story = try XCTUnwrap(news.story("moon"))
        XCTAssertEqual(news.content(for: story), .preview("A new map reveals the shape of the lunar terrain."))
        story.fullText = "Publisher-provided text"
        XCTAssertEqual(news.content(for: story), .feedText("Publisher-provided text"))
        story.link = URL(string: "https://www.npr.org/local/report")
        XCTAssertEqual(news.content(for: story), .publisherOnly)
        let headline = try XCTUnwrap(news.story("stars"))
        XCTAssertEqual(news.content(for: headline), .headline)
    }

    func testBrowserOpeningRequiresAnHTTPAddress() {
        for address in ["file:///tmp/news", "javascript:alert(1)", "https://name:secret@site.test/story"] {
            XCTAssertNil(NewsCoordinator.browserURL(URL(string: address)))
        }
        for address in ["http://site.test/story#text", "https://site.test/story"] {
            XCTAssertEqual(NewsCoordinator.browserURL(URL(string: address))?.absoluteString, address)
        }
    }

    func testFixtureLaunchesUseSavedContentAndIsolatedRefresh() async throws {
        XCTAssertNil(NewsLaunchOptions(arguments: ["studio"]).section)
        XCTAssertEqual(NewsLaunchOptions(arguments: ["studio", "--section", "news"]).section, .news)
        XCTAssertEqual(try fixture("heard").route, .heard)
        XCTAssertEqual(try fixture("making").route, .making)
        XCTAssertEqual(try fixture("home", story: "moon").route, .story("moon"))
        let offline = try fixture("offline")
        await offline.store.refreshAll()
        XCTAssertTrue(offline.store.snapshot.stories.contains { $0.id == "moon" })
        XCTAssertTrue(offline.sidebarSites.allSatisfy { $0.failures > 0 })
        let failed = try fixture("failed")
        XCTAssertTrue(failed.sidebarSites.contains { $0.failures > 0 })
        XCTAssertTrue(failed.sidebarSites.contains { $0.failures == 0 })
    }
}
