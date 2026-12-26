import Foundation
import NewsKit
import Observation

struct HeardEpisode: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case story, briefing }

    var id: UUID
    var kind: Kind
    var title: String
    var createdAt: Date
    var sourceStoryIDs: [String]
    var chapters: [NewsEpisodeChapter]
    var sampleRate: Int
    var duration: TimeInterval
    var isIncomplete = false
    var containsAISummary = false
    var position: TimeInterval = 0
    var starred = false
    var playedAt: Date?
    var bytes: Int64 = 0
}

@MainActor @Observable
final class HeardStore {
    enum StorageError: LocalizedError, Equatable {
        case insufficientSpace
        case unsafeFile
        case duplicateEpisode
        case invalidIndex

        var errorDescription: String? {
            switch self {
            case .insufficientSpace: "News storage is full. Move an episode to Trash to make room."
            case .unsafeFile: "News could not access its audio file."
            case .duplicateEpisode: "This episode is already in Heard."
            case .invalidIndex: "The Heard library index could not be read."
            }
        }
    }

    private struct Index: Codable {
        var version = 1
        var episodes: [HeardEpisode]
    }

    private(set) var episodes: [HeardEpisode] = []
    let maxBytes: Int64
    private let directory: URL
    private let root: URL
    private let now: () -> Date
    private let trash: (URL) throws -> URL
    private var index: URL { directory.appendingPathComponent("index.json") }

    init(root: URL, now: @escaping () -> Date = Date.init, maxBytes: Int64 = 5_000_000_000,
         trash: ((URL) throws -> URL)? = nil) throws {
        self.root = root
        self.directory = root.appendingPathComponent("Heard", isDirectory: true)
        self.now = now
        self.maxBytes = max(0, maxBytes)
        self.trash = trash ?? { url in
            var trashed: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
            guard let trashed else { throw StorageError.unsafeFile }
            return trashed as URL
        }
        try Self.validate(root)
        try Self.validate(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var privateDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try privateDirectory.setResourceValues(values)
        try Self.validate(index, regular: true)
        if FileManager.default.fileExists(atPath: index.path) {
            let saved = try JSONDecoder().decode(Index.self, from: Data(contentsOf: index))
            guard saved.version == 1, Set(saved.episodes.map(\.id)).count == saved.episodes.count,
                  saved.episodes.allSatisfy({ $0.sampleRate > 0 && $0.duration.isFinite && $0.duration >= 0 && $0.bytes >= 0 })
            else { throw StorageError.invalidIndex }
            episodes = saved.episodes
        }
    }

    var storedBytes: Int64 {
        episodes.reduce(0) { total, item in
            total > Int64.max - item.bytes ? Int64.max : total + item.bytes
        }
    }

    func audioURL(for id: UUID) throws -> URL {
        try Self.validate(directory)
        let url = directory.appendingPathComponent(id.uuidString.lowercased()).appendingPathExtension("m4a")
        try Self.validate(url, regular: true)
        return url
    }

    func save(_ episode: HeardEpisode, audioAt source: URL, protecting: UUID? = nil) throws {
        guard !episodes.contains(where: { $0.id == episode.id }) else { throw StorageError.duplicateEpisode }
        guard episode.sampleRate > 0, episode.duration.isFinite, episode.duration > 0 else {
            throw StorageError.invalidIndex
        }
        try Self.validate(source, regular: true)
        let destination = try audioURL(for: episode.id)
        var item = episode
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        item.bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        try prune(pendingBytes: item.bytes, protecting: protecting)
        let files = FileManager.default
        let incoming = directory.appendingPathComponent(".incoming-\(UUID().uuidString)")
        defer { try? files.removeItem(at: incoming) }
        try files.copyItem(at: source, to: incoming)
        if files.fileExists(atPath: destination.path) {
            // A crash between audio installation and index commit can leave
            // this job's finalized file without a Heard entry.
            _ = try files.replaceItemAt(destination, withItemAt: incoming)
        } else {
            try files.moveItem(at: incoming, to: destination)
        }
        do { try commit([item] + episodes) }
        catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    func star(_ id: UUID, starred: Bool) throws {
        try update(id) { $0.starred = starred }
    }

    func setPosition(_ id: UUID, seconds: TimeInterval) throws {
        guard seconds.isFinite else { return }
        try update(id) { $0.position = min($0.duration, max(0, seconds)) }
    }

    func markPlayed(_ id: UUID) throws {
        try update(id) {
            $0.playedAt = now()
            $0.position = 0
        }
    }

    func delete(_ id: UUID) throws {
        guard episodes.contains(where: { $0.id == id }) else { return }
        let url = try audioURL(for: id)
        let trashed = FileManager.default.fileExists(atPath: url.path) ? try trash(url) : nil
        do { try commit(episodes.filter { $0.id != id }) }
        catch {
            if let trashed { try? FileManager.default.moveItem(at: trashed, to: url) }
            throw error
        }
    }

    func prepareToMake(estimatedBytes: Int64, protecting: UUID? = nil) throws {
        let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = values.volumeAvailableCapacityForImportantUsage, available < estimatedBytes {
            throw StorageError.insufficientSpace
        }
        try prune(pendingBytes: estimatedBytes, protecting: protecting)
    }

    func releaseWorkingAudio(_ url: URL, for id: UUID) throws {
        let working = root.appendingPathComponent("Working", isDirectory: true)
        let expected = working.appendingPathComponent("episode-" + id.uuidString, isDirectory: true)
        guard url.standardizedFileURL.path == expected.standardizedFileURL.path else { return }
        try Self.validate(root)
        try Self.validate(working)
        try Self.validate(expected)
        if FileManager.default.fileExists(atPath: expected.path) {
            try FileManager.default.removeItem(at: expected)
        }
    }

    func prune(pendingBytes: Int64 = 0, protecting: UUID? = nil) throws {
        let items = episodes.map {
            Retention.Item(id: $0.id.uuidString, createdAt: $0.createdAt, playedAt: $0.playedAt,
                           bytes: $0.bytes, starred: $0.starred || $0.id == protecting)
        }
        switch Retention.plan(items: items, now: now(), maxBytes: maxBytes, pendingBytes: pendingBytes) {
        case .insufficientSpace: throw StorageError.insufficientSpace
        case .remove(let ids):
            for id in ids.compactMap(UUID.init(uuidString:)) { try delete(id) }
        }
    }

    private func update(_ id: UUID, _ change: (inout HeardEpisode) -> Void) throws {
        guard let index = episodes.firstIndex(where: { $0.id == id }) else { return }
        var revised = episodes
        change(&revised[index])
        if revised != episodes { try commit(revised) }
    }

    private func commit(_ updated: [HeardEpisode]) throws {
        try Self.validate(directory)
        try Self.validate(index, regular: true)
        try JSONEncoder().encode(Index(episodes: updated)).write(to: index, options: .atomic)
        episodes = updated
    }

    private static func validate(_ url: URL, regular: Bool = false) throws {
        guard url.isFileURL else { throw StorageError.unsafeFile }
        let kind: FileAttributeType?
        do { kind = try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
        guard kind == (regular ? .typeRegular : .typeDirectory) else { throw StorageError.unsafeFile }
    }
}
