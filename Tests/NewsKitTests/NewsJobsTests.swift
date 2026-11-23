import Foundation
import NewsKit
import XCTest

final class NewsJobsTests: XCTestCase {
    private let request = NewsJob.Request.story(storyID: "s1", length: .twoMinutes, voiceID: "dot")
    private let id = UUID()
    private func queued() -> NewsJob {
        NewsJob(id: id, request: request, backendID: "speech-a")
    }

    func testPreparationPrecedesRenderingAndCompletionRequiresEverySegment() throws {
        let queued = queued()
        XCTAssertThrowsError(try queued.reducing(.render(completed: 0, total: 3)))
        let fetching = try queued.reducing(.fetch)
        let summarizing = try fetching.reducing(.summarize)
        let rendering = try summarizing.reducing(.render(completed: 0, total: 3))
        let progress = try rendering.reducing(.render(completed: 2, total: 3))
        XCTAssertEqual(progress.state, .rendering(completed: 2, total: 3))
        XCTAssertThrowsError(try progress.reducing(.finish))
        XCTAssertThrowsError(try progress.reducing(.render(completed: 1, total: 3)))
        XCTAssertThrowsError(try progress.reducing(.render(completed: 2, total: 4)))
        XCTAssertThrowsError(try progress.reducing(.render(completed: 4, total: 3)))
        XCTAssertThrowsError(try fetching.reducing(.render(completed: 0, total: 0)))
        XCTAssertThrowsError(try summarizing.reducing(.render(completed: -1, total: 3)))
        let ready = try progress.reducing(.render(completed: 3, total: 3)).reducing(.finish)
        XCTAssertEqual(ready.state, .ready)
        XCTAssertThrowsError(try ready.reducing(.cancel))
    }

    func testWholeStoryCanSkipSummarizationAndCancellationStopsProgress() throws {
        let job = NewsJob(id: id, request: .story(storyID: "s1", length: .whole, voiceID: "dot"), backendID: "a")
        let rendering = try job.reducing(.fetch).reducing(.render(completed: 0, total: 1))
        for active in [job, try job.reducing(.fetch), try job.reducing(.fetch).reducing(.summarize), rendering] {
            let cancelled = try active.reducing(.cancel)
            XCTAssertEqual(cancelled.state, .cancelled)
            XCTAssertThrowsError(try cancelled.reducing(.render(completed: 1, total: 1)))
            XCTAssertEqual(try cancelled.reducing(.recover(availableBackends: [])), cancelled)
            let failed = try active.reducing(.fail("No space"))
            XCTAssertEqual(failed.state, .failed("No space"))
            XCTAssertEqual(try failed.reducing(.retry(availableBackends: ["a"])).state, .queued)
        }
    }

    func testRelaunchRequeuesActiveJobsWithOriginalRequestBackendAndExplanation() throws {
        let fetching = try queued().reducing(.fetch)
        for active in [fetching, try fetching.reducing(.summarize), try fetching.reducing(.render(completed: 1, total: 3))] {
            let data = try JSONEncoder().encode(active)
            let decoded = try JSONDecoder().decode(NewsJob.self, from: data)
            XCTAssertEqual(decoded, active)
            let resumed = try decoded.reducing(.recover(availableBackends: ["speech-a", "speech-b"]))
            XCTAssertEqual(resumed.state, .queued)
            XCTAssertEqual(resumed.id, id)
            XCTAssertEqual(resumed.request, request)
            XCTAssertEqual(resumed.backendID, "speech-a")
            XCTAssertFalse(resumed.recoveryMessage?.isEmpty ?? true)
            XCTAssertEqual(try resumed.reducing(.recover(availableBackends: ["speech-a"])), resumed)
        }
    }

    func testMissingSavedBackendIsAVisibleFailureEvenWhenAnotherIsReady() throws {
        for job in [queued(), try queued().reducing(.fetch).reducing(.render(completed: 1, total: 2))] {
            let failed = try job.reducing(.recover(availableBackends: ["speech-b"]))
            guard case let .failed(message) = failed.state else { return XCTFail("Expected a visible failure") }
            XCTAssertTrue(message.contains("speech-a"))
            XCTAssertEqual(failed.backendID, "speech-a")
            XCTAssertEqual(try failed.reducing(.retry(availableBackends: ["speech-b"])).state, failed.state)
            XCTAssertEqual(try failed.reducing(.retry(availableBackends: ["speech-a"])).backendID, "speech-a")
        }
    }
}
