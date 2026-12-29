import Foundation
import MediaPlayer
import XCTest
@testable import GloamVoiceStudio

@MainActor
final class NewsPlayerTests: XCTestCase {
    func testClockReadsLikeAPlayer() {
        XCTAssertEqual([0, 7.9, 225, 3729, -3, .infinity].map(NewsPlayer.clock),
                       ["0:00", "0:07", "3:45", "1:02:09", "0:00", "0:00"])
    }

    func testProgressiveChapterMathAndFinalHandoffPreserveTimeline() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let heard = try HeardStore(root: root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("Episode")
        let rate = 24_000
        let writer = try ProgressiveEpisodeWriter(directory: workspace, sampleRate: rate)
        _ = try writer.append(samples: Array(repeating: 0, count: rate * 5),
                              chapter: .init(id: "1", title: "First", outlet: "Outlet", voiceSlug: "Voice"))
        _ = try writer.append(samples: Array(repeating: 0, count: rate * 5),
                              chapter: .init(id: "2", title: "Second", outlet: "Outlet", voiceSlug: "Voice"))
        let committed = try ProgressiveEpisodeReader(directory: workspace).snapshot().state
        let episode = HeardEpisode(id: UUID(), kind: .briefing, title: "Test briefing", createdAt: .now,
                                   sourceStoryIDs: [], chapters: committed.chapters, sampleRate: committed.sampleRate,
                                   duration: committed.duration)
        let player = NewsPlayer(focus: AudioFocusCoordinator(), heard: heard, systemMedia: false)
        player.loadProgressive(episode, directory: workspace)
        player.nextChapter()
        XCTAssertEqual(player.position, 5)
        XCTAssertEqual(player.currentChapter?.id, "2")
        player.skip(15)
        XCTAssertEqual(player.position, 10)
        player.skip(-15)
        XCTAssertEqual(player.position, 0)
        player.setRate(10)
        XCTAssertEqual(player.rate, 2)
        player.setRate(0)
        XCTAssertEqual(player.rate, 0.75)

        let finalized = try writer.finalize(to: workspace.appendingPathComponent("test.m4a"))
        try heard.save(episode, audioAt: finalized.url)
        player.seek(6)
        XCTAssertEqual(player.position, 6, accuracy: 0.05)
        XCTAssertNil(player.error)
        XCTAssertEqual(player.nowPlayingInfo[MPMediaItemPropertyTitle] as? String, "Test briefing")
        XCTAssertEqual(player.nowPlayingInfo[MPMediaItemPropertyAlbumTitle] as? String, "Second")
        XCTAssertEqual(player.nowPlayingInfo[MPMediaItemPropertyArtist] as? String, "Outlet · Voice")
        player.unload()
    }
}
