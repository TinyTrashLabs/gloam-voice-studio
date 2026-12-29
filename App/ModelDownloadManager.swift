import EngineKit
import Foundation
import HuggingFace
import Observation
import StudioKit

/// `ProgressThrottle` behind a lock, because a download consults it from its
/// own loop and from URLSession's delegate queue at the same time.
private final class ProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var throttle = ProgressThrottle()

    func allows(_ fraction: Double, force: Bool = false) -> Bool {
        lock.withLock { throttle.shouldReport(fraction, force: force) }
    }
}

@MainActor @Observable
final class ModelDownloadManager {
    enum State: Equatable {
        case notDownloaded, downloading(Double), ready, failed(String)
    }

    let root: URL
    let uiTest: Bool
    private(set) var states: [BackendID: State] = [:]
    private var downloadTasks: [BackendID: Task<Void, Never>] = [:]
    private(set) var llmStates: [LLMBackendID: State] = [:]
    private var llmDownloadTasks: [LLMBackendID: Task<Void, Never>] = [:]

    /// Approximate 8-bit download sizes; scaled by the selected quant.
    static let approxBytes8bit: [BackendID: Int64] = [
        .qwen06B: 1_200_000_000,
        .qwen17B: 1_900_000_000,
        .qwenDesign: 1_900_000_000,
        .qwenCustom: 1_900_000_000,
        .chatterbox: 2_300_000_000,
        .chatterboxTurbo: 2_300_000_000,
        .fishS2Pro: 11_100_000_000,
        // The HF repo is 389MB total; only the 54 small per-voice .pt (PyTorch)
        // duplicates (~28MB combined) are redundant — the 327MB main-model
        // safetensors file has no .pt counterpart. downloadRepoSnapshot below
        // skips .pt, so ~361MB is the real download (confirmed via a live
        // `spike` CLI run: 361,127,491 bytes).
        .kokoro: 365_000_000,
        // tinytrashlabs/supertonic-3-mlx is ~382MB on HF; measured download
        // 400,154,382 bytes.
        .supertonic: 400_000_000,
        // tinytrashlabs/supertonic-3-ane: four .mlmodelc + indexer + voice styles, 223 MB.
        .supertonicANE: 240_000_000,
        // sherpa-onnx int8 export weights only — the dylib is bundled inside
        // the app (Task 1), not downloaded here.
        .pocketTTS: 210_000_000,
        // Breeze's per-precision sizes are exact — see
        // BackendID.measuredDownloadBytes; this is only the fallback.
        .breezeTTS2: 4_600_000_000,
        // tinytrashlabs/Qwen3-TTS-0.6B-Base-ANE: 164 files, 2,066,161,318 bytes.
        .qwen06BANE: 2_100_000_000,
        // tinytrashlabs/Qwen3-TTS-1.7B-Base-ANE: the 0.6B set's shared vocoder files plus 4 int8 talker chunks, the
        // fp16 code predictor and 2048-wide host tables (measured on the assembled set: about 2.9 GB).
        .qwen17BANE: 3_000_000_000,
    ]

    func approxBytes(for backend: BackendID) -> Int64 {
        let base = Self.approxBytes8bit[backend] ?? 3_000_000_000
        guard !backend.availableQuants.isEmpty else { return base }
        let quant = self.quant(for: backend)
        if let measured = backend.measuredDownloadBytes(quant: quant) { return measured }
        return Int64(Double(base) * quant.sizeMultiplier)
    }

    init(root: URL, uiTest: Bool) {
        self.root = root
        self.uiTest = uiTest
        // UI tests report every model ready and use in-memory fakes. Touching
        // the real multi-GB model library here defeats that isolation and can
        // stall the test app on a slow or unavailable volume before it has a
        // process/window for XCTest to attach to.
        if !uiTest {
            Self.migrateLegacyQwenDir(root: root)
            refresh()
        }
    }

    /// The first model currently downloading (TTS first, then LLM), with its
    /// progress fraction — drives the global download indicator in the toolbar.
    var activeDownload: (label: String, fraction: Double)? {
        for backend in BackendID.allCases {
            if case .downloading(let fraction) = states[backend] {
                return (backend.rawValue, fraction)
            }
        }
        for backend in LLMBackendID.allCases {
            if case .downloading(let fraction) = llmStates[backend] {
                return (backend.rawValue, fraction)
            }
        }
        return nil
    }

    func state(for backend: BackendID) -> State {
        uiTest ? .ready : (states[backend] ?? .notDownloaded)
    }

    /// Selected precision (persisted) for a backend with a Precision picker
    /// (`availableQuants` non-empty — Qwen, Breeze). Others ignore this. The
    /// defaults key keeps its historical `qwenQuant.` prefix so existing
    /// choices survive; a stored value the backend doesn't offer reads as the
    /// default rather than pointing at a folder nothing ever downloads.
    func quant(for backend: BackendID) -> QwenQuant {
        backend.effectiveQuant(in: .standard) ?? BackendID.defaultQuant
    }

    func setQuant(_ quant: QwenQuant, for backend: BackendID) {
        guard backend.availableQuants.contains(quant) else { return }
        UserDefaults.standard.set(quant.rawValue, forKey: backend.quantDefaultsKey)
        refresh()   // selected dir may differ → recompute state
    }

    func directory(for backend: BackendID) -> URL {
        // The Neural Engine set downloads where its loader looks by default
        // (`QwenANEModelLocation`, which an env var / defaults key can still override).
        if let set = QwenANEModelSet.neuralEngine(backend) { return set.defaultDirectory() }
        // Only Qwen folders are quant-suffixed from `quant(for:)`. dia2 encodes
        // size with its precision and supplies its own default, and handing it
        // a bare "8bit" pointed this at `dia2@8bit` while AppModel's loader
        // resolver — which passes nil — looked in `dia2@2b-8bit`. The UI then
        // reported the model ready somewhere the loader never looked, and the
        // load fell through to the HF repo id and failed with a 401.
        let quantRaw = backend.effectiveQuant(in: .standard)?.rawValue
        return root.appendingPathComponent(backend.diskFolder(quantRaw: quantRaw))
    }

    /// The retired `.qwen3` backend (0.6B-Base-8bit) downloaded to `Models/qwen3`.
    /// Move it to the new quant-suffixed location so it isn't re-downloaded.
    private static func migrateLegacyQwenDir(root: URL) {
        let old = root.appendingPathComponent("qwen3")
        let new = root.appendingPathComponent(BackendID.qwen06B.diskFolder(quantRaw: "8bit"))
        let fm = FileManager.default
        if fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) {
            try? fm.moveItem(at: old, to: new)
        }
    }

    func refresh() {
        guard !uiTest else { return }
        for backend in BackendID.allCases {
            if case .downloading = states[backend] { continue }
            states[backend] = isComplete(backend) ? .ready : .notDownloaded
        }
        for backend in LLMBackendID.allCases {
            if case .downloading = llmStates[backend] { continue }
            llmStates[backend] = isComplete(dir: llmDirectory(for: backend))
                ? .ready : .notDownloaded
        }
    }

    /// A model is only "ready" if it has both a config AND the actual weight
    /// file(s). An interrupted download can leave the small non-LFS files
    /// (config.json, tokenizer.json) behind without `model.safetensors` — that
    /// dir would otherwise read as ready and then fail at generate time with a
    /// confusing `modelNotInitialized`. Require weights so the UI honestly
    /// offers a (re)download instead.
    private func isComplete(dir: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent("config.json").path) else {
            return false
        }

        // Hugging Face checkpoints are either one canonical weight file or a
        // sharded set named by model.safetensors.index.json. Avoid enumerating
        // multi-GB model directories here: directory enumeration can block in
        // FileProvider/CoreServices even while direct file lookups are healthy,
        // which used to freeze the app before its first window appeared.
        if fm.fileExists(atPath: dir.appendingPathComponent("model.safetensors").path) {
            return true
        }

        // The remaining supported layouts use fixed filenames. Checking these
        // directly is equivalent to the old "any safetensors exists" rule but
        // does not open the directory stream.
        for name in [
            "kokoro-v1_0.safetensors",
            "lux_model.safetensors",
            "duration_predictor.safetensors",
        ] where fm.fileExists(atPath: dir.appendingPathComponent(name).path) {
            return true
        }

        // Sharded HF checkpoints use model-00001-of-000NN.safetensors. All
        // models supported here are comfortably below 64 shards; requiring the
        // first shard retains the previous interrupted-download protection.
        for count in 2...64 {
            let name = String(format: "model-%05d-of-%05d.safetensors", 1, count)
            if fm.fileExists(atPath: dir.appendingPathComponent(name).path) {
                return true
            }
        }
        return false
    }
    private func isComplete(_ backend: BackendID) -> Bool {
        // Pocket isn't an HF snapshot (no config.json/safetensors) — its own
        // manifest check knows the sherpa-onnx file layout, dylib included.
        if backend == .pocketTTS {
            return PocketTTS.missingModelFile(in: directory(for: backend)) == nil
        }
        // No root config.json: the set is `.mlmodelc` folders plus host/ and vochead/. Ready when the
        // loader would find a whole set — downloaded, or hand-installed behind the env var / defaults key.
        if let set = QwenANEModelSet.neuralEngine(backend) { return (try? set.resolve()) != nil }
        return isComplete(dir: directory(for: backend))
    }

    func download(_ backend: BackendID) {
        if case .downloading = states[backend] { return }   // already in flight
        do { try preflight(backend) } catch {
            states[backend] = .failed(error.localizedDescription)
            return
        }
        states[backend] = .downloading(0)
        let dest = directory(for: backend)
        let repo = backend.modelRepo(quant: quant(for: backend))
        downloadTasks[backend] = Task {
            do {
                try await downloadRepoSnapshot(
                    repo: repo, to: dest, pruneOnlyRepoFolders: backend.sharesFolderWithUser
                ) { fraction in
                    self.states[backend] = .downloading(fraction)
                }
                self.states[backend] = .ready
            } catch is CancellationError {
                self.states[backend] = .notDownloaded
            } catch {
                self.states[backend] = .failed(error.localizedDescription)
            }
            self.downloadTasks[backend] = nil
        }
    }

    struct DownloadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Downloads every file in a HuggingFace repo to `dir`, preserving any
    /// subdirectories (e.g. Qwen3's `speech_tokenizer/`). We do this ourselves
    /// rather than via HubClient.downloadSnapshot because swift-huggingface 0.9.0
    /// throws "Invalid file destination" for nested repo files when copying to an
    /// explicit destination — flat repos (chatterbox/fish) work, subdir repos
    /// (qwen3) don't. Public resolve URLs need no auth for mlx-community repos.
    // `nonisolated` so the per-byte streaming loop below doesn't hop to the
    // MainActor on every byte of a multi-GB file. `onProgress` still does —
    // it writes observed state, so every call rebuilds the view tree — which
    // is why it is THROTTLED rather than called per flush. A megabyte per
    // report is ~100 reports a second on a fast connection, and 100 view-tree
    // rebuilds a second saturates the main thread and makes everything in the
    // app scroll badly while a model downloads.
    nonisolated private func downloadRepoSnapshot(
        repo: String, to dir: URL, pruneOnlyRepoFolders: Bool = false,
        // `@escaping` because the streaming download reports from URLSession's
        // delegate queue, after this function has already suspended.
        onProgress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws {
        guard let treeURL = URL(
            string: "https://huggingface.co/api/models/\(repo)/tree/main?recursive=true") else {
            throw DownloadError(message: "Invalid repo id: \(repo)")
        }
        let (listData, _) = try await URLSession.shared.data(from: treeURL)
        // Full nested paths (a `.mlmodelc` arrives as its files); see HFSnapshotLayout.files(inTree:).
        let entries = try HFSnapshotLayout.files(inTree: listData)
        // Every path this repo actually contains — the prune at the end keeps
        // these, INCLUDING the .pt copies filtered out just below. A file we
        // deliberately skip downloading is still part of this repo, and
        // deleting one would be a second surprise on top of the first.
        let repoPaths = Set(entries.map(\.path))
        let files = entries
            // MLX only ever reads .safetensors — Kokoro's repo carries 54 redundant
            // .pt (PyTorch) copies of the same voicepacks that would otherwise
            // roughly double its download for nothing.
            .filter { !$0.path.hasSuffix(".pt") }
        guard !files.isEmpty else {
            throw DownloadError(message: "No files found in \(repo)")
        }
        // `size` is optional per the HF tree API — some entries omit it. `total`
        // only counts known sizes, so a repo with any nil-size file would let
        // `done` overshoot `total` once that file's real byte count is added;
        // every reported fraction is clamped to 1.0 to keep progress sane.
        let total = max(1, files.reduce(Int64(0)) { $0 + ($1.size ?? 0) })
        var done: Int64 = 0
        // Consulted from TWO places on two different threads: this loop, and
        // URLSession's delegate queue inside the streaming download. Checking
        // it BEFORE hopping to the MainActor is the point — an unthrottled hop
        // per network chunk is hundreds of thousands of tasks over a 4GB file.
        let gate = ProgressGate()
        func report(_ fraction: Double, force: Bool = false) async {
            let clamped = min(1.0, fraction)
            guard gate.allows(clamped, force: force) else { return }
            await onProgress(clamped)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for file in files {
            try Task.checkCancellation()
            let target = HFSnapshotLayout.target(for: file.path, in: dir)
            // File-level resume: a prior run already wrote this file in full.
            if let size = file.size, size > 0,
               let onDisk = try? FileManager.default.attributesOfItem(
                   atPath: target.path)[.size] as? Int64,
               onDisk == size {
                done += size
                await report(Double(done) / Double(total))
                continue
            }
            guard let src = HFSnapshotLayout.resolveURL(repo: repo, path: file.path) else { continue }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Stream to a .part file so progress moves within a single large
            // file instead of jumping only when each file completes -- and so
            // an interrupted file can be RESUMED.
            //
            // It used to be deleted and restarted from zero. A 4GB shard that
            // dropped at 3GB threw those 3GB away and asked for them again,
            // which on a slow link or a nearly-full disk is the difference
            // between "retry" and "give up".
            let tmp = target.appendingPathExtension("part")
            let onDisk = (try? FileManager.default.attributesOfItem(
                atPath: tmp.path)[.size] as? Int64) ?? 0
            // Only a partial SHORTER than the file we expect is a prefix worth
            // resuming; one at or past that length is stale or corrupt.
            let resumeFrom = (file.size.map { onDisk < $0 } ?? true) ? onDisk : 0
            var request = URLRequest(url: src)
            if resumeFrom > 0 {
                request.setValue("bytes=\(resumeFrom)-", forHTTPHeaderField: "Range")
            }

            let base = done
            let fileSize = file.size
            let written = try await StreamingFileDownload.run(
                request, to: tmp, resumeFrom: resumeFrom, name: file.path
            ) { bytesOnDisk in
                let fraction = min(1.0, Double(base + bytesOnDisk) / Double(total))
                guard gate.allows(fraction) else { return }
                Task { @MainActor in onProgress(fraction) }
            }
            try Task.checkCancellation()
            if let fileSize, written != fileSize {
                throw DownloadError(
                    message: "\(file.path): got \(written) bytes, expected \(fileSize)")
            }
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: tmp, to: target)
            done += fileSize ?? written
            // Forced: a finished file is a real milestone, and the last one
            // must land on 1.0 rather than stopping just short.
            await report(Double(done) / Double(total), force: true)
        }
        Self.pruneFilesNotIn(repoPaths, under: dir, onlyRepoFolders: pruneOnlyRepoFolders)
    }

    /// Deletes everything in `dir` that the repo we just fetched does not
    /// contain, then any subdirectory left empty.
    ///
    /// The downloader writes files; until now it never removed any. Re-pointing
    /// a backend at a different repo therefore MERGED the two: on 2026-09-14
    /// re-pointing `.luxTTS` from `YatharthS/LuxTTS` to `tinytrashlabs/LuxTTS-mlx`
    /// left ~596MB of dead ONNX graphs sitting next to the real weights, and the
    /// same thing in reverse (an older build downloading the old repo over the
    /// new one) overwrote `lux_model.safetensors` with the only copies that
    /// existed anywhere. Stale files are at best a gigabyte of garbage per user
    /// and at worst a corrupt model directory.
    ///
    /// ONLY on success. Pruning after a failed or cancelled download would wipe
    /// the working model a user already had, which is far worse than the leak
    /// this fixes. `downloadRepoSnapshot` throws on both, so this line is never
    /// reached in either case.
    /// Never touches a user's `voices/` folder (`HFSnapshotLayout.userFolders`); with `onlyRepoFolders`
    /// (the Neural Engine set's folder) nothing outside the repo's own top-level folders either.
    nonisolated private static func pruneFilesNotIn(
        _ repoPaths: Set<String>, under dir: URL, onlyRepoFolders: Bool
    ) {
        // Hand-placed, never in any repo: sherpa's dylib is normally bundled in
        // the app, but a dev build without it reads this copy, and PocketTTS
        // reports the whole model missing the moment it goes.
        HFSnapshotLayout.prune(keeping: repoPaths, under: dir, keepNames: [PocketTTS.libraryFile],
                               onlyRepoFolders: onlyRepoFolders)
    }

    func cancelDownload(_ backend: BackendID) {
        downloadTasks[backend]?.cancel()
    }

    func delete(_ backend: BackendID) {
        downloadTasks[backend]?.cancel()
        let dir = directory(for: backend)
        let fm = FileManager.default
        // Everything but a user's own folders (`voices/` beside the Neural Engine set), then the folder
        // itself once nothing is left in it.
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        where !HFSnapshotLayout.userFolders.contains(name) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
        if (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty ?? false { try? fm.removeItem(at: dir) }
        states[backend] = isComplete(backend) ? .ready : .notDownloaded
    }

    struct InsufficientDiskSpace: LocalizedError {
        let needed: Int64
        var errorDescription: String? {
            "Not enough free disk space — about "
            + ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
            + " is needed."
        }
    }

    private func preflight(needed approxBytes: Int64, dir: URL) throws {
        let needed = Int64(Double(approxBytes) * 1.1)
        let values = try root.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = values.volumeAvailableCapacityForImportantUsage,
           available < needed {
            throw InsufficientDiskSpace(needed: needed)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    private func preflight(_ backend: BackendID) throws {
        try preflight(needed: approxBytes(for: backend), dir: directory(for: backend))
    }

    // MARK: LLM downloads — parallel to the TTS surface, keyed by LLMBackendID.
    // Weights land in root/llm-<rawValue>, exactly where MLXLanguageModelProvider
    // (wired in AppModel) resolves them.

    func llmDirectory(for backend: LLMBackendID) -> URL {
        root.appendingPathComponent(backend.diskFolder)
    }

    func state(for backend: LLMBackendID) -> State {
        uiTest ? .ready : (llmStates[backend] ?? .notDownloaded)
    }

    func download(_ backend: LLMBackendID) {
        if case .downloading = llmStates[backend] { return }
        let dest = llmDirectory(for: backend)
        do { try preflight(needed: backend.approxBytes, dir: dest) } catch {
            llmStates[backend] = .failed(error.localizedDescription)
            return
        }
        llmStates[backend] = .downloading(0)
        llmDownloadTasks[backend] = Task {
            do {
                try await downloadRepoSnapshot(repo: backend.repoId, to: dest) { fraction in
                    self.llmStates[backend] = .downloading(fraction)
                }
                self.llmStates[backend] = .ready
            } catch is CancellationError {
                self.llmStates[backend] = .notDownloaded
            } catch {
                self.llmStates[backend] = .failed(error.localizedDescription)
            }
            self.llmDownloadTasks[backend] = nil
        }
    }

    func cancelDownload(_ backend: LLMBackendID) {
        llmDownloadTasks[backend]?.cancel()
    }

    func delete(_ backend: LLMBackendID) {
        llmDownloadTasks[backend]?.cancel()
        try? FileManager.default.removeItem(at: llmDirectory(for: backend))
        llmStates[backend] = .notDownloaded
    }
}
