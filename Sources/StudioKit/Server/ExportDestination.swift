import EngineKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif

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
///    library, models, history, Lab): canonical paths (realpath on every
///    existing ancestor) compared by component; `.`/`..` (also percent-encoded),
///    NUL, relative paths and non-leading `~` are refused outright.
/// 3. An existing file is not replaced unless the caller passes `overwrite: true`,
///    and a symbolic link at the destination is never written through (checked
///    again at write time, and the file is opened `O_NOFOLLOW`).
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
        func refuse(_ detail: String) -> APIError { APIError(status: .badRequest, detail: detail) }
        guard !rawPath.contains("\0") else { throw refuse("'path' contains a NUL byte") }
        // `~/…` is expanded (agents pass it); any other `~` (`~user`, `a/~/b`) is refused.
        var path = rawPath
        if path == "~" || path.hasPrefix("~/") {
            path = (path as NSString).expandingTildeInPath
        }
        guard !path.contains("~") else { throw refuse("'path' may only use ~ as a leading ~/") }
        guard path.hasPrefix("/") else { throw refuse("'path' must be absolute") }
        // `..`/`.` segments are refused outright, also percent-encoded (`%2e%2e`),
        // rather than normalised away.
        let decoded = path.removingPercentEncoding ?? path
        for component in [path, decoded].flatMap({ $0.split(separator: "/") })
        where component == ".." || component == "." {
            throw refuse("'path' may not contain '.' or '..' segments")
        }
        guard !path.hasSuffix("/") else { throw refuse("'path' must name a file, not a directory") }

        let ext = (path as NSString).pathExtension.lowercased()
        if ext.isEmpty {
            path += ".gvoice"
        } else if ext != "gvoice" {
            throw refuse("'path' must be a .gvoice file (got .\(ext))")
        }
        let url = URL(fileURLWithPath: path)

        // Never write through a link someone left at the destination.
        if (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw refuse("'path' is a symbolic link")
        }
        // Containment on canonical paths (every existing ancestor's symlinks
        // resolved with realpath), compared by component, not string prefix.
        let target = canonicalComponents(url)
        for root in protectedRoots where isInside(target, canonicalComponents(root)) {
            throw refuse("'path' is inside Gloam's own data; export somewhere else")
        }
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else { throw refuse("'path' is a directory") }
            guard overwrite else {
                throw APIError(status: .conflict,
                               detail: "'\(url.path)' already exists; pass overwrite: true to replace it")
            }
        }
        return url
    }

    /// Re-validates `url` (the pack is built between `resolve` and here) and writes
    /// with `O_NOFOLLOW` — a link swapped in at the last moment fails the open —
    /// and `O_EXCL` unless replacing was asked for.
    static func write(_ data: Data, to url: URL, protectedRoots: [URL], overwrite: Bool) throws {
        let checked = try resolve(url.path, protectedRoots: protectedRoots, overwrite: overwrite)
        let flags = O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | (overwrite ? O_TRUNC : O_EXCL)
        let fd = open(checked.path, flags, 0o644)
        guard fd >= 0 else {
            throw APIError(status: .badRequest,
                           detail: "cannot write '\(checked.path)': \(String(cString: strerror(errno)))")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
    }

    /// `url`'s absolute path components with the longest existing ancestor passed
    /// through realpath(3) (so every symlink along the existing part is resolved,
    /// /var -> /private/var included) and the not-yet-existing rest appended.
    static func canonicalComponents(_ url: URL) -> [String] {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while existing.path != "/" {
            if let real = realpath(existing.path, nil) {
                defer { free(real) }
                let base = URL(fileURLWithPath: String(cString: real)).pathComponents
                return base + rest.reversed()
            }
            rest.append(existing.lastPathComponent)
            existing = existing.deletingLastPathComponent()
        }
        return ["/"] + rest.reversed()
    }

    static func isInside(_ path: [String], _ root: [String]) -> Bool {
        path.count >= root.count && Array(path.prefix(root.count)) == root
    }
}
