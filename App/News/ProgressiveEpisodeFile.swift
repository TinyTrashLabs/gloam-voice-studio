import AVFoundation
import Darwin
import Foundation

struct NewsEpisodeChapter: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    var outlet: String? = nil
    var voiceSlug: String? = nil
    var sourceID: String? = nil
    var startFrame: Int64 = 0
    var frameCount: Int64 = 0
    var contentLabel: String? = nil
}

struct CommittedEpisodeState: Codable, Equatable, Sendable {
    let sampleRate: Int
    fileprivate(set) var committedFrames: Int64 = 0
    fileprivate(set) var chapters: [NewsEpisodeChapter] = []

    var duration: TimeInterval { Double(committedFrames) / Double(sampleRate) }
    fileprivate var byteCount: UInt64 { UInt64(committedFrames) * 4 }
}

enum ProgressiveEpisodeError: LocalizedError {
    case invalidManifest
    case invalidSampleRate
    case truncatedAudio
    case emptyAudio
    case encoderUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidManifest: "This episode’s audio index is unreadable."
        case .invalidSampleRate: "This episode’s audio format is unsupported."
        case .truncatedAudio: "The episode audio is missing some committed frames."
        case .emptyAudio: "There is no episode audio to finish."
        case .encoderUnavailable: "The episode could not be encoded as AAC."
        }
    }
}

/// An immutable byte boundary for a single generation of the manifest.
/// An older reader continues to see exactly the same prefix while audio is appended.
struct ProgressiveAudioSnapshot: Sendable {
    let state: CommittedEpisodeState
    fileprivate let pcmURL: URL

    func read(fromFrame start: Int64, maxFrames: Int) throws -> [Float] {
        let offset = max(0, start)
        guard maxFrames > 0, offset < state.committedFrames else { return [] }
        let frames = Int(min(Int64(maxFrames), state.committedFrames - offset))
        let byteCount = frames * 4
        let file = try FileHandle(forReadingFrom: pcmURL)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(offset) * 4)
        guard let bytes = try file.read(upToCount: byteCount), bytes.count == byteCount else {
            throw ProgressiveEpisodeError.truncatedAudio
        }
        return bytes.withUnsafeBytes { buffer in
            (0..<frames).map { index in
                let bits = buffer.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
                return Float(bitPattern: UInt32(littleEndian: bits))
            }
        }
    }
}

struct ProgressiveEpisodeReader: Sendable {
    let directory: URL

    fileprivate var pcmURL: URL { directory.appendingPathComponent("audio.pcm") }
    fileprivate var manifestURL: URL { directory.appendingPathComponent("commit.json") }

    func snapshot() throws -> ProgressiveAudioSnapshot {
        let data = try Data(contentsOf: manifestURL)
        let state = try JSONDecoder().decode(CommittedEpisodeState.self, from: data)
        guard Self.validSampleRate(state.sampleRate), state.committedFrames >= 0,
              state.committedFrames <= Int64(Int.max / 4) else {
            throw ProgressiveEpisodeError.invalidManifest
        }
        var priorEnd: Int64 = 0
        for chapter in state.chapters {
            guard chapter.startFrame >= priorEnd, chapter.startFrame <= state.committedFrames,
                  chapter.frameCount > 0,
                  chapter.frameCount <= state.committedFrames - chapter.startFrame else {
                throw ProgressiveEpisodeError.invalidManifest
            }
            priorEnd = chapter.startFrame + chapter.frameCount
        }
        return ProgressiveAudioSnapshot(state: state, pcmURL: pcmURL)
    }

    fileprivate static func validSampleRate(_ value: Int) -> Bool {
        (8_000...96_000).contains(value)
    }
}

struct FinalizedEpisodeAudio: Sendable {
    let url: URL
    let duration: TimeInterval
    let sampleRate: Int

    func time(forFrame frame: Int64) -> TimeInterval {
        min(duration, Double(max(0, frame)) / Double(sampleRate))
    }
}

/// One writer owns an episode directory. Readers can run independently.
/// The PCM is append-only and the manifest is the only published frame boundary.
final class ProgressiveEpisodeWriter {
    private let reader: ProgressiveEpisodeReader

    init(directory: URL, sampleRate: Int = 24_000) throws {
        guard ProgressiveEpisodeReader.validSampleRate(sampleRate) else {
            throw ProgressiveEpisodeError.invalidSampleRate
        }
        reader = ProgressiveEpisodeReader(directory: directory)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        if fileManager.fileExists(atPath: reader.manifestURL.path) {
            let state = try reader.snapshot().state
            guard state.sampleRate == sampleRate else { throw ProgressiveEpisodeError.invalidSampleRate }
            let file = try FileHandle(forWritingTo: reader.pcmURL)
            defer { try? file.close() }
            try recoverTail(in: file, committedBytes: state.byteCount)
        } else {
            // Without a manifest, anything written before an interrupted first commit is uncommitted.
            try Data().write(to: reader.pcmURL, options: .atomic)
            try publish(CommittedEpisodeState(sampleRate: sampleRate))
        }
    }

    @discardableResult
    func append(samples: [Float], chapter: NewsEpisodeChapter? = nil) throws -> CommittedEpisodeState {
        var state = try reader.snapshot().state
        guard !samples.isEmpty else { return state }
        guard samples.count <= Int.max / 4 - Int(state.committedFrames) else {
            throw ProgressiveEpisodeError.invalidManifest
        }

        let file = try FileHandle(forWritingTo: reader.pcmURL)
        defer { try? file.close() }
        try recoverTail(in: file, committedBytes: state.byteCount)
        try file.seek(toOffset: state.byteCount)
        // All supported Mac architectures encode native Float32 little-endian.
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        try file.write(contentsOf: data)
        try file.synchronize()

        if var chapter {
            chapter.startFrame = state.committedFrames
            chapter.frameCount = Int64(samples.count)
            state.chapters.append(chapter)
        }
        state.committedFrames += Int64(samples.count)
        try publish(state)
        return state
    }

    func finalize(to destination: URL) throws -> FinalizedEpisodeAudio {
        let snapshot = try reader.snapshot()
        guard snapshot.state.committedFrames > 0 else { throw ProgressiveEpisodeError.emptyAudio }
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: temporary) }

        try transcode(snapshot, to: temporary)
        try synchronizeFile(at: temporary)
        let result = try AVAudioFile(forReading: temporary)
        let duration = Double(result.length) / result.fileFormat.sampleRate
        guard duration > 0, abs(duration - snapshot.state.duration) <= 0.05 else {
            throw ProgressiveEpisodeError.encoderUnavailable
        }
        try replace(temporary, destination)
        return FinalizedEpisodeAudio(url: destination, duration: duration, sampleRate: snapshot.state.sampleRate)
    }

    private func recoverTail(in file: FileHandle, committedBytes: UInt64) throws {
        let end = try file.seekToEnd()
        guard end >= committedBytes else { throw ProgressiveEpisodeError.truncatedAudio }
        if end > committedBytes {
            try file.truncate(atOffset: committedBytes)
            try file.synchronize()
        }
    }

    private func publish(_ state: CommittedEpisodeState) throws {
        let temporary = reader.directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try JSONEncoder().encode(state).write(to: temporary, options: .withoutOverwriting)
        try synchronizeFile(at: temporary)
        try replace(temporary, reader.manifestURL)
    }

    private func synchronizeFile(at url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.synchronize()
    }

    private func replace(_ source: URL, _ destination: URL) throws {
        guard Darwin.rename(source.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // The rename is the publication point. A directory sync is best effort on volumes
        // that do not support it, since readers can already observe the new entry.
        let folder = Darwin.open(destination.deletingLastPathComponent().path, O_RDONLY)
        if folder >= 0 {
            _ = Darwin.fsync(folder)
            _ = Darwin.close(folder)
        }
    }

    private func transcode(_ snapshot: ProgressiveAudioSnapshot, to url: URL) throws {
        let rate = Double(snapshot.state.sampleRate)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
              let channel = buffer.floatChannelData?[0] else {
            throw ProgressiveEpisodeError.encoderUnavailable
        }
        let output = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        var offset: Int64 = 0
        while offset < snapshot.state.committedFrames {
            try Task.checkCancellation()
            let samples = try snapshot.read(fromFrame: offset, maxFrames: Int(buffer.frameCapacity))
            samples.withUnsafeBufferPointer { block in
                if let baseAddress = block.baseAddress {
                    channel.update(from: baseAddress, count: block.count)
                }
            }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            try output.write(from: buffer)
            offset += Int64(samples.count)
        }
    }
}
