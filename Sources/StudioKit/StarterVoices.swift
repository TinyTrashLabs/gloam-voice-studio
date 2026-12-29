import Foundation

/// Installs the voices that ship inside the app, through the same reader a shared pack uses.
public enum StarterVoices {
    /// Installs each pack not in `seeded` and returns every slug that is now settled. A voice that
    /// already exists is left alone, and one the user deleted stays deleted, because its slug is in
    /// `seeded`. A pack that fails is left out, so the next launch tries it again.
    ///
    /// Packs are unpacked beside the library and moved in whole, so quitting halfway never leaves
    /// half a voice.
    public static func install(packs: [URL], into library: VoiceLibrary, seeded: Set<String>) -> Set<String> {
        let fm = FileManager.default
        let staging = library.directory.deletingLastPathComponent()
            .appendingPathComponent(".\(library.directory.lastPathComponent)-starters-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        var settled = seeded
        for pack in packs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let slug = pack.deletingPathExtension().lastPathComponent
            guard !seeded.contains(slug) else { continue }
            let target = library.directory.appendingPathComponent(slug, isDirectory: true)
            if fm.fileExists(atPath: target.path) { settled.insert(slug); continue }
            do {
                let meta = try GVoice.import(Data(contentsOf: pack, options: .mappedIfSafe),
                                             into: VoiceLibrary(directory: staging))
                guard meta.slug == slug else { throw StudioError.invalidArchive("\(slug) installed as \(meta.slug)") }
                try fm.createDirectory(at: library.directory, withIntermediateDirectories: true)
                try fm.moveItem(at: staging.appendingPathComponent(slug, isDirectory: true), to: target)
                settled.insert(slug)
            } catch {
                NSLog("[starters] %@ failed: %@", slug, String(describing: error))
            }
        }
        return settled
    }
}
