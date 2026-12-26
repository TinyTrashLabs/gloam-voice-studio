import AVFoundation
import XCTest
@testable import GloamVoiceStudio

final class ProgressiveEpisodeFileTests: XCTestCase {
    func testSnapshotsIgnoreUncommittedTailAndReopeningTruncatesIt() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try ProgressiveEpisodeWriter(directory: directory)
        _ = try writer.append(samples: [0.1, 0.2])

        let file = directory.appendingPathComponent("audio.pcm")
        let tail = try FileHandle(forWritingTo: file)
        try tail.seekToEnd()
        try tail.write(contentsOf: Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
        try tail.close()
        let reader = ProgressiveEpisodeReader(directory: directory)
        let prior = try reader.snapshot()
        XCTAssertEqual(try prior.read(fromFrame: 0, maxFrames: 20), [0.1, 0.2])

        let recovered = try ProgressiveEpisodeWriter(directory: directory)
        XCTAssertEqual(try Data(contentsOf: file).count, 8)
        _ = try recovered.append(samples: [0.3, 0.4])
        XCTAssertEqual(try prior.read(fromFrame: 0, maxFrames: 20), [0.1, 0.2])
        XCTAssertEqual(try reader.snapshot().read(fromFrame: 1, maxFrames: 20), [0.2, 0.3, 0.4])
    }

    func testConcurrentSnapshotsNeverReadPastCommittedFrames() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try ProgressiveEpisodeWriter(directory: directory)
        let output = Task.detached {
            let writer = try ProgressiveEpisodeWriter(directory: directory)
            for index in 0..<64 {
                _ = try writer.append(samples: Array(repeating: Float(index), count: 128))
            }
        }
        let reader = ProgressiveEpisodeReader(directory: directory)
        do {
            for _ in 0..<64 {
                let snapshot = try reader.snapshot()
                let frames = try snapshot.read(fromFrame: 0, maxFrames: 10_000)
                XCTAssertEqual(frames.count, Int(snapshot.state.committedFrames))
                XCTAssertEqual(frames.count % 128, 0)
                XCTAssertEqual(frames.last, frames.isEmpty ? nil : Float(frames.count / 128 - 1))
                await Task.yield()
            }
        } catch {
            _ = await output.result
            throw error
        }
        try await output.value
        XCTAssertEqual(try reader.snapshot().state.committedFrames, 8192)
    }

    func testFinalizationPreservesChapterSampleOffsetsAndPlaybackTime() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try ProgressiveEpisodeWriter(directory: directory)
        _ = try writer.append(samples: Array(repeating: 0, count: 12_000))
        let state = try writer.append(
            samples: (0..<18_000).map { Float(0.25 * sin(Double($0) * 2 * .pi * 440 / 24_000)) },
            chapter: NewsEpisodeChapter(id: "story", title: "Story", outlet: "Outlet")
        )
        XCTAssertEqual(state.chapters.first?.startFrame, 12_000)
        XCTAssertEqual(state.chapters.first?.frameCount, 18_000)
        let final = try writer.finalize(to: directory.appendingPathComponent("finished.m4a"))
        let decoded = try AVAudioFile(forReading: final.url)
        XCTAssertEqual(Double(decoded.length) / decoded.fileFormat.sampleRate, 1.25, accuracy: 0.05)
        XCTAssertEqual(final.duration, 1.25, accuracy: 0.05)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: decoded.processingFormat, frameCapacity: AVAudioFrameCount(decoded.length)
        ))
        try decoded.read(into: pcm)
        let channel = try XCTUnwrap(pcm.floatChannelData?[0])
        let onset = try XCTUnwrap((0..<Int(pcm.frameLength)).first { abs(channel[$0]) >= 0.05 })
        XCTAssertEqual(
            final.time(forFrame: 12_000), Double(onset) / decoded.processingFormat.sampleRate, accuracy: 0.05
        )
    }

    func testChimeHasFixedPeakDurationAndFadeEndpoints() {
        let chime = NewsAudioAssembler.chime(sampleRate: 24_000)
        XCTAssertEqual(chime.count, 14_400)
        XCTAssertEqual(chime[0], 0)
        XCTAssertEqual(chime[7_199], 0)
        XCTAssertEqual(chime[7_200], 0)
        XCTAssertEqual(chime[14_399], 0)
        XCTAssertEqual(chime.map(abs).max() ?? 0, 0.1, accuracy: 0.001)
        XCTAssertEqual(chime[300], 0, accuracy: 0.0001)
        XCTAssertEqual(chime[7_550], 0.1, accuracy: 0.0001)
    }

    func testResamplingKeepsDurationAndInterpolatesBetweenFrames() {
        XCTAssertEqual(NewsAudioAssembler.resample([0, 1], from: 12_000, to: 24_000), [0, 0.5, 1, 1])
        XCTAssertEqual(NewsAudioAssembler.silence(seconds: 0.4, sampleRate: 24_000).count, 9600)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
