import Foundation
import XCTest
@testable import GloamVoiceStudio

@MainActor
final class HeardStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000)

    func testIndexRoundTripRecordsActualBytesAndPosition() throws {
        let root = try temporaryRoot()
        let store = try HeardStore(root: root)
        let episode = makeEpisode()
        try store.save(episode, audioAt: root.appendingPathComponent("fixture.m4a"))
        try store.setPosition(episode.id, seconds: 2)
        try store.star(episode.id, starred: true)
        let reloaded = try HeardStore(root: root)
        XCTAssertEqual(reloaded.episodes, store.episodes)
        XCTAssertEqual(reloaded.storedBytes, 12)
        XCTAssertEqual(reloaded.episodes.first?.position, 2)
        XCTAssertEqual(reloaded.episodes.first?.starred, true)
    }

    func testRetentionProtectsUnplayedAndStarredAndMovesPrunedAudioToTrash() throws {
        let root = try temporaryRoot()
        let source = root.appendingPathComponent("fixture.m4a")
        var trashed: [URL] = []
        let store = try HeardStore(root: root, now: { self.now }, maxBytes: 60, trash: { original in
            let recovery = root.appendingPathComponent("trash-" + original.lastPathComponent)
            try FileManager.default.moveItem(at: original, to: recovery)
            trashed.append(recovery)
            return recovery
        })
        let expired = makeEpisode(age: 15 * 86_400)
        let old = makeEpisode(age: 2 * 86_400)
        let unplayed = makeEpisode(age: 20 * 86_400)
        let starred = makeEpisode(age: 30 * 86_400)
        for item in [expired, old, unplayed, starred] { try store.save(item, audioAt: source) }
        try store.star(starred.id, starred: true)
        try store.markPlayed(starred.id)
        try store.markPlayed(expired.id)
        try store.markPlayed(old.id)
        XCTAssertThrowsError(try store.prepareToMake(estimatedBytes: 37)) {
            XCTAssertEqual($0 as? HeardStore.StorageError, .insufficientSpace)
        }
        XCTAssertTrue(trashed.isEmpty)
        try store.prepareToMake(estimatedBytes: 36)
        XCTAssertEqual(store.episodes.map(\.id), [starred.id, unplayed.id])
        XCTAssertEqual(trashed.count, 2)
        XCTAssertTrue(trashed.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try Data(repeating: 0, count: 12).write(to: root.appendingPathComponent("fixture.m4a"))
        return root
    }

    private func makeEpisode(age: TimeInterval = 0) -> HeardEpisode {
        HeardEpisode(id: UUID(), kind: .story, title: "Example", createdAt: now.addingTimeInterval(-age),
                     sourceStoryIDs: ["story"], chapters: [], sampleRate: 24_000, duration: 20)
    }
}
