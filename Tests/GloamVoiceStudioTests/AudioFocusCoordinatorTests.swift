import XCTest
@testable import GloamVoiceStudio

@MainActor
final class AudioFocusCoordinatorTests: XCTestCase {
    private final class Client: AudioFocusClient {
        var interruptions = 0
        func loseAudioFocus() { interruptions += 1 }
    }

    func testReplacementAndStaleRelease() {
        let focus = AudioFocusCoordinator()
        let studio = Client()
        let news = Client()
        let studioToken = focus.acquire(client: studio)
        let newsToken = focus.acquire(client: news)
        XCTAssertEqual(studio.interruptions, 1)
        focus.release(token: studioToken)
        XCTAssertFalse(focus.isAvailable(to: studio))
        XCTAssertEqual(focus.acquire(client: news), newsToken)
        focus.release(token: newsToken)
        XCTAssertTrue(focus.isAvailable(to: studio))
        XCTAssertEqual(news.interruptions, 0)
    }

    func testCoordinatorDoesNotRetainClient() {
        let focus = AudioFocusCoordinator()
        var client: Client? = Client()
        weak var retained = client
        _ = focus.acquire(client: client!)
        client = nil
        XCTAssertNil(retained)
        XCTAssertTrue(focus.isAvailable(to: Client()))
    }
}
