import EngineKit
import Foundation

/// Where the MCP `export_voice` tool may write a pack. The path is caller
/// input (an agent, or before `RequestGuard` any web page), and the sandbox
/// still lets the app write its own container AND the shared app-group
/// container (`Models/`, `Voices/` — shared with Butler), so an unchecked
/// `pack.write(to:)` could replace model weights or another app's voice files
/// with a zip.
///
/// The least-breaking restriction that closes that, chosen over a single
/// exports folder (agents export to /tmp, ~/Downloads, a project dir):
/// 1. The file must be a `.gvoice` — appended when the path has no extension,
///    refused when it has another one.
/// 2. Never inside the app's own data or the shared group container (the
///    library, models, history, Lab), symlinks resolved.
/// 3. An existing file is not replaced unless the caller passes `overwrite: true`,
///    and a symbolic link at the destination is never written through.
enum ExportDestination {
    /// Roots an export may never land in.
    static func protectedRoots(library: URL) -> [URL] {
        var roots = [library, StoragePaths.appSupport]
        // Not `StoragePaths.shared`: that getter creates the directory and logs.
        if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: StoragePaths.appGroupID) {
            roots.append(group)
        }
        return roots
    }

    static func resolve(_ rawPath: String, protectedRoots: [URL], overwrite: Bool,
                        fileManager: FileManager = .default) throws -> URL {
        var path = (rawPath as NSString).expandingTildeInPath
        let ext = (path as NSString).pathExtension.lowercased()
        if ext.isEmpty {
            path += ".gvoice"
        } else if ext != "gvoice" {
            throw APIError(status: .badRequest,
                           detail: "'path' must be a .gvoice file (got .\(ext))")
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        // The parent with symlinks resolved (it must exist for the write anyway),
        // and the file itself in case it is an existing symlink.
        let candidates = [url.deletingLastPathComponent().resolvingSymlinksInPath()
                              .appendingPathComponent(url.lastPathComponent),
                          url.resolvingSymlinksInPath(), url]
        for root in protectedRoots {
            let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
            for candidate in candidates where isInside(candidate.path, rootPath) {
                throw APIError(status: .badRequest,
                               detail: "'path' is inside Gloam's own data; export somewhere else")
            }
        }
        // Never write through a link someone left at the destination.
        if (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw APIError(status: .badRequest, detail: "'path' is a symbolic link")
        }
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else {
                throw APIError(status: .badRequest, detail: "'path' is a directory")
            }
            guard overwrite else {
                throw APIError(status: .conflict,
                               detail: "'\(url.path)' already exists; pass overwrite: true to replace it")
            }
        }
        return url
    }

    static func isInside(_ path: String, _ root: String) -> Bool {
        let root = root.hasSuffix("/") ? String(root.dropLast()) : root
        return path == root || path.hasPrefix(root + "/")
    }
}
