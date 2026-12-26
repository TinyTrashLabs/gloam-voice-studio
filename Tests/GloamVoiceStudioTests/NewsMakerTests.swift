import EngineKit
import NewsKit
import StudioKit
import XCTest
@testable import GloamVoiceStudio

final class NewsMakerTests: XCTestCase {
    @MainActor
    func testDownloadedArticleUsesReadabilityWithoutRunningPublisherScript() async throws {
        let text = Array(repeating: "The observatory released new lunar photographs after the mission.", count: 32)
            .joined(separator: " ")
        let html = """
            <!doctype html><html><head><title>Lunar photographs</title></head><body>
            <nav>Navigation links</nav><article><h1>Lunar photographs</h1><p>\(text)</p></article>
            <script>document.body.innerText = "Script executed";</script></body></html>
            """
        let url = try XCTUnwrap(URL(string: "https://example.org/lunar"))
        let article = try await ReadabilityArticleReader().readDownloadedHTML(html, url: url)
        XCTAssertEqual(article.url, url)
        XCTAssertTrue(article.text.contains("The observatory released new lunar photographs"))
        XCTAssertFalse(article.text.contains("Script executed"))
    }

    @MainActor
    func testExplicitArticleIsPreparedBeforeSynthesisAndPublishedWithSavedBackend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let news = try NewsLaunchOptions(arguments: ["--news-fixture", "home"]).makeCoordinator(fixtureRoot: root)
        let library = try HeardStore(root: root, now: { news.now })
        let player = NewsPlayer(focus: AudioFocusCoordinator(), heard: library, systemMedia: false)
        var trace: [String] = []
        let readText = Array(repeating: "Rain filled the reservoir.", count: 65).joined(separator: " ")
        let maker = try NewsMaker(news: news, heard: library, player: player, text: .init(read: { url in
            trace.append("read")
            return Article(title: "Test", text: readText, url: url)
        }, summarize: { _, _ in XCTFail("Whole story must not be summarized"); return "" }),
        available: { _ in ["test-engine"] }, synthesize: { text, voice, backend, language in
            trace.append("speak")
            XCTAssertEqual(voice, "fixture-voice")
            XCTAssertEqual(backend, "test-engine")
            XCTAssertEqual(language, "auto")
            return SynthesisResult(samples: [Float](repeating: 0, count: 12_000), sampleRate: 24_000, wallSeconds: 0)
        })
        let job = NewsJob(id: UUID(), request: .story(storyID: "moon", length: .whole, voiceID: "fixture-voice"),
                          backendID: "test-engine")
        try maker.enqueue(job)
        XCTAssertEqual(maker.jobs.first?.state, .queued)
        for _ in 0..<200 where maker.jobs.first?.state != .ready {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(maker.jobs.first?.state, .ready)
        XCTAssertEqual(trace.first, "read")
        XCTAssertEqual(trace.dropFirst().first, "speak")
        XCTAssertEqual(library.episodes.first?.id, job.id)
        XCTAssertEqual(library.episodes.first?.chapters.map(\.id), ["moon"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: try library.audioURL(for: job.id).path))
    }

    @MainActor
    func testQueuedJobFailsOnRecoveryWhenSavedBackendDisappears() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let news = try NewsLaunchOptions(arguments: ["--news-fixture", "home"]).makeCoordinator(fixtureRoot: root)
        let library = try HeardStore(root: root)
        let player = NewsPlayer(focus: AudioFocusCoordinator(), heard: library, systemMedia: false)
        let job = NewsJob(id: UUID(), request: .story(storyID: "moon", length: .whole, voiceID: "dot"),
                          backendID: "missing-engine")
        try JSONEncoder().encode([job]).write(to: news.store.storage.workingFile(named: "queue.json"))
        let maker = try NewsMaker(news: news, heard: library, player: player, text: .init(read: { _ in
            XCTFail("Recovery must not read the article"); throw CancellationError()
        }, summarize: { _, _ in "" }), available: { _ in ["different-engine"] }, synthesize: { _, _, _, _ in
            XCTFail("Recovery must not render"); throw CancellationError()
        })
        try maker.recover()
        guard case .failed(let explanation) = maker.jobs.first?.state else { return XCTFail("Expected failure") }
        XCTAssertTrue(explanation.contains("missing-engine"))
        XCTAssertEqual(maker.jobs.first?.backendID, "missing-engine")
    }
}
