import EngineKit
import Foundation
import NewsKit

struct NewsStorage: Sendable {
    let root: URL
    private static let lock = NSLock()
    private var files: FileManager { .default }

    init(root: URL = StoragePaths.news) {
        self.root = root
    }

    func loadSnapshot() throws -> NewsSnapshot {
        try Self.lock.withLock {
            try prepareRoot()
            return try readSnapshot()?.snapshot ?? NewsSnapshot()
        }
    }

    func saveSnapshot(_ snapshot: NewsSnapshot) throws {
        try Self.lock.withLock {
            try prepareRoot()
            let state = try child("state.json", in: root)
            let temporary = try child("state.json.tmp", in: root)
            let backup = try child("state.json.bak", in: root)
            let data = try JSONEncoder().encode(snapshot)
            _ = try NewsSnapshot.decodeMigrating(data)
            // Decode before replacing anything; an older app must leave future schemas intact.
            if let previous = try readSnapshot() {
                try previous.data.write(to: backup, options: .atomic)
            }
            try data.write(to: temporary, options: .atomic)
            try install(temporary, at: state)
        }
    }

    /// A valid primary wins. Otherwise recover a fully written pending revision,
    /// then the previous committed revision. Propagate I/O and future-schema errors.
    private func readSnapshot() throws -> (snapshot: NewsSnapshot, data: Data)? {
        let state = try child("state.json", in: root)
        var corruption: Error?
        for name in ["state.json", "state.json.tmp", "state.json.bak"] {
            let candidate = try child(name, in: root)
            guard try fileType(at: candidate) != nil else { continue }
            let data = try Data(contentsOf: candidate)
            let snapshot: NewsSnapshot
            do {
                snapshot = try NewsSnapshot.decodeMigrating(data)
            } catch NewsModelError.unsupportedSchema(let version) {
                throw NewsModelError.unsupportedSchema(version)
            } catch {
                corruption = corruption ?? error
                continue
            }
            if name != "state.json" { try data.write(to: state, options: .atomic) }
            return (snapshot, data)
        }
        if let corruption { throw corruption }
        return nil
    }

    private func install(_ temporary: URL, at destination: URL) throws {
        if try fileType(at: destination) != nil {
            _ = try files.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try files.moveItem(at: temporary, to: destination)
        }
    }

    func workingFile(named name: String) throws -> URL {
        try child(name, in: workingDirectory())
    }

    /// Call after queue recovery, supplying all filenames still owned by recoverable jobs.
    func sweepWorkingFiles(referenced: Set<String>) throws {
        let directory = try workingDirectory()
        for url in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            guard !referenced.contains(url.lastPathComponent) else { continue }
            let type = try fileType(at: url)
            if type == .typeRegular || type == .typeSymbolicLink { try files.removeItem(at: url) }
        }
    }

    private func workingDirectory() throws -> URL {
        try prepareRoot()
        let directory = try child("Working", in: root)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func prepareRoot() throws {
        guard root.isFileURL, try fileType(at: root) != .typeSymbolicLink else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        var directory = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }

    private func child(_ name: String, in directory: URL) throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let url = directory.appendingPathComponent(name)
        guard try fileType(at: url) != .typeSymbolicLink else { throw CocoaError(.fileReadInvalidFileName) }
        return url
    }

    private func fileType(at url: URL) throws -> FileAttributeType? {
        do { return try files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }
}
