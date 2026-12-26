import Foundation
import NewsKit
import XCTest

final class RetentionTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 42_000_000)
    private func item(_ id: String, daysOld: Double, playedDaysAgo: Double?, bytes: Int64 = 10,
                      starred: Bool = false) -> Retention.Item {
        .init(id: id, createdAt: now.addingTimeInterval(-daysOld * 86400),
              playedAt: playedDaysAgo.map { now.addingTimeInterval(-$0 * 86400) }, bytes: bytes, starred: starred)
    }

    func testFourteenDayExpiryProtectsUnplayedAndStarred() {
        let items = [item("at cutoff", daysOld: 14, playedDaysAgo: 1),
                     item("just fresh", daysOld: 13.999, playedDaysAgo: 1),
                     item("unplayed", daysOld: 30, playedDaysAgo: nil),
                     item("starred", daysOld: 30, playedDaysAgo: 9, starred: true)]
        XCTAssertEqual(Retention.plan(items: items, now: now), .remove(["at cutoff"]))
    }

    func testExpiredRemovedFirstThenOldestPlayedUntilPendingFits() {
        let items = [item("often replayed", daysOld: 10, playedDaysAgo: 1),
                     item("played long ago", daysOld: 8, playedDaysAgo: 7),
                     item("expired", daysOld: 14, playedDaysAgo: 0),
                     item("protected", daysOld: 30, playedDaysAgo: nil)]
        XCTAssertEqual(Retention.plan(items: items, now: now, maxBytes: 35, pendingBytes: 15),
                       .remove(["expired", "played long ago"]))
        XCTAssertEqual(Retention.plan(items: items, now: now, maxAge: 31 * 86400, maxBytes: 40), .remove([]))
    }

    func testInsufficientSpaceReportsRoomAfterAllEligiblePruning() {
        let items = [item("star", daysOld: 50, playedDaysAgo: 40, bytes: 25, starred: true),
                     item("unplayed", daysOld: 40, playedDaysAgo: nil, bytes: 20),
                     item("played", daysOld: 3, playedDaysAgo: 1)]
        XCTAssertEqual(Retention.plan(items: items, now: now, maxBytes: 60, pendingBytes: 16),
                       .insufficientSpace(required: 16, availableAfterPrune: 15))
    }

    func testDefaultQuotaIsFiveDecimalGigabytesAndByteMathCannotOverflow() {
        let kept = item("protected", daysOld: 20, playedDaysAgo: nil, bytes: 5_000_000_000)
        XCTAssertEqual(Retention.plan(items: [kept], now: now, pendingBytes: 1),
                       .insufficientSpace(required: 1, availableAfterPrune: 0))
        let enormous = item("a", daysOld: 1, playedDaysAgo: 1, bytes: .max)
        XCTAssertEqual(Retention.plan(items: [enormous, kept], now: now, maxBytes: .max, pendingBytes: 1), .remove(["a"]))
    }
}
