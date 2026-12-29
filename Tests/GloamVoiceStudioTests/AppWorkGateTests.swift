import XCTest
@testable import GloamVoiceStudio

final class AppWorkGateTests: XCTestCase {
    private actor Events {
        private(set) var values: [String] = []
        func append(_ value: String) { values.append(value) }
    }

    private enum Expected: Error { case failure }

    private func eventually(
        timeoutNanoseconds: UInt64 = 1_000_000_000,
        _ condition: @escaping @Sendable () async -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .nanoseconds(Int64(timeoutNanoseconds))
        while !(await condition()) {
            if clock.now >= deadline { XCTFail("condition timed out"); return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testWaitersAcquireInFIFOOrderAndExposeCurrentWork() async throws {
        let gate = AppWorkGate()
        let events = Events()
        let first = Task {
            try await gate.withPermit(owner: .studio, operation: "first") {
                await events.append("first-start")
                try await Task.sleep(for: .milliseconds(100))
                await events.append("first-end")
            }
        }
        try await eventually { await gate.snapshot().current?.operation == "first" }
        let second = Task {
            try await gate.withPermit(owner: .chat, operation: "second") {
                await events.append("second")
            }
        }
        try await eventually { await gate.snapshot().queued.count == 1 }
        let third = Task {
            try await gate.withPermit(owner: .news, operation: "third") {
                await events.append("third")
            }
        }
        try await eventually { await gate.snapshot().queued.count == 2 }
        let waiting = await gate.snapshot()
        XCTAssertEqual(waiting.current, WorkSnapshot(owner: .studio, operation: "first"))
        XCTAssertEqual(waiting.queued.map(\.operation), ["second", "third"])
        try await first.value
        try await second.value
        try await third.value
        let values = await events.values
        XCTAssertEqual(values, ["first-start", "first-end", "second", "third"])
        let finished = await gate.snapshot()
        XCTAssertEqual(finished, WorkGateSnapshot(current: nil, queued: []))
    }

    func testCancelledWaiterIsRemovedWithoutRunning() async throws {
        let gate = AppWorkGate()
        let blocker = Task {
            try await gate.withPermit(owner: .studio, operation: "block") {
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        try await eventually { await gate.snapshot().current?.operation == "block" }
        let ran = Events()
        let waiter = Task {
            try await gate.withPermit(owner: .chat, operation: "cancelled") {
                await ran.append("ran")
            }
        }
        try await eventually { await gate.snapshot().queued.count == 1 }
        waiter.cancel()
        do { try await waiter.value; XCTFail("cancelled waiter succeeded") }
        catch is CancellationError {}
        try await eventually { await gate.snapshot().queued.isEmpty }
        try await blocker.value
        let cancelledValues = await ran.values
        XCTAssertEqual(cancelledValues, [])
    }

    func testThrowAndCancellationReleasePermit() async throws {
        let gate = AppWorkGate()
        do {
            try await gate.withPermit(owner: .article, operation: "throws") {
                throw Expected.failure
            }
            XCTFail("throwing operation succeeded")
        } catch Expected.failure {}
        let afterThrow = try await gate.withPermit(owner: .studio, operation: "after-throw") { 17 }
        XCTAssertEqual(afterThrow, 17)

        let cancelled = Task {
            try await gate.withPermit(owner: .dialogue, operation: "cancel") {
                try await Task.sleep(for: .seconds(10))
            }
        }
        try await eventually { await gate.snapshot().current?.operation == "cancel" }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("cancelled operation succeeded") }
        catch is CancellationError {}
        let afterCancel = try await gate.withPermit(owner: .studio, operation: "after-cancel") { 23 }
        XCTAssertEqual(afterCancel, 23)
    }

    func testNestedAcquisitionFailsFast() async throws {
        let gate = AppWorkGate()
        do {
            try await gate.withPermit(owner: .studio, operation: "outer") {
                try await gate.withPermit(owner: .studio, operation: "inner") { () }
            }
            XCTFail("nested acquisition succeeded")
        } catch let error as AppWorkGateError {
            XCTAssertEqual(error, .reentrant)
        }
        let finished = await gate.snapshot()
        XCTAssertNil(finished.current)
    }
}
