import AVFoundation
import EngineKit
import Foundation
import Observation
import SpeechKit
import StudioKit
import SwiftUI

struct AppGenerationError: Error {
    let message: String
}

/// The user answered "Not now" to baking a voice for Dia. Not a failure —
/// callers stop quietly instead of painting the bench red.
struct DiaBakeDeclined: Error {}

/// One generated take, ready to play/export.
/// Emotional expressions baked as acted `<slug>-<expression>` variants, rendered
/// through Fish's inline `[marker]` mechanism — its real emotion control, unlike
/// `temperature` (just sampling) or `exaggeration` (intensity only). This is Fish
/// S2's full single-word expressive vocabulary: a client (e.g. gloam.fm's DJ) may
/// use only a few, but every voice can carry all of them.
enum VoiceExpression: String, CaseIterable, Sendable {
    case excited, delight, angry, sad, surprised, shocked
    case whisper, shouting, screaming, laughing, chuckle, sigh, panting, moaning, singing
    var label: String { rawValue.capitalized }

    /// Best-effort Chatterbox exaggeration (0–1) for users who can't run Fish.
    /// Chatterbox has only an *intensity* knob — it can't act distinct emotions the
    /// way Fish markers can — so this maps each expression to a calm/intense level.
    var chatterboxExaggeration: Float {
        switch self {
        case .sad, .whisper, .sigh, .moaning: 0.2
        case .chuckle, .panting, .singing: 0.5
        case .excited, .delight, .surprised, .laughing: 0.8
        case .angry, .shocked, .shouting, .screaming: 1.0
        }
    }
}

struct Variant: Identifiable, Equatable {
    let id = UUID()
    let label: String          // "A" / "B"
    let wavData: Data
    let sampleRate: Int
    let seconds: Double
    let wallSeconds: Double
    /// Its saved History entry, so a take can be deleted from both.
    var historyID: String?
    var rtf: Double { wallSeconds > 0 ? seconds / wallSeconds : 0 }
}

/// One persisted qwen3-design candidate: audio + the prompt that produced it,
/// so it can be revisited after the description/audition-line fields move on
/// (or the app relaunches). Deliberately separate from `Variant` — that type
/// is shared with Studio's unrelated generation-history feature and must not
/// carry Voice-Foundry-specific fields.
struct FoundryCandidate: Identifiable, Equatable {
    let id: String              // == FoundryCandidateEntry.id
    let wavData: Data
    let sampleRate: Int
    let seconds: Double
    let wallSeconds: Double
    let description: String     // the qwen3-design instruct that produced this candidate
    let auditionLine: String
    let language: String?
    var rtf: Double { wallSeconds > 0 ? seconds / wallSeconds : 0 }
}

/// A saved/seeded Direction (instruct) description the user can reuse.
struct DirectionPreset: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var text: String
}

@MainActor @Observable
final class AppModel {
    private(set) var news: NewsCoordinator?
    private(set) var newsLoadError: String?

    func openNews() {
        guard news == nil else { return }
        do {
            let coordinator = try NewsLaunchOptions.current.makeCoordinator()
            try coordinator.configure(using: self)
            news = coordinator
            newsLoadError = nil
        } catch {
            newsLoadError = "Couldn’t open your News library. " + error.localizedDescription
        }
    }

    let voices: VoiceLibrary
    let audioFocus = AudioFocusCoordinator()
    /// One admission point for every memory-heavy local model call in the app.
    let workGate = AppWorkGate()
    let history: HistoryStore
    let engine: GloamEngine
    /// Second engine holding only the chat voice: TTS here overlaps the main
    /// engine's LLM decode instead of interleaving with it. See init.
    let chatSpeechEngine: GloamEngine
    /// Renders only Neural Engine backends (qwen3-0.6b-ane) for the local API, so those requests overlap GPU
    /// renders instead of queueing behind them (and never evict the GPU engine's resident model). Not part of
    /// the residency policy: it holds no GPU weights.
    let neuralSpeechEngine: GloamEngine
    /// The background warm-up of the Neural Engine voice (model load + voice preparation + caches); nil when idle.
    @ObservationIgnored private var neuralPrewarm: Task<Void, Never>?
    let ttsResidency: TTSResidencyPolicy
    let downloads: ModelDownloadManager
    let speech: SpeechManager
    /// One-shot mic→transcript capture backing the local API's `listen` tool.
    private let listenService = ListenService()
    /// This machine's RAM/chip snapshot, read once at launch (it can't change
    /// while the app runs) — drives RAM-gating in the model pickers.
    let deviceCapabilities: EngineCapabilities
    private var server: LocalAPIServer?
    @ObservationIgnored private var serverSync: Task<Void, Never>?

    // Persisted settings (raw UserDefaults so @Observable views update via model)
    var backend: BackendID {
        didSet {
            UserDefaults.standard.set(backend.rawValue, forKey: "defaultBackend")
            // Most-recent-first engine history, so an automatic switch lands on
            // the engine the user last chose, not an arbitrary one.
            recentBackends = BackendID.recordingRecent(backend, in: recentBackends)
            UserDefaults.standard.set(recentBackends.map(\.rawValue), forKey: "recentBackends")
            // A note about an earlier automatic switch is stale once the engine
            // moves again for any other reason.
            if engineSwitchNote?.to != backend { engineSwitchNote = nil }
            // The API server's deps capture defaultBackend at build time — without
            // this rebuild, a running server keeps serving the OLD engine for
            // model-less requests in "Follow Studio engine" mode (bit gloam.fm on
            // 2026-07-11: picker on turbo, server still on regular chatterbox).
            scheduleServerSync()
            // Surface the license prompt the moment an unacknowledged backend is
            // picked — not just when Generate/Load later hits it as an error.
            if backend.spec.needsLicenseAck && !didAck(backend) {
                licensePromptBackend = backend
            }
            // No speaker to reconcile any more. A preset IS a voice now, so
            // switching to an engine that cannot speak the selected one is
            // caught by the capability gate in `synthesizeLine` and shown in the
            // pack bar — instead of being papered over by quietly swapping in a
            // house preset, which is precisely how a take could come out
            // labelled "Wizard" in somebody else's voice.
            applyVoiceDirection()
        }
    }
    /// Persisted: a relaunch must bring the API server back in whatever state
    /// the user left it. Losing this across restarts silently killed clients'
    /// voice lanes (gloam.fm's DJ went mute for 2h on 2026-07-11 after an app
    /// update relaunch reset it to off).
    var serverEnabled: Bool {
        didSet {
            UserDefaults.standard.set(serverEnabled, forKey: "serverEnabled")
            if serverEnabled { serverEverEnabled = true }
            scheduleServerSync()
        }
    }
    /// True once the user has turned the API server on at least once — persisted
    /// separately from `serverEnabled` (which is written unconditionally on every
    /// launch as it restores from defaults) so the toolbar chip can stay hidden
    /// for anyone who has never touched the server.
    var serverEverEnabled: Bool {
        didSet { UserDefaults.standard.set(serverEverEnabled, forKey: "serverEverEnabled") }
    }
    /// nil once the server is off or actually bound; set when the last start
    /// attempt failed (e.g. the port was already in use) so Settings and the
    /// toolbar chip can show the truth instead of a green "Serving at…" for
    /// a server that never bound. Transient — not persisted.
    var serverError: String?
    /// LLM used by the chat tab (and as the API server's default LLM).
    var chatLLM: LLMBackendID {
        didSet {
            UserDefaults.standard.set(chatLLM.rawValue, forKey: "chatLLM")
            scheduleServerSync()   // keep the route's default in step
        }
    }
    /// Keep the resident TTS + LLM loaded through memory-pressure WARNINGS
    /// (evict only on critical). Reloading a model costs ~10s each, so a
    /// warning-level evict between chat turns makes every reply feel like a
    /// cold start. Off = old behavior (evict on any pressure).
    var keepModelsResident: Bool {
        didSet { UserDefaults.standard.set(keepModelsResident, forKey: "keepModelsResident") }
    }
    /// Let the chat model reason (<think>) before answering. Reasoning shows
    /// in the transcript but is always stripped from speech.
    var chatThinking: Bool {
        didSet { UserDefaults.standard.set(chatThinking, forKey: "chatThinking") }
    }
    /// Chat context window (tokens). Caps how much conversation history is
    /// sent per turn — smaller = faster prefill and less memory, larger =
    /// longer memory. Clamped to the model's own limit when building requests.
    var chatContextTokens: Int {
        didSet { UserDefaults.standard.set(chatContextTokens, forKey: "chatContextTokens") }
    }
    /// Retention cap for persisted Voice Foundry candidates (mirrors the
    /// store's on-disk pruning into the in-memory list too).
    var foundryCandidateRetentionCap: Int {
        didSet {
            UserDefaults.standard.set(foundryCandidateRetentionCap, forKey: "foundryCandidateRetentionCap")
            foundryCandidateStore.cap = foundryCandidateRetentionCap
        }
    }
    /// Retention cap for saved chat-reply audio takes.
    var chatAudioRetentionCap: Int {
        didSet {
            UserDefaults.standard.set(chatAudioRetentionCap, forKey: "chatAudioRetentionCap")
            chatAudioStore.cap = chatAudioRetentionCap
        }
    }
    /// Developer-only Lab tab (⌘5), off by default. Also gates the server's Lab
    /// surface: the deps carry a store only while this is on, so with Lab off
    /// the `/v1/lab/*` routes 503 and the `lab_*` MCP tools vanish from
    /// `tools/list`. That gate is snapshotted into the deps at build time, hence
    /// the sync — flipping the toggle applies to a running server, no relaunch.
    /// Written to the same key the views read with `@AppStorage`.
    var labModeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(labModeEnabled, forKey: "labModeEnabled")
            scheduleServerSync()
        }
    }
    /// Retention cap for Lab clips. `LabStore` reads this key live (it is a
    /// `static let shared` with nowhere to push a new value), so there is
    /// nothing to hand off here beyond persisting it.
    var labClipRetentionCap: Int {
        didSet { UserDefaults.standard.set(labClipRetentionCap, forKey: "labClipRetentionCap") }
    }
    /// Voice engine chat replies render with — independent of the Studio
    /// backend so slow, quality-first studio work (Fish) never makes chat
    /// crawl. Small/fast backends only.
    var chatTTSBackend: BackendID {
        didSet { UserDefaults.standard.set(chatTTSBackend.rawValue, forKey: "chatTTSBackend") }
    }
    /// Measured synthesis speed per TTS backend, as audio-seconds produced per
    /// wall-second (EMA over recent synths on THIS machine). >1 means faster
    /// than realtime — the bar for gapless chat speech. Drives the speed
    /// labels in the chat voice picker.
    private(set) var ttsSpeedEMA: [String: Double] {
        didSet { UserDefaults.standard.set(ttsSpeedEMA, forKey: "ttsSpeedEMA") }
    }

    /// Whether this Mac has enough RAM to safely load/run `backend`.
    func hasSufficientRAM(for backend: BackendID) -> Bool {
        deviceCapabilities.physicalMemoryBytes >= UInt64(backend.spec.minRAMBytes)
    }

    /// Whether this Mac has enough RAM to safely load/run `llm`.
    func hasSufficientRAM(for llm: LLMBackendID) -> Bool {
        deviceCapabilities.physicalMemoryBytes >= UInt64(llm.minRAMBytes)
    }

    /// "needs 16GB RAM" — for the disabled-row label/tooltip in model pickers.
    func ramRequirementLabel(minRAMBytes: Int64) -> String {
        "needs \(minRAMBytes / 1_000_000_000)GB RAM"
    }

    /// Triggers a real download if `backend` isn't on disk yet, and waits for
    /// it to finish (or throws) — the download itself is already
    /// async/background via ModelDownloadManager; this gives callers
    /// something to await instead of hitting a dead-end "download it
    /// yourself" error.
    func ensureLLMReady(_ backend: LLMBackendID) async throws {
        if case .ready = downloads.state(for: backend) { return }
        switch downloads.state(for: backend) {
        case .downloading: break   // already in flight — just wait below
        default: downloads.download(backend)   // .notDownloaded OR .failed → (re)start
        }
        while true {
            switch downloads.state(for: backend) {
            case .ready: return
            case .failed(let message): throw AppGenerationError(message: message)
            default: try await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    /// Expand `text` (a short, terse field value) into a fuller version
    /// suited to `kind`, via the user's chosen chat LLM.
    func expand(_ text: String, kind: PromptExpansionKind) async throws -> String {
        try await ensureLLMReady(chatLLM)
        let request = ChatRequest(messages: [
            ChatTurn(role: .system, content: kind.instruction),
            ChatTurn(role: .user, content: text),
        ], maxTokens: 300)
        let result = try await workGate.withPermit(owner: .studio, operation: "expand prompt") {
            try await self.engine.chat(backend: self.chatLLM, request: request)
        }
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Holds global model admission for the lifetime of a chat stream. The
    /// producer owns the permit; consumers remain outside its task-local
    /// context, so speech they enqueue waits normally instead of looking like
    /// a nested acquisition.
    func gatedChatStream(request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<ChatEvent, Error>.makeStream()
        let backend = chatLLM
        let producer = Task { [workGate, engine] in
            do {
                try await workGate.withPermit(owner: .chat, operation: "stream reply") {
                    for try await event in await engine.chatStream(backend: backend, request: request) {
                        continuation.yield(event)
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in producer.cancel() }
        return stream
    }

    func gatedDialogueAudio(
        request: ProviderDialogueRequest,
        owner: WorkOwner
    ) -> AsyncThrowingStream<DialogueChunk, Error> {
        let (stream, continuation) = AsyncThrowingStream<DialogueChunk, Error>.makeStream()
        let producer = Task { [workGate, ttsResidency, engine] in
            do {
                try await workGate.withPermit(owner: owner, operation: "stream dialogue speech") {
                    await ttsResidency.willUse(engine)
                    try await engine.streamFiniteDialogue(backend: .dia2, request: request) { chunk in
                        continuation.yield(chunk)
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in producer.cancel() }
        return stream
    }

    func loadDialogueTags(owner: WorkOwner) async throws -> [String] {
        try await workGate.withPermit(owner: owner, operation: "load dialogue tags") {
            await self.ttsResidency.willUse(self.engine)
            return try await self.engine.nonverbalTags(backend: .dia2)
        }
    }

    func recordTTSSpeed(backend: BackendID, audioSeconds: Double, wallSeconds: Double) {
        guard wallSeconds > 0.2, audioSeconds > 0.2 else { return }   // ignore blips
        let ratio = audioSeconds / wallSeconds
        let old = ttsSpeedEMA[backend.rawValue]
        ttsSpeedEMA[backend.rawValue] = old.map { $0 * 0.7 + ratio * 0.3 } ?? ratio
    }

    /// Picker label suffix: measured speed if we have one, else nothing.
    func ttsSpeedLabel(for backend: BackendID) -> String {
        guard let ratio = ttsSpeedEMA[backend.rawValue] else { return "" }
        return String(format: " · %.1f× realtime", ratio)
    }
    /// Render chat speech on the second engine, concurrent with token decode
    /// (gapless). Off = the serialized fallback: synthesis interleaves with
    /// decode in token gaps — safe mode if parallel rendering ever misbehaves.
    var chatParallelSpeech: Bool {
        didSet { UserDefaults.standard.set(chatParallelSpeech, forKey: "chatParallelSpeech") }
    }
    var chatAutoSpeak: Bool {
        didSet { UserDefaults.standard.set(chatAutoSpeak, forKey: "chatAutoSpeak") }
    }
    var serverPort: Int {
        didSet {
            UserDefaults.standard.set(serverPort, forKey: "serverPort")
            // Rebind live — the Settings field used to be disabled while the
            // server ran ("needs a restart"), which read as not changeable.
            scheduleServerSync()
        }
    }
    /// Bind 0.0.0.0 instead of loopback so other devices on the network can
    /// reach the API + MCP. Off by default; there is no auth, so the Settings
    /// toggle carries the warning. Needs a rebind → server sync.
    var serverLANEnabled: Bool {
        didSet {
            UserDefaults.standard.set(serverLANEnabled, forKey: "serverLANEnabled")
            if serverLANEnabled && serverAuthToken.isEmpty {
                serverAuthToken = UUID().uuidString
            }
            scheduleServerSync()
        }
    }
    /// Bearer token required of every request while `serverLANEnabled` is on
    /// (generated once, the first time LAN mode is turned on, and reused
    /// after that — flipping LAN off and on again does not rotate it).
    /// Read live off UserDefaults by the server's `authToken` closure, same
    /// idiom as `serverDefaultVoice`, gated to nil while LAN is off so
    /// loopback-only mode stays no-auth.
    var serverAuthToken: String {
        didSet { UserDefaults.standard.set(serverAuthToken, forKey: "serverAuthToken") }
    }
    /// Slug of the library voice that answers `/v1/audio/speech` requests
    /// which don't name a `voice` ("" = none — the raw backend voice, today's
    /// behavior). Threaded into the server as a live closure (see
    /// `performServerSync`), so this takes effect on the NEXT request with no
    /// server restart — unlike `serverPort`, which needs one.
    var serverDefaultVoice: String {
        didSet { UserDefaults.standard.set(serverDefaultVoice, forKey: "serverDefaultVoice") }
    }
    /// Raw `BackendID` that answers API requests which don't name a `model`
    /// ("" = follow the Studio's own engine picker). Live closure like
    /// `serverDefaultVoice` — applies on the next request, no restart.
    var serverDefaultModel: String {
        didSet { UserDefaults.standard.set(serverDefaultModel, forKey: "serverDefaultModel") }
    }
    /// Raw `LLMBackendID` that answers `/v1/chat/completions` requests which
    /// don't name a `model` ("" = follow the Chat tab's model). Unlike the
    /// voice/model defaults above, `defaultLLM` is snapshotted into the deps
    /// at server build time, so changing it triggers a server sync.
    var serverDefaultLLM: String {
        didSet {
            UserDefaults.standard.set(serverDefaultLLM, forKey: "serverDefaultLLM")
            scheduleServerSync()
        }
    }
    var didAcceptCloneConsent: Bool {
        didSet { UserDefaults.standard.set(didAcceptCloneConsent, forKey: "didAcceptCloneConsent") }
    }
    /// Backends whose license the user has acknowledged, persisted per-backend:
    /// Fish (research/personal license) and SuperTonic (Open RAIL-M) carry
    /// DISTINCT licenses, so one ack must never unlock the other.
    private(set) var ackedLicenses: Set<BackendID> = []

    func didAck(_ backend: BackendID) -> Bool { ackedLicenses.contains(backend) }

    /// Record the user's ack for one backend: persist it and tell BOTH engines
    /// (each refuses to synthesize an un-acked licensed backend). Chat speaks
    /// on `chatSpeechEngine`, which used to be left out — so a licensed chat
    /// voice (fish, supertonic, breeze) failed every reply with "acknowledge
    /// the license" even after the user had.
    func ackLicense(_ backend: BackendID) {
        ackedLicenses.insert(backend)
        UserDefaults.standard.set(ackedLicenses.map(\.rawValue).sorted(),
                                  forKey: "ackedLicenses")
        let engines = [engine, chatSpeechEngine, neuralSpeechEngine]
        Task { for e in engines { await e.acknowledgeLicense(for: backend) } }
    }

    // Engine residency (mirrored from the engine actor for the toolbar UI)
    var loadedBackend: BackendID?
    /// TTS model resident in the parallel chat-speech engine. Under
    /// `ttsResidency` at most one of this and `loadedBackend` is non-nil in
    /// steady state; the RAM chip shows whichever is.
    var loadedChatTTS: BackendID?
    /// The single resident TTS model, whichever engine holds it — what the
    /// RAM chip (label, help, VoiceOver) displays.
    var residentTTS: BackendID? { loadedBackend ?? loadedChatTTS }
    var loadedLLM: LLMBackendID?
    /// What each resident model ACTUALLY costs on this Mac, keyed by rawValue.
    /// `minRAMBytes` is a floor for "can this Mac run it" and the download
    /// sizes are on-disk bytes -- neither is usage, so neither can answer
    /// "what is this model costing me right now". Mirrored from the engines,
    /// which measure at the load itself so a model loaded by Generate, the API
    /// server or a bake is covered exactly like one loaded from the picker.
    var measuredGB: [String: Double] = [:]

    /// Set when the App Group container couldn't be resolved, so the shared
    /// model/voice store fell back to this app's private Application Support.
    /// Worth saying out loud: the symptom is an existing library appearing
    /// empty and re-downloading, which looks like data loss but isn't.
    var usingFallbackStore: Bool { StoragePaths.isUsingFallbackStore }
    var memGB: Double = 0
    var modelOpInFlight = false
    /// The specific backend currently being loaded, so only its row spins
    /// (modelOpInFlight is global and would otherwise spin every Load button).
    var loadingBackend: BackendID?

    // Studio state
    /// Persisted: who speaks is now the only thing that decides the voice, so
    /// losing it on relaunch would mean re-picking every session.
    var selectedVoiceSlug: String? {
        didSet {
            UserDefaults.standard.set(selectedVoiceSlug, forKey: "selectedVoiceSlug")
            if selectedVoiceSlug != oldValue { engineSwitchNote = nil }
            applyVoiceDirection()
            if selectedVoiceSlug != oldValue { switchEngineIfVoiceNeedsIt() }
        }
    }
    /// Engines the user has had selected, most recent first (persisted).
    private(set) var recentBackends: [BackendID] = []
    /// The quiet "Switched to Qwen 0.6B for Benson" note after an automatic
    /// engine switch; nil once the voice or engine changes again.
    var engineSwitchNote: (from: BackendID, to: BackendID, voice: String)?

    /// Engines that could speak `slug` and can be switched to right now: a
    /// Studio engine, downloaded, affordable, and not waiting on a license ack.
    func switchableEngines(for slug: String) -> [BackendID] {
        let caps = voiceCapabilities(slug)
        return BackendID.on(.studio).filter {
            caps.supports($0) && downloads.state(for: $0) == .ready && hasSufficientRAM(for: $0)
                && (!$0.spec.needsLicenseAck || didAck($0))
        }
    }

    /// A fresh adapter so model downloads, license acknowledgements and the
    /// selected backend are evaluated at the moment an episode is queued.
    func newsBackendResolver() -> NewsBackendResolver {
        let studioBackends = BackendID.on(.studio)
        let normalOrder = BackendID.autoSwitchPreference
            + studioBackends.filter { !BackendID.autoSwitchPreference.contains($0) }
        let installed = normalOrder.filter {
            downloads.state(for: $0) == .ready && hasSufficientRAM(for: $0)
        }
        return NewsBackendResolver(
            voices: voices, installedBackends: installed, currentBackend: backend,
            isLicenseAcknowledged: didAck)
    }

    /// Picking a voice the current engine can't speak used to leave Studio on a
    /// dead Generate button with the same warning twice. Picking the voice IS
    /// the user's intent, so move the engine to one that speaks it: the one
    /// they last used that can, else the pack's own baked engine, else the
    /// bench default (`BackendID.autoSwitchTarget`). Never mid-render — a
    /// generation or model load in flight keeps its engine, and the pack bar's
    /// warning stays up instead. An explicit engine pick is never undone here:
    /// this runs on voice selection only.
    func switchEngineIfVoiceNeedsIt() {
        guard let slug = selectedVoiceSlug, !isGenerating, !modelOpInFlight,
              !script.isBatchRunning else { return }
        let caps = voiceCapabilities(slug)
        guard !caps.supports(backend) else { return }
        let baked = Set(caps.engines.compactMap(BackendID.init(rawValue:)))
        guard let target = BackendID.autoSwitchTarget(
            current: backend, candidates: switchableEngines(for: slug),
            recent: recentBackends, preRendered: baked) else { return }
        let from = backend
        let name = (try? voices.meta(slug).name) ?? slug
        backend = target
        engineSwitchNote = (from, target, name)
        // Selection follows residency (refreshEngineStatus): load the new
        // engine, or the still-resident old one would pull the bench back.
        Task { await loadModel(target) }
    }
    var text = ""
    var emotion: Emotion = .neutral
    /// An acted expression for a `.directed` backend (Breeze), phrased into its
    /// instruction alongside the Emotion pick — "whisper", "angry", …. nil =
    /// none. Ignored by every other mechanism (Fish takes its markers as
    /// inline [tags] in the text instead).
    var expression: VoiceExpression?
    var speed: Float = 1.0
    var variants: [Variant] = []
    var isGenerating = false
    var generationError: String?
    var voicesVersion = 0   // bump to refresh voice lists after library mutations

    /// The voice library as the UI reads it, re-read from disk once per
    /// mutation instead of once per view body.
    ///
    /// `VoiceLibrary.list()` opens and JSON-decodes every voice's meta.json,
    /// and it used to be called straight from view bodies — twice in
    /// `DialogueView.speakerCard` alone. SwiftUI evaluates bodies per frame
    /// while a list scrolls, so that put a directory walk and N JSON decodes
    /// on the main thread per frame: a `sample` of the app taken mid-scroll
    /// spent about a third of the main thread inside this call and its
    /// syscalls, which is what made scrolling stutter while a Dia2 pass was
    /// rendering. Nothing about the answer changes between mutations, so it
    /// is cached and `voicesVersion` invalidates it.
    ///
    /// `@ObservationIgnored` on the storage matters: filling the cache from
    /// inside a getter that SwiftUI is calling would otherwise be a mutation
    /// during view update. The dependency SwiftUI needs is `voicesVersion`,
    /// which is read below and is observed.
    var voiceList: [VoiceMeta] {
        if let cached = voiceListCache, cached.version == voicesVersion { return cached.metas }
        let metas = voices.list()
        voiceListCache = (voicesVersion, metas)
        return metas
    }
    @ObservationIgnored private var voiceListCache: (version: Int, metas: [VoiceMeta])?

    /// Slugs still owned by the preset seeder — the sidebar's "Bundled"
    /// section. Cached for the same reason and by the same signal:
    /// `PresetVoiceSeeder.isBundled` calls `VoiceLibrary.entry`, which walks
    /// each voice's engines/ directory, and the sidebar asked it once per
    /// voice per frame.
    var bundledVoiceSlugs: Set<String> {
        if let cached = bundledCache, cached.version == voicesVersion { return cached.slugs }
        let slugs = Set(voiceList.filter { PresetVoiceSeeder.isBundled($0, in: voices) }
            .map(\.slug))
        bundledCache = (voicesVersion, slugs)
        return slugs
    }
    @ObservationIgnored private var bundledCache: (version: Int, slugs: Set<String>)?

    /// What a voice can render, cached per library mutation.
    ///
    /// `VoiceLibrary.capabilities` is documented as "cheap filesystem checks",
    /// which it is — once. The sidebar asks it per row, and the bench per
    /// voice in the picker, so at 60fps those cheap checks become a steady
    /// stream of `open`/`getattrlistbulk` on the main thread.
    func voiceCapabilities(_ slug: String) -> VoiceCapabilities {
        if capabilityCache.version != voicesVersion {
            capabilityCache = (voicesVersion, [:])
        }
        if let hit = capabilityCache.entries[slug] { return hit }
        let caps = voices.capabilities(slug)
        capabilityCache.entries[slug] = caps
        return caps
    }
    @ObservationIgnored
    private var capabilityCache: (version: Int, entries: [String: VoiceCapabilities]) = (-1, [:])

    /// How ready a voice is to be a Dia2 speaker, cached per library mutation.
    ///
    /// Cached for the same reason as `voiceCapabilities`: the Dialogue picker
    /// asks it once per row, and the answer costs a read of the pack's
    /// alignment cache plus a directory walk.
    func diaReadiness(_ slug: String) -> Dia2Readiness {
        if diaReadinessCache.version != voicesVersion {
            diaReadinessCache = (voicesVersion, [:])
        }
        if let hit = diaReadinessCache.entries[slug] { return hit }
        let readiness = Dia2Alignment.readiness(of: slug, in: voices)
        diaReadinessCache.entries[slug] = readiness
        return readiness
    }
    @ObservationIgnored
    private var diaReadinessCache: (version: Int, entries: [String: Dia2Readiness]) = (-1, [:])

    /// Voices with their acted variants folded under them — the shape both the
    /// sidebar and the Direct pane's voice popover draw from. Grouping walks
    /// the whole library, and it ran inside those view bodies, so it happened
    /// on every redraw of a list that redraws constantly while scrolling.
    var groupedVoiceList: [(base: VoiceMeta, variants: [VoiceMeta])] {
        if let cached = groupedCache, cached.version == voicesVersion { return cached.groups }
        let groups = groupedVoices(voiceList, library: voices)
        groupedCache = (voicesVersion, groups)
        return groups
    }
    @ObservationIgnored
    private var groupedCache: (version: Int, groups: [(base: VoiceMeta, variants: [VoiceMeta])])?

    /// A voice's avatar, if it has one. One `stat` per row per redraw
    /// otherwise, and the sidebar has a row per voice.
    func voiceAvatarURL(_ slug: String) -> URL? {
        if avatarCache.version != voicesVersion { avatarCache = (voicesVersion, [:]) }
        if let hit = avatarCache.entries[slug] { return hit }
        let url = voices.avatarURL(slug)
        avatarCache.entries[slug] = .some(url)
        return url
    }
    @ObservationIgnored
    private var avatarCache: (version: Int, entries: [String: URL?]) = (-1, [:])

    /// The bracketed sounds `backend` actually knows, or empty when it has no
    /// fixed vocabulary (Fish and the Qwen family take free-form directions).
    ///
    /// Empty means "use your own list"; non-empty means "these and nothing
    /// else", because a tag the model does not know gets read out loud.
    func nonverbalTags(for backend: BackendID) -> [String] {
        // A documented vocabulary (Breeze) needs no tokenizer read.
        if !backend.fixedNonverbalTags.isEmpty { return backend.fixedNonverbalTags }
        if let hit = tagCache[backend] { return hit }
        let tags = NonverbalTagCatalog.parenthesised(
            inModelDirectory: downloads.directory(for: backend))
        tagCache[backend] = tags
        return tags
    }
    /// Keyed by backend and never invalidated: a model's tokenizer does not
    /// change once it is on disk, and a redownload replaces it with the same
    /// vocabulary.
    @ObservationIgnored private var tagCache: [BackendID: [String]] = [:]

    // Manual delivery knobs (bound by the Direct pane's Advanced disclosure;
    // gated per backend by ControlSurface.knobs). Initial values == knobDefaults
    // (the Qwen model's own generation defaults), so a fresh app and the Reset
    // button both reproduce the model's stock delivery.
    var temperatureOverride: Float = AppModel.knobDefaults.temperature
    var exaggerationOverride: Float = AppModel.knobDefaults.exaggeration
    /// Chatterbox (regular) CFG guidance weight; pairs with exaggeration.
    var cfgWeight: Float = AppModel.knobDefaults.cfgWeight

    // Qwen natural-language controls
    var instruct: String = ""
    var language: String = "auto"
    var qwenTopP: Float = AppModel.knobDefaults.topP
    var qwenTopK: Int = AppModel.knobDefaults.topK
    var qwenRepetitionPenalty: Float = AppModel.knobDefaults.repetitionPenalty

    // LuxTTS delivery knobs (Advanced disclosure; `speed` above doubles as
    // LuxTTS's native pacing control — see RequestPlanner/GloamEngine).
    var luxNumSteps: Int = AppModel.knobDefaults.luxNumSteps
    var luxGuidanceScale: Float = AppModel.knobDefaults.luxGuidanceScale
    var luxTShift: Float = AppModel.knobDefaults.luxTShift
    var luxReturnSmooth: Bool = AppModel.knobDefaults.luxReturnSmooth

    // Breeze sampler knobs (Advanced disclosure). Its own state rather than the
    // Qwen sliders': those default to top-k off / repetition 1.05, which would
    // replace Breeze's own top-k 50 / repetition 1.1. Temperature stays shared
    // (0.9 is Breeze's default too). CFG only acts on instructed takes.
    var breezeTopP: Float = BackendID.breezeSamplingDefaults.topP
    var breezeTopK: Int = BackendID.breezeSamplingDefaults.topK
    var breezeRepetitionPenalty: Float = BackendID.breezeSamplingDefaults.repetitionPenalty
    var breezeCfgScale: Float = BackendID.breezeSamplingDefaults.cfgScale
    /// Identity strength: guidance toward the cloned voice (1 = off).
    var breezeReferenceGuidance: Float = 1
    /// Fixed seed: when locked, every Breeze take samples from `breezeSeed`, so
    /// changing one setting changes only what that setting does.
    var breezeSeedLocked = false
    var breezeSeed: Int = Int.random(in: 1...999_999)

    /// Where `backend`'s Top-p / Top-k / Repetition sliders live. The ONE place
    /// that decides it: the Advanced pane binds through these and the request
    /// builder reads through them, so the values a take uses are always the
    /// ones on screen.
    struct SamplerPaths {
        let topP: ReferenceWritableKeyPath<AppModel, Float>
        let topK: ReferenceWritableKeyPath<AppModel, Int>
        let repetitionPenalty: ReferenceWritableKeyPath<AppModel, Float>
    }
    func samplerPaths(for backend: BackendID) -> SamplerPaths {
        backend == .breezeTTS2
            ? SamplerPaths(topP: \.breezeTopP, topK: \.breezeTopK,
                           repetitionPenalty: \.breezeRepetitionPenalty)
            : SamplerPaths(topP: \.qwenTopP, topK: \.qwenTopK,
                           repetitionPenalty: \.qwenRepetitionPenalty)
    }
    /// The Advanced pane's sliders, routed to the current backend's state.
    var benchTopP: Float {
        get { self[keyPath: samplerPaths(for: backend).topP] }
        set { self[keyPath: samplerPaths(for: backend).topP] = newValue }
    }
    var benchTopK: Int {
        get { self[keyPath: samplerPaths(for: backend).topK] }
        set { self[keyPath: samplerPaths(for: backend).topK] = newValue }
    }
    var benchRepetitionPenalty: Float {
        get { self[keyPath: samplerPaths(for: backend).repetitionPenalty] }
        set { self[keyPath: samplerPaths(for: backend).repetitionPenalty] = newValue }
    }

    // MARK: Voice Foundry (Create Voice) — qwen3-design mints a new voice you then
    // save as a reusable clone reference. Its state is separate from the Studio bench.
    static let defaultAuditionLine =
        "Hi there — I'm trying out a brand-new voice. It should sound natural whether "
        + "I'm calm and thoughtful, or bright and full of energy."
    var foundryDescription = ""                     // qwen3-design instruct / Direction
    var foundryAuditionLine = AppModel.defaultAuditionLine
    var foundryLanguage = "auto"
    var foundryCandidates: [FoundryCandidate] = []
    var foundryGenerating = false
    var foundryBaking = false
    var foundryError: String?
    var lastSavedFoundrySlug: String?               // set on save → drives the bake panel
    /// Which creation path the Create Voice page shows. The sidebar's "+"
    /// jumps straight to `.record` (clone a clip); the Foundry default is
    /// `.describe` (design from text). One page, both paths — no popups.
    var createVoiceSource: CreateVoiceSource = .describe

    enum CreateVoiceSource: Sendable { case describe, record }
    /// When non-nil, the Create Voice page opens in Edit mode for this voice.
    var editingVoiceSlug: String?

    /// What to resume once a pending download/license prompt clears.
    /// `.studioGenerate` re-checks Studio's picker before resuming (see
    /// `resumePendingSynthesisAction`) since it's driven by shared, mutable
    /// picker state the user could change while the prompt was up;
    /// `.chatRegenerate` has no equivalent staleness risk — its target
    /// backend is baked into the action itself, chosen from a per-message
    /// menu, not read from shared state.
    enum PendingSynthesisAction: Equatable {
        case studioGenerate
        case chatRegenerate(conversationID: String, messageID: String, backend: BackendID)
        case foundryGenerate
        case supertonicVoice(slug: String)
        case diaCompatible(slug: String)
        case expressionVariants(baseSlug: String, expressions: [VoiceExpression], baker: BackendID)
    }
    var pendingSynthesisAction: PendingSynthesisAction?

    // Download-on-demand: set when Generate hits a model that isn't downloaded,
    // so the UI can offer to fetch it (instead of a red error). Drives a sheet.
    var downloadPrompt: BackendID?

    // Set when Generate hits a backend that needs a license ack it doesn't have
    // yet — regardless of download state (a backend can be downloaded already
    // but never acknowledged, e.g. if it was fetched via `downloadPrompt` before
    // this gate existed). Drives a sheet distinct from `downloadPrompt`.
    var licensePromptBackend: BackendID?

    // Saved Direction (instruct) descriptions, persisted as JSON in UserDefaults.
    var savedDirections: [DirectionPreset] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(savedDirections) {
                UserDefaults.standard.set(data, forKey: "savedDirections")
            }
        }
    }

    /// Built-in starter descriptions, always available alongside saved ones.
    static let seededDirections: [DirectionPreset] = [
        .init(name: "Excited deep DJ",
              text: "A high-energy radio DJ with a deep, resonant chest voice — booming and warm, "
                  + "fast-paced and hyped, with punchy emphasis and a big confident grin you can hear."),
        .init(name: "Warm late-night host",
              text: "Warm, slightly breathy, unhurried late-night radio host — intimate and calm, "
                  + "with a gentle smile in the voice."),
        .init(name: "Wise old narrator",
              text: "An elderly storyteller, gravelly and slow, with a knowing warmth and "
                  + "deliberate, measured pacing."),
        .init(name: "Hype announcer",
              text: "Explosive arena announcer — huge, punchy and breathless, shouting over the "
                  + "crowd with rising intensity."),
        .init(name: "Soft meditation guide",
              text: "A soft, soothing meditation guide — very calm and slow, low and breathy, "
                  + "with long gentle pauses."),
    ]

    // API request console (shared with the server)
    let apiLog = APILog()

    /// Dialogue mode's own state. Lazy for the same reason `script` is: a
    /// session that never opens Dialogue never builds it.
    @ObservationIgnored lazy var dialogue: DialogueComposer = DialogueComposer(app: self)
    /// Article -> two-host script, feeding the composer above.
    @ObservationIgnored lazy var articleImport: ArticleImportModel = ArticleImportModel(app: self)

    @ObservationIgnored lazy var script: ScriptModel = ScriptModel(
        app: self,
        store: SessionStore(directory: UITestMode.isActive
            ? UITestMode.tempRoot.appendingPathComponent("Session")
            : StoragePaths.appSupport.appendingPathComponent("Session")))

    @ObservationIgnored lazy var chat: ChatController = ChatController(
        app: self,
        store: ChatStore(directory: UITestMode.isActive
            ? UITestMode.tempRoot.appendingPathComponent("Chats")
            : StoragePaths.appSupport.appendingPathComponent("Chats")))

    /// Generated scripts, kept with the article each came from. Beside the
    /// chats rather than inside the audio history: a script is worth keeping
    /// before any audio exists, and often instead of it.
    @ObservationIgnored lazy var scriptHistory: ScriptHistoryStore = ScriptHistoryStore(
        directory: UITestMode.isActive
            ? UITestMode.tempRoot.appendingPathComponent("Scripts")
            : StoragePaths.appSupport.appendingPathComponent("Scripts"))
    /// Bumped when a script is saved or deleted, so the list refreshes.
    var scriptHistoryVersion = 0

    @ObservationIgnored lazy var foundryCandidateStore: FoundryCandidateStore = FoundryCandidateStore(
        directory: UITestMode.isActive
            ? UITestMode.tempRoot.appendingPathComponent("FoundryCandidates")
            : StoragePaths.foundryCandidates,
        cap: foundryCandidateRetentionCap)

    @ObservationIgnored lazy var chatAudioStore: ChatAudioStore = ChatAudioStore(
        directory: UITestMode.isActive
            ? UITestMode.tempRoot.appendingPathComponent("ChatAudio")
            : StoragePaths.chatAudio,
        cap: chatAudioRetentionCap)

    static let emotionOrder: [Emotion] = [.flat, .neutral, .warm, .excited, .hype]

    private var memoryPressureSource: DispatchSourceMemoryPressure?

    init() {
        let defaults = NewsLaunchOptions.defaults
        let uiTest = UITestMode.isActive
        let voicesDir = uiTest ? UITestMode.tempRoot.appendingPathComponent("Voices")
                               : StoragePaths.voices
        let historyDir = uiTest ? UITestMode.tempRoot.appendingPathComponent("History")
                                : StoragePaths.history
        voices = VoiceLibrary(directory: voicesDir)
        // Older libraries kept a voice's takes as sibling folders; move them
        // inside their voice once (the library backs itself up first).
        do {
            try voices.foldLegacyVariants(log: { NSLog("[voices] %@", $0) })
        } catch {
            NSLog("[voices] fold failed: %@", String(describing: error))
        }
        if uiTest {
            for path in UITestMode.importPaths {
                do { try voices.importPack(Data(contentsOf: URL(fileURLWithPath: path))) }
                catch { NSLog("[uitest] import %@ failed: %@", path, String(describing: error)) }
            }
        }
        history = HistoryStore(directory: historyDir)
        let modelRoot = uiTest ? UITestMode.tempRoot.appending(path: "Models") : StoragePaths.models
        downloads = ModelDownloadManager(root: modelRoot, uiTest: uiTest)
        speech = SpeechManager(modelRoot: modelRoot, uiTest: uiTest)
        deviceCapabilities = EngineCapabilities.current()
        // qwen3-design is Creation-only now (it lives in the Voice Foundry, not the
        // Studio picker) — redirect a persisted design backend to a real clone model.
        // Fresh install defaults to kokoro — the only backend that needs
        // neither a license ack nor a cloned/uploaded voice (its 54 preset
        // voicepacks ship in the weights), so onboarding's one download
        // reaches a working Generate with no further decisions.
        let loadedBackend = BackendID.migrating(rawValue: defaults.string(forKey: "defaultBackend") ?? "")
            ?? .kokoro
        // A persisted backend that isn't a Studio speak-engine (qwen3-design is
        // creation-only; dia2 is Dialogue-only, issue #56) would leave the bench
        // pointing at an engine its own picker no longer offers — fall back.
        backend = loadedBackend.surfaces.contains(.studio) ? loadedBackend : .qwen17B
        recentBackends = (defaults.stringArray(forKey: "recentBackends") ?? [])
            .compactMap(BackendID.migrating(rawValue:))
        serverPort = defaults.object(forKey: "serverPort") as? Int ?? 8790
        let lanEnabled = defaults.bool(forKey: "serverLANEnabled")
        var authToken = defaults.string(forKey: "serverAuthToken") ?? ""
        // Self-heal: an install that turned LAN mode on before this branch
        // (commit e20df91a) has serverLANEnabled == true with no persisted
        // token. `didSet` does not fire for assignments inside `init`, so
        // without this the live authToken closure reads nil forever and the
        // LAN-bound server stays silently open. Computed via locals (not
        // `self.serverLANEnabled`/`self.serverAuthToken` reads) because
        // `@Observable` property access requires `self` to be fully
        // initialized first — reading them mid-init is a compile error.
        if lanEnabled && authToken.isEmpty {
            authToken = UUID().uuidString
            defaults.set(authToken, forKey: "serverAuthToken")
        }
        serverLANEnabled = lanEnabled
        serverAuthToken = authToken
        serverDefaultVoice = defaults.string(forKey: "serverDefaultVoice") ?? ""
        serverDefaultModel = defaults.string(forKey: "serverDefaultModel") ?? ""
        serverDefaultLLM = defaults.string(forKey: "serverDefaultLLM") ?? ""
        let enabled = defaults.bool(forKey: "serverEnabled")
        serverEnabled = enabled
        serverEverEnabled = defaults.bool(forKey: "serverEverEnabled") || enabled
        didAcceptCloneConsent = uiTest || defaults.bool(forKey: "didAcceptCloneConsent")
        // Per-backend license acks; migrate the old Fish-only bool so existing
        // users aren't re-prompted for a license they already acknowledged.
        var acked = Set((defaults.stringArray(forKey: "ackedLicenses") ?? [])
            .compactMap(BackendID.init(rawValue:)))
        if defaults.bool(forKey: "didAckFishLicense") { acked.insert(.fishS2Pro) }
        ackedLicenses = acked
        chatLLM = defaults.string(forKey: "chatLLM")
            .flatMap(LLMBackendID.init(rawValue:)) ?? .qwen3_1_7b
        chatAutoSpeak = defaults.object(forKey: "chatAutoSpeak") as? Bool ?? true
        keepModelsResident = defaults.object(forKey: "keepModelsResident") as? Bool ?? true
        // Turbo default: the only engine measured faster than realtime — the
        // bar for gapless chat speech (existing user picks persist).
        chatTTSBackend = BackendID(rawValue: defaults.string(forKey: "chatTTSBackend") ?? "")
            ?? .chatterboxTurbo
        ttsSpeedEMA = defaults.dictionary(forKey: "ttsSpeedEMA") as? [String: Double] ?? [:]
        chatParallelSpeech = defaults.object(forKey: "chatParallelSpeech") as? Bool ?? true
        chatContextTokens = defaults.object(forKey: "chatContextTokens") as? Int ?? 8192
        foundryCandidateRetentionCap = defaults.object(forKey: "foundryCandidateRetentionCap") as? Int ?? 50
        chatAudioRetentionCap = defaults.object(forKey: "chatAudioRetentionCap") as? Int ?? 200
        labModeEnabled = defaults.bool(forKey: "labModeEnabled")
        labClipRetentionCap = defaults.object(forKey: "labClipRetentionCap") as? Int
            ?? LabStore.defaultClipCap
        chatThinking = defaults.bool(forKey: "chatThinking")
        if let data = defaults.data(forKey: "savedDirections"),
           let decoded = try? JSONDecoder().decode([DirectionPreset].self, from: data) {
            savedDirections = decoded
        }

        if uiTest {
            engine = GloamEngine(provider: UITestFakeProvider(),
                                 languageProvider: UITestFakeLanguageProvider())
            chatSpeechEngine = GloamEngine(provider: UITestFakeProvider())
            neuralSpeechEngine = GloamEngine(provider: UITestFakeProvider())
        } else {
            // Cap MLX's Metal buffer-reuse pool. The default is ~0.95x physical
            // RAM, which let a Dia2 take strand ~10 GB of stale scratch and swap
            // it (2026-09-08). 1 GB measured clean — footprint ~4 GB, zero swap,
            // no slowdown. (A Settings-configurable cap is planned.)
            MLXModelProvider.configureMemory(cacheLimitBytes: 1 << 30)
            // Backends with a Precision picker (Qwen, Breeze) live in
            // quant-suffixed folders (e.g. qwen3-0.6b@8bit), others under rawValue.
            let ttsResolver: @Sendable (BackendID) -> String? = { backend in
                // Same rule as ModelDownloadManager.directory(for:) — shared,
                // so the loader can't look in a folder the downloader didn't fill.
                let quantRaw = backend.effectiveQuant(in: .standard)?.rawValue
                let dir = modelRoot.appendingPathComponent(backend.diskFolder(quantRaw: quantRaw))
                // Pocket is a sherpa-onnx layout, not an HF snapshot — no
                // config.json; its own manifest check is the readiness marker.
                if backend == .pocketTTS {
                    return PocketTTS.missingModelFile(in: dir) == nil ? dir.path : nil
                }
                let hasConfig = FileManager.default.fileExists(
                    atPath: dir.appendingPathComponent("config.json").path)
                return hasConfig ? dir.path : nil
            }
            // LuxTTS can run on either runtime (see EngineKit's LuxRuntime).
            // Read the same way qwenQuant is above -- a defaults key, resolved
            // as the provider is built. The ONNX graphs are not downloadable
            // in-app; they are dropped into Models/lux-tts-onnx by hand, which
            // is why the picker reports whether they are there.
            let luxRuntime = LuxRuntime(
                rawValue: UserDefaults.standard.string(forKey: "luxRuntime") ?? "")
                ?? .default
            let luxOnnxDir: @Sendable () -> URL? = {
                modelRoot.appendingPathComponent("lux-tts-onnx")
            }
            engine = GloamEngine(
                provider: MLXModelProvider(modelPathResolver: ttsResolver,
                                           luxRuntime: luxRuntime,
                                           luxOnnxDirResolver: luxOnnxDir),
                languageProvider: MLXLanguageModelProvider(modelDirectoryResolver: { backend in
                    // Mirror ModelDownloadManager.llmDirectory(for:).
                    modelRoot.appendingPathComponent(backend.diskFolder)
                }))
            // Chat speech renders on its OWN engine so TTS inference runs
            // concurrently with the main engine's token decode (verified safe;
            // loads still effectively serialize — the chat TTS loads once, up
            // front). This is what makes spoken replies ~gapless instead of
            // trading 8s of GPU per sentence with the LLM.
            chatSpeechEngine = GloamEngine(
                provider: MLXModelProvider(modelPathResolver: ttsResolver,
                                           luxRuntime: luxRuntime,
                                           luxOnnxDirResolver: luxOnnxDir))
            // The Neural Engine lane of the local API: only ever asked for qwen3-0.6b-ane, which loads from its
            // own model set (QwenANEModelLocation), so the MLX resolvers are never consulted.
            neuralSpeechEngine = GloamEngine(provider: MLXModelProvider(modelPathResolver: ttsResolver))
        }
        // One TTS model resident across BOTH engines: the two engines exist
        // for concurrency (TTS overlapping LLM decode), not so two models can
        // sit in memory — each engine has its own provider, so without this a
        // Studio backend + chat voice would hold two full weight sets.
        ttsResidency = TTSResidencyPolicy(engines: [engine, chatSpeechEngine])
        if !ackedLicenses.isEmpty {
            let engines = [engine, chatSpeechEngine, neuralSpeechEngine]   // see ackLicense
            let acks = ackedLicenses
            Task { for e in engines { for b in acks { await e.acknowledgeLicense(for: b) } } }
        }
        // Every engine's built-in voices exist as ordinary packs, so the sidebar
        // and the synthesis path have one notion of identity between them.
        // Cheap to re-run and it never touches a pack the user has edited, but
        // the version check keeps the usual launch off the filesystem entirely.
        let seededVersion = defaults.integer(forKey: "presetVoicesSeedVersion")
        if uiTest || seededVersion != PresetVoiceCatalog.version {
            PresetVoiceSeeder.seed(into: voices)
            defaults.set(PresetVoiceCatalog.version, forKey: "presetVoicesSeedVersion")
        }
        if !uiTest { installStarterVoices(defaults) }
        // Onboarding needs something selected: with presets as voices, a preset
        // backend no longer speaks without one, so a fresh install would reach a
        // blocked Generate instead of a working one.
        let restored = defaults.string(forKey: "selectedVoiceSlug")
        if let restored, voices.capabilities(restored).supports(backend) {
            selectedVoiceSlug = restored
        } else {
            // The engine's own best-first preset where it has one (kokoro's
            // af_heart is its top-graded voice), else anything it can speak.
            let preferred = backend.controls.presetSpeakers.first.map {
                PresetVoiceCatalog.slug(engine: backend.rawValue, speaker: $0)
            }
            selectedVoiceSlug = preferred.flatMap {
                voices.capabilities($0).supports(backend) ? $0 : nil
            } ?? voices.list().first { voices.capabilities($0.slug).supports(backend) }?.slug
        }
        applyVoiceDirection()   // didSet does not fire in init
        installMemoryPressureHandler()
        // didSet observers don't fire during init — if the server was left on,
        // start it now (this is the whole point of persisting the toggle).
        if serverEnabled { scheduleServerSync() }
        if !uiTest { prewarmNeuralSpeech() }
        foundryCandidates = foundryCandidateStore.list().compactMap { entry -> FoundryCandidate? in
            guard let url = try? foundryCandidateStore.wavURL(entry.id),
                  let wav = try? Data(contentsOf: url) else { return nil }
            return FoundryCandidate(id: entry.id, wavData: wav, sampleRate: entry.sampleRate,
                                     seconds: entry.seconds, wallSeconds: entry.wallSeconds,
                                     description: entry.description, auditionLine: entry.auditionLine,
                                     language: entry.language)
        }
    }

    // MARK: generation

    func generate(takes: Int) async {
        generationError = nil
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            generationError = "Enter some text first."
            return
        }
        // License needed but never acknowledged — regardless of download state,
        // since a backend can already be downloaded (e.g. via the download-prompt
        // path below, before this gate existed) yet still unacknowledged.
        if backend.spec.needsLicenseAck && !didAck(backend) {
            pendingSynthesisAction = .studioGenerate
            licensePromptBackend = backend
            return
        }
        // Model not on disk yet → offer to download it (no red error). The sheet's
        // confirm starts a background download and generates once it's ready.
        if downloads.state(for: backend) != .ready {
            pendingSynthesisAction = .studioGenerate
            downloadPrompt = backend
            return
        }
        isGenerating = true
        defer { isGenerating = false }
        variants = []
        for take in 0..<max(1, takes) {
            do {
                let result = try await synthesizeLine(
                    text: text, voiceSlug: selectedVoiceSlug,
                    emotion: emotion, expression: expression?.rawValue,
                    designing: true, speed: speed)
                let pcm = PCM16.data(from: result.samples)
                let seconds = Double(result.samples.count) / Double(result.sampleRate)
                let wav = WAVEncoder.encode(pcm16: pcm, sampleRate: result.sampleRate)
                variants.append(Variant(
                    label: String(UnicodeScalar(65 + take)!),  // A, B, …
                    wavData: wav, sampleRate: result.sampleRate,
                    seconds: seconds, wallSeconds: result.wallSeconds,
                    historyID: history.list().first.flatMap { $0.text == text ? $0.id : nil }))
            } catch is DiaBakeDeclined {
                return          // "Not now" — no take, no red banner
            } catch let err as AppGenerationError {
                generationError = err.message
                return
            } catch let error as EngineError {
                generationError = describe(error)
                return
            } catch {
                generationError = error.localizedDescription
                return
            }
        }
    }

    /// Confirm the license offered by `licensePromptBackend`: acknowledge it,
    /// then either resume right away (already downloaded) or fall into the
    /// same download-and-auto-resume flow as `confirmDownloadFromPrompt`.
    func confirmLicensePrompt() {
        guard let pending = licensePromptBackend else { return }
        licensePromptBackend = nil
        ackLicense(pending)   // persists and acks it with the engine
        if downloads.state(for: pending) == .ready {
            resumePendingSynthesisAction(matching: pending)
        } else if case .supertonicVoice = pendingSynthesisAction {
            resumePendingSynthesisAction(matching: pending)   // downloads the model itself, showing progress
        } else {
            downloadPrompt = pending
            confirmDownloadFromPrompt()
        }
    }

    func cancelLicensePrompt() {
        licensePromptBackend = nil
        pendingSynthesisAction = nil
    }

    /// Confirm the download offered by `downloadPrompt`: start a background
    /// download (progress shows in the toolbar) and auto-resume once ready.
    func confirmDownloadFromPrompt() {
        guard let pending = downloadPrompt else { return }
        downloadPrompt = nil
        downloads.download(pending)
        Task {
            while true {
                try? await Task.sleep(for: .milliseconds(400))
                switch downloads.state(for: pending) {
                case .ready:
                    resumePendingSynthesisAction(matching: pending)
                    return
                case .failed, .notDownloaded:
                    pendingSynthesisAction = nil
                    return   // user cancelled or download failed; surfaced in Settings
                case .downloading:
                    continue
                }
            }
        }
    }

    func cancelDownloadPrompt() {
        downloadPrompt = nil
        pendingSynthesisAction = nil
    }

    /// Onboarding's "Download Starter Engine": switches to kokoro (the
    /// zero-gate backend — no license ack, no cloned voice needed), starts
    /// the download, and on completion installs one bundled CC0 catalog
    /// voice + prefills the WRITE text so Generate is a single remaining
    /// click. Reuses the same download-completion poll `confirmDownload
    /// FromPrompt` uses, since `ModelDownloadManager` exposes no completion
    /// callback/publisher — only pollable state.
    func downloadStarterEngine() {
        backend = .kokoro
        downloads.download(.kokoro)
        Task {
            while true {
                try? await Task.sleep(for: .milliseconds(400))
                switch downloads.state(for: .kokoro) {
                case .ready:
                    installOnboardingVoice()
                    return
                case .failed, .notDownloaded:
                    return   // user cancelled or the download failed
                case .downloading:
                    continue
                }
            }
        }
    }

    /// Installs the bundled "Ava" catalog voice (ships in-bundle, no
    /// network) so a fresh library isn't empty, and prefills the WRITE
    /// field if the user hasn't typed anything yet.
    private func installOnboardingVoice() {
        if voices.list().isEmpty,
           let url = Bundle.main.url(forResource: "catalog", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let catalog = try? JSONDecoder().decode([CatalogVoice].self, from: data),
           let starter = catalog.first(where: { $0.id == "jl-ava" }) {
            let manager = VoiceCatalogManager()
            manager.install(starter, into: voices, transcriber: speech.makeTranscriber())
            // install() is fire-and-forget (spawns its own Task); poll its
            // published state so the sidebar refresh (voicesVersion) lands
            // only once the bundled clips are actually on disk.
            Task {
                while true {
                    switch manager.state(for: starter, installedSlugs: Set(voices.list().map(\.slug))) {
                    case .installed, .failed:
                        voicesVersion += 1
                        return
                    default:
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
            }
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = "Welcome to Gloam Voice Studio. This line was generated on this Mac."
        }
    }

    /// Dispatches whatever action was waiting on a download/license prompt
    /// that just cleared for `pending`. `.studioGenerate` preserves the
    /// pre-existing staleness guard (only resumes if Studio's picker still
    /// points at `pending` — the user could have changed it while the
    /// prompt was up); `.chatRegenerate` always resumes, since its target
    /// backend was chosen explicitly and can't have gone stale the same way.
    private func resumePendingSynthesisAction(matching pending: BackendID) {
        let action = pendingSynthesisAction
        pendingSynthesisAction = nil
        switch action {
        case .studioGenerate:
            if backend == pending { Task { await self.generate(takes: 1) } }
        case .chatRegenerate(let conversationID, let messageID, let backend):
            Task { await self.chat.resumeRegenerate(
                conversationID: conversationID, messageID: messageID, backend: backend) }
        case .foundryGenerate:
            Task { await self.generateFoundryCandidate() }
        case .supertonicVoice(let slug):
            makeSupertonicVoice(slug: slug)
        case .diaCompatible(let slug):
            Task { if let failure = await self.makeDiaCompatible(slug: slug) { self.generationError = failure } }
        case .expressionVariants(let baseSlug, let expressions, let baker):
            Task { await self.bakeExpressionVariants(baseSlug: baseSlug, expressions: expressions, baker: baker) }
        case nil:
            break
        }
    }

    // MARK: Direction presets

    /// Save the current Direction text under `name` (replacing any same-named entry).
    func saveDirection(named name: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = instruct.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !text.isEmpty else { return }
        if let i = savedDirections.firstIndex(where: { $0.name == trimmedName }) {
            savedDirections[i].text = text
        } else {
            savedDirections.append(DirectionPreset(name: trimmedName, text: text))
        }
    }

    // MARK: voice Direction

    /// The voice Direction `applyVoiceDirection` last wrote into the Direct
    /// pane. Picking another voice clears it only while it is still exactly
    /// what was written — anything the user typed is theirs and stays.
    @ObservationIgnored private var appliedVoiceDirection: VoiceDirection?

    /// The selected voice's own Direction on the current engine, if it has one.
    var selectedVoiceDirection: VoiceDirection? {
        _ = voicesVersion   // read from disk; save/clear bump this to refresh views
        return selectedVoiceSlug.flatMap { voices.direction(for: $0, engine: backend.rawValue) }
    }

    /// Whether this engine keeps a per-voice Direction (Breeze does).
    var canSaveVoiceDirection: Bool {
        selectedVoiceSlug != nil && VoiceLibrary.directionEngines.contains(backend.rawValue)
    }

    /// True when the Direct pane still holds the selected voice's Direction.
    var directionIsVoiceDefault: Bool {
        guard let d = selectedVoiceDirection else { return false }
        return instruct.trimmingCharacters(in: .whitespacesAndNewlines) == d.instruct
            && (backend != .breezeTTS2 || breezeCfgScale == cfg(d))
    }

    /// Fills the Direct pane with the selected voice's Direction on this
    /// engine. Visible and editable, never applied behind the user's back:
    /// it only lands in an empty Direction (or one this method wrote).
    func applyVoiceDirection() {
        let previous = appliedVoiceDirection
        let untouched = instruct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || instruct == previous?.instruct
        guard untouched else { return }
        if let d = selectedVoiceDirection {
            instruct = d.instruct
            if backend == .breezeTTS2 { breezeCfgScale = cfg(d) }
            appliedVoiceDirection = d
        } else if let previous {
            instruct = ""
            if backend == .breezeTTS2, breezeCfgScale == cfg(previous) {
                breezeCfgScale = BackendID.breezeSamplingDefaults.cfgScale
            }
            appliedVoiceDirection = nil
        }
    }

    /// Saves the current Direction (and Breeze's CFG) as the selected voice's
    /// default on this engine. Written to the base voice, so every take and
    /// longer reference of it inherits it — unless the selected one already
    /// carries its own, which is then what gets updated.
    func saveDirectionAsVoiceDefault() {
        guard let slug = selectedVoiceSlug else { return }
        let text = instruct.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canSaveVoiceDirection, let meta = try? voices.meta(slug) else { return }
        let target = voices.hasOwnDirection(slug, engine: backend.rawValue) ? slug : (meta.variantOf ?? slug)
        let d = VoiceDirection(instruct: text,
                               cfgScale: backend == .breezeTTS2 ? Double(breezeCfgScale) : nil)
        do {
            try voices.setDirection(target, engine: backend.rawValue, d)
            instruct = text
            appliedVoiceDirection = d
            voicesVersion += 1
        } catch {
            generationError = "Couldn't save the voice's Direction: \(error.localizedDescription)"
        }
    }

    /// Removes the selected voice's default Direction on this engine.
    func clearVoiceDirection() {
        guard let slug = selectedVoiceSlug, let meta = try? voices.meta(slug) else { return }
        let target = voices.hasOwnDirection(slug, engine: backend.rawValue) ? slug : (meta.variantOf ?? slug)
        do {
            try voices.setDirection(target, engine: backend.rawValue, nil)
        } catch {
            generationError = "Couldn't remove the voice's Direction: \(error.localizedDescription)"
            return
        }
        // Untouched, the pane still holds what was just removed. Left there it
        // would read as typed text: kept over the next voice's own default and
        // sent with every chat reply.
        if let applied = appliedVoiceDirection, instruct == applied.instruct {
            instruct = ""
            if backend == .breezeTTS2, breezeCfgScale == cfg(applied) {
                breezeCfgScale = BackendID.breezeSamplingDefaults.cfgScale
            }
        }
        appliedVoiceDirection = nil
        voicesVersion += 1
    }

    private func cfg(_ d: VoiceDirection) -> Float {
        d.cfgScale.map(Float.init) ?? BackendID.breezeSamplingDefaults.cfgScale
    }

    func deleteSavedDirection(_ preset: DirectionPreset) {
        savedDirections.removeAll { $0.id == preset.id }
    }

    /// Default delivery-knob values = the Qwen3-TTS model's own generation defaults
    /// (temperature 0.9, top-p 1.0, top-k 0 = off, repetition 1.05) — i.e. the stock
    /// delivery used when no overrides are sent. exaggeration 0.5 is Chatterbox neutral.
    static let knobDefaults = (temperature: Float(0.9), exaggeration: Float(0.5),
                               cfgWeight: Float(0.5),
                               topP: Float(1.0), topK: 0, repetitionPenalty: Float(1.05),
                               // LuxTTS — same defaults as the upstream Python API.
                               luxNumSteps: 4, luxGuidanceScale: Float(3.0),
                               luxTShift: Float(0.5), luxReturnSmooth: true)

    /// Restore the Advanced fine-tune sliders to their defaults.
    func resetGenerationSettings() {
        resetDeliveryKnobs()
        emotion = .neutral
        speed = 1
        instruct = ""
        language = "auto"
        expression = nil
    }

    func resetDeliveryKnobs() {
        temperatureOverride = Self.knobDefaults.temperature
        exaggerationOverride = Self.knobDefaults.exaggeration
        cfgWeight = Self.knobDefaults.cfgWeight
        qwenTopP = Self.knobDefaults.topP
        qwenTopK = Self.knobDefaults.topK
        qwenRepetitionPenalty = Self.knobDefaults.repetitionPenalty
        luxNumSteps = Self.knobDefaults.luxNumSteps
        luxGuidanceScale = Self.knobDefaults.luxGuidanceScale
        luxTShift = Self.knobDefaults.luxTShift
        luxReturnSmooth = Self.knobDefaults.luxReturnSmooth
        breezeTopP = BackendID.breezeSamplingDefaults.topP
        breezeTopK = BackendID.breezeSamplingDefaults.topK
        breezeRepetitionPenalty = BackendID.breezeSamplingDefaults.repetitionPenalty
        breezeCfgScale = BackendID.breezeSamplingDefaults.cfgScale
        breezeReferenceGuidance = 1
        breezeSeedLocked = false
    }

    // MARK: model residency

    func refreshEngineStatus() async {
        // A Neural Engine model sits in its own engine (shared with the API lane), so it reads as the Studio's
        // loaded model only while it is the selected one; it never displaces a GPU model's status otherwise.
        let neural = await neuralSpeechEngine.loadedBackend()
        loadedBackend = neural != nil && neural == backend ? neural : await engine.loadedBackend()
        loadedChatTTS = await chatSpeechEngine.loadedBackend()
        loadedLLM = await engine.loadedLLM()
        let footprints = await engine.measuredFootprints()
            .merging(await chatSpeechEngine.measuredFootprints()) { a, _ in a }
            .merging(await neuralSpeechEngine.measuredFootprints()) { a, _ in a }
        measuredGB = footprints.mapValues { Double($0) / 1_073_741_824 }
        // Residency DRIVES selection: what is in memory is what is selected,
        // so a picker can never name a model that isn't loaded. Without this
        // the two drift apart in ordinary use -- picking an undownloaded
        // backend, or switching chatLLM (which loads lazily, on first send) --
        // and the toolbar reads as if two models were resident when only the
        // old one ever is.
        //
        // Guarded on inequality because both didSets rebuild the API server,
        // and Swift fires didSet even when the value is unchanged.
        //
        // Only STUDIO speak-backends drive the bench selection. Non-studio
        // engines get loaded for their own screens and must NOT hijack Studio:
        // qwen3-design (Create Voice) and dia2 (Dialogue only, issue #56) —
        // loading dia2 for the Dialogue tab used to set `backend = .dia2`, which
        // left the Studio bench showing dia2's tags/controls and generating a
        // single-speaker dia2 take (a wrong-voice render). The `.studio` surface
        // is the one source of truth; init performs the same carve-out.
        if let resident = residentTTS, resident.surfaces.contains(.studio),
           resident != backend {
            backend = resident
        }
        if let llm = loadedLLM, llm != chatLLM { chatLLM = llm }
        memGB = MemoryFootprint.currentGB()
    }

    /// Evict the resident chat LLM (Unload button in the chat inspector).
    func unloadChatLLM() async {
        await engine.unloadLLM()
        await refreshEngineStatus()
    }

    func loadModel(_ backend: BackendID) async {
        guard downloads.state(for: backend) == .ready, !modelOpInFlight else { return }
        if backend.spec.needsLicenseAck && !didAck(backend) {
            licensePromptBackend = backend
            return
        }
        modelOpInFlight = true
        loadingBackend = backend
        defer { modelOpInFlight = false; loadingBackend = nil }
        let target = speechEngine(for: backend, default: engine)
        do {
            try await workGate.withPermit(owner: .studio, operation: "load speech model") {
                if backend.speechFamily == .gpu { await self.ttsResidency.willUse(target) }
                try await target.preload(backend: backend)
            }
        }
        catch { generationError = describeAny(error) }
        await refreshEngineStatus()
    }

    /// The engine `backend` renders on from the Studio and chat: the API's Neural Engine lane for a Neural
    /// Engine backend — one loaded Core ML model shared with the API (and its prewarm), serialized by that
    /// engine's task chain, rendering beside GPU work — else `fallback`.
    func speechEngine(for backend: BackendID, default fallback: GloamEngine) -> GloamEngine {
        backend.speechFamily == .neuralEngine ? neuralSpeechEngine : fallback
    }

    /// Load the chat LLM into residency now, rather than waiting for the first
    /// reply to do it implicitly -- so the picker's dot means something and the
    /// cost can be measured.
    func loadChatLLM(_ backend: LLMBackendID) async {
        guard downloads.state(for: backend) == .ready, !modelOpInFlight else { return }
        modelOpInFlight = true
        defer { modelOpInFlight = false }
        chatLLM = backend
        do { try await Self.preloadChatModel(backend, engine: engine, gate: workGate) }
        catch { generationError = describeAny(error) }
        await refreshEngineStatus()
    }

    nonisolated static func preloadChatModel(
        _ backend: LLMBackendID, engine: GloamEngine, gate: AppWorkGate
    ) async throws {
        try await gate.withPermit(owner: .chat, operation: "load chat model") {
            try await engine.preloadLLM(backend: backend)
        }
    }

    func unloadModel() async {
        guard !isGenerating else { return }
        await engine.unload()
        await refreshEngineStatus()
    }

    /// Single door for editing a voice: a rename re-slugs, so this carries the
    /// dependents — acted emotion variants move with the voice, and chat
    /// conversations re-point — plus selection/edit-state bookkeeping.
    /// Renaming through `voices.update` directly orphans all of those.
    @discardableResult
    func updateVoice(_ slug: String, name: String? = nil,
                     refText: String? = nil, refWav: Data? = nil) throws -> VoiceMeta {
        // Takes live inside the voice's folder and move with it.
        let meta = try voices.update(slug, name: name, refText: refText, refWav: refWav)
        if meta.slug != slug {
            chat.voiceRenamed(from: slug, to: meta.slug)
            if selectedVoiceSlug == slug { selectedVoiceSlug = meta.slug }
            if editingVoiceSlug == slug { editingVoiceSlug = meta.slug }
            if supertonicMaking?.slug == slug { supertonicMaking?.slug = meta.slug }
        }
        voicesVersion += 1
        return meta
    }

    /// Install `.gvoice` packs from disk, returning a per-pack failure list.
    ///
    /// Shared by every door a pack can arrive through: the sidebar's file
    /// importer, the empty state's, and files handed to us by Launch Services
    /// (double-click, Open With, an AirDrop the user accepted). Those doors
    /// differ in one way that matters — a URL from an `NSOpenPanel` is
    /// security-scoped and one from Launch Services is not, and
    /// `startAccessingSecurityScopedResource` returns false for the latter.
    /// Treating that false as "no access" would silently skip exactly the
    /// AirDrop case, so it only gates the balancing `stop` call.
    @discardableResult
    func importPacks(from urls: [URL]) -> [String] {
        var failures: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do { _ = try GVoice.import(try Data(contentsOf: url), into: voices) }
            catch { failures.append("\(url.lastPathComponent): \(describeAny(error))") }
        }
        voicesVersion += 1
        return failures
    }

    /// Shared engine path used by single-line mode and script mode.
    /// Throws AppGenerationError for precondition failures so callers show
    /// the same messages the single-line flow does.
    /// `interleaved: true` routes through the engine's interleaved path so a
    /// chat sentence can synthesize in the GPU-idle gaps of an active LLM
    /// stream (identical to the normal path when no stream is active).
    /// `backendOverride`/`engineOverride` let chat render with its own voice
    /// engine on the second (parallel) GloamEngine.
    /// `designing`: the caller is the Studio bench, the one place a backend
    /// that designs from a Direction may run with no voice (see the guard).
    func synthesizeLine(text: String, voiceSlug: String?, emotion: Emotion,
                        expression: String? = nil, designing: Bool = false,
                        speed: Float, recordHistory: Bool = true,
                        interleaved: Bool = false,
                        backendOverride: BackendID? = nil,
                        engineOverride: GloamEngine? = nil,
                        workOwner: WorkOwner = .studio, languageOverride: String? = nil) async throws -> SynthesisResult {
        let line = try await prepareLine(
            text: text, voiceSlug: voiceSlug, emotion: emotion, expression: expression,
            designing: designing, speed: speed,
            backendOverride: backendOverride, engineOverride: engineOverride, languageOverride: languageOverride)
        let backend = line.backend, engine = line.engine, request = line.request
        let resolvedVoice = line.resolvedVoice
        // Must precede queuing work on `engine` (see TTSResidencyPolicy's
        // deadlock-safety contract). Not for the Neural Engine lane: the policy
        // keeps one GPU model resident, and the ANE model is not one.
        let raw = try await workGate.withPermit(owner: workOwner, operation: "synthesize line") {
            if backend.speechFamily == .gpu { await self.ttsResidency.willUse(engine) }
            if interleaved {
                return try await engine.synthesizeInterleaved(backend: backend, request: request)
            }
            return try await engine.synthesize(backend: backend, request: request)
        }
        return await finishLine(raw, text: text, backend: backend, emotion: emotion,
                              resolvedVoice: resolvedVoice, recordHistory: recordHistory)
    }

    /// The streaming counterpart of `synthesizeLine` (chat on a backend that
    /// streams): the same voice resolution and request, rendered through the
    /// engine's streaming entry point (`synthesizeStream`, or
    /// `synthesizeStreamInterleaved` when `interleaved`), so audio can play
    /// from the first chunk. No peak normalize — it needs the whole take — so
    /// the caller applies only `gainDb`, the voice's trim, exactly as the API's
    /// streamed `/v1/audio/speech` does. `talkSession` continues one
    /// performance across calls (qwen3-0.6b-ane; see `SynthesisRequest.talkSession`).
    func streamLine(text: String, voiceSlug: String?, emotion: Emotion = .neutral,
                    interleaved: Bool = false,
                    backendOverride: BackendID? = nil,
                    engineOverride: GloamEngine? = nil,
                    firstChunkFrames: Int? = nil,
                    talkSession: String? = nil) async throws
        -> (chunks: AsyncThrowingStream<SynthesisChunk, Error>, gainDb: Double)
    {
        let line = try await prepareLine(
            text: text, voiceSlug: voiceSlug, emotion: emotion, expression: nil,
            designing: false, speed: 1.0,
            backendOverride: backendOverride, engineOverride: engineOverride)
        var request = line.request
        request.firstChunkFrames = firstChunkFrames
        request.talkSession = talkSession
        let streamRequest = request
        let backend = line.backend, engine = line.engine
        let (chunks, continuation) = AsyncThrowingStream<SynthesisChunk, Error>.makeStream()
        let producer = Task { [workGate, ttsResidency] in
            do {
                try await workGate.withPermit(owner: .chat, operation: "stream speech") {
                    if backend.speechFamily == .gpu { await ttsResidency.willUse(engine) }
                    let source = interleaved
                        ? await engine.synthesizeStreamInterleaved(backend: backend, request: streamRequest)
                        : await engine.synthesizeStream(backend: backend, request: streamRequest)
                    for try await chunk in source { continuation.yield(chunk) }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in producer.cancel() }
        return (chunks, line.resolvedVoice.map { voices.gainDb(for: $0) } ?? 0)
    }

    private struct PreparedLine {
        let backend: BackendID
        let engine: GloamEngine
        let request: SynthesisRequest
        let resolvedVoice: String?
    }

    /// Everything `synthesizeLine` settles before it renders: the engine, the
    /// preconditions, the voice and the request.
    private func prepareLine(text: String, voiceSlug: String?, emotion: Emotion,
                             expression: String?, designing: Bool, speed: Float,
                             backendOverride: BackendID?,
                             engineOverride: GloamEngine?,
                             languageOverride: String? = nil) async throws -> PreparedLine {
        let backend = backendOverride ?? self.backend
        let engine = speechEngine(for: backend, default: engineOverride ?? self.engine)
        guard downloads.state(for: backend) == .ready else {
            throw AppGenerationError(
                message: "Download the \(backend.rawValue) model in Settings → Models first.")
        }
        if backend.spec.needsLicenseAck && !didAck(backend) {
            licensePromptBackend = backend
            throw AppGenerationError(message: "Accept the \(backend.rawValue) license, then try again.")
        }
        let controls = backend.controls
        // The Direction pane, unless it only holds the Studio voice's own
        // default: that belongs to THAT voice, so a chat reply or Script line
        // in another voice gets its own voice's default (or none) instead of
        // Benson's accent. Text the user typed applies to every caller.
        let lineDirection: (instruct: String, cfg: Float) = {
            guard directionIsVoiceDefault,
                  voiceSlug != selectedVoiceSlug || backend != self.backend
            else { return (instruct, breezeCfgScale) }
            let own = voiceSlug.flatMap { voices.direction(for: $0, engine: backend.rawValue) }
            return (own?.instruct ?? "", own.map(cfg) ?? BackendID.breezeSamplingDefaults.cfgScale)
        }()
        // Never speak as somebody else. Without this the planner quietly drops
        // the reference audio for a non-cloning backend and falls through to a
        // house preset, so picking "Wizard" on supertonic used to produce a
        // perfectly good take — in a stranger's voice, labelled Wizard, in the
        // sidebar, the pack bar and history alike. The API route closed this
        // hole in 2026-08 (APIRouter's "silence about it is worse than a failed
        // request"); this is the same rule for the app.
        if let slug = voiceSlug {
            guard voices.capabilities(slug).supports(backend) else {
                let name = (try? voices.meta(slug).name) ?? slug
                throw AppGenerationError(
                    message: "\(backend.displayName) can't speak “\(name)”. "
                        + "Switch engine, or pick a voice it can render.")
            }
        } else if !controls.presetSpeakers.isEmpty {
            // Preset backends used to need no selection because they defaulted
            // to a house voice. Now every preset is a voice, so there is no such
            // thing as "no voice picked" that still speaks.
            throw AppGenerationError(
                message: "Pick a voice — \(backend.rawValue)'s presets are in the sidebar.")
        } else if backend.designsFromDirection {
            // Designing from a Direction (Breeze, no voice) invents a new
            // speaker per call. That is the point on the Studio bench, where
            // each take is auditioned; in chat (a call per sentence) or Script
            // (a call per line) it would be a different person every time —
            // and with no Direction it would be nobody anyone asked for.
            guard designing else {
                throw AppGenerationError(
                    message: "Pick a voice for \(backend.rawValue) — designing from a Direction "
                        + "makes a new speaker every time, so it's only offered on the Studio bench.")
            }
            guard !instruct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AppGenerationError(
                    message: "Write a Direction to design a voice, or pick one to clone.")
            }
        }
        var refPath: String?
        var refText: String?
        var resolvedVoice: String?
        // Fish (.inlineMarker) renders emotion from the live [marker] while cloning
        // the voice's natural take — so no acted take is chosen for it (that path
        // is for the variant-clip backends).
        let resolveEmotion: Emotion = backend.emotionMechanism == .inlineMarker ? .neutral : emotion
        // The line's language: the Language control, or on Auto the text's own
        // (a confident guess on 3+ words). It picks the take below and, on Auto,
        // tells Qwen a non-English line's language.
        let language = languageOverride ?? self.language
        let lineLanguage = LineLanguage.of(text, picker: language)
        // How this voice renders on this backend: baked style tensors in the
        // pack, or the name of a preset the engine already ships. The chosen
        // take first; `rendition` itself falls back take → base.
        let rendition: VoiceRendition? = voiceSlug.flatMap { slug in
            let take = voices.chooseTake(of: slug, language: lineLanguage, style: resolveEmotion.rawValue)
            return voices.rendition(take?.slug ?? slug, engine: backend.rawValue)
        }
        let styleURL: URL? = { if case .style(let u)? = rendition { return u }; return nil }()
        let presetSpeaker: String? = {
            if case .builtinSpeaker(let s)? = rendition { return s }; return nil
        }()
        // `.directed` (Breeze) phrases the emotion into its instruction — unless
        // the chosen take already performs it. Same rule as the API's
        // `usedVariant`: never direct a performance twice.
        var requestEmotion = emotion
        if let slug = voiceSlug {
            // The take for this line's language × style (docs/gvoice-format.md,
            // "Choosing a take"): Benson's `es-excited` for a Spanish line with
            // Excited picked, `excited` for an English one. A take picked
            // directly (the popover lists takes) is not a voice and renders as given.
            let chosen = voices.chooseRecordedTake(of: slug, language: lineLanguage,
                                                   style: resolveEmotion.rawValue)
            let found: (meta: VoiceMeta, refURL: URL)?
            if let chosen { found = chosen.refURL.map { (chosen.meta, $0) } }
            else { found = try? voices.get(slug) }
            if let chosen {
                let line = "\(slug) → \(chosen.choice.slug) (step \(chosen.choice.step.rawValue), "
                    + "language \(lineLanguage ?? "unknown") [picker \(language)], "
                    + "style \(resolveEmotion.rawValue), \(backend.rawValue))"
                NSLog("[take] %@", line)
            }
            if let found {
                refPath = found.refURL.path
                refText = found.meta.refText.isEmpty ? nil : found.meta.refText
                resolvedVoice = found.meta.slug
                // An acted take — chosen for the style, or picked directly —
                // already performs its emotion.
                if backend.emotionMechanism == .directed
                    && ((chosen?.choice.carriesStyle ?? false) || found.meta.isTake && chosen == nil) {
                    requestEmotion = .neutral
                }
            } else if rendition == nil {
                // A rendition-only pack (no ref.wav) is fine when this backend
                // has a style to render or a preset name to speak as; otherwise
                // the voice is unusable.
                throw AppGenerationError(message: "Voice '\(slug)' is missing.")
            } else {
                // Rendition-only: still the identity that spoke, so takes,
                // history and the loudness trim name it rather than nothing.
                resolvedVoice = slug
            }
        }
        if backend.spec.needsRefAudio && refPath == nil {
            throw AppGenerationError(
                message: "This backend needs a voice — pick or create one in the sidebar.")
        }
        // Dia2 speaks from a word-aligned prefix, never from `refAudioPath` —
        // and only the app can build one (it owns the transcriber). Alignment is
        // cached per voice in the pack, so this is a one-off cost per voice, not
        // per line.
        //
        // Failure throws rather than degrading. The script view can fall back to
        // an unconditioned pass because each take carries a `note` saying whose
        // voice is missing; a bench take has nowhere to put that, so an
        // unconditioned pass here would be a stranger's voice filed under the
        // selected voice's name — the same substitution the guard above refuses.
        var dialoguePrefix: DialoguePrefix?
        if backend.surfaces.contains(.dialogue), let slug = resolvedVoice {
            // First use of this voice with Dia: offer to bake it in (record a
            // reference if it's a preset, fetch Whisper if needed, align) and
            // stop quietly if the answer is no. Baked voices skip straight past.
            guard try await ensureDiaReady(slug: slug) else { throw DiaBakeDeclined() }
            do {
                dialoguePrefix = try await self.dialoguePrefix(
                    for: slug, aligner: makeDiaAligner(),
                    rate: Double(backend.spec.defaultSampleRate))
            } catch {
                let name = (try? voices.meta(slug).name) ?? slug
                throw AppGenerationError(
                    message: "Couldn't align “\(name)” for \(backend.rawValue): "
                        + "\(describeAny(error))")
            }
        }
        let sampler = samplerPaths(for: backend)
        let request = SynthesisRequest(
            text: text, refAudioPath: refPath, refText: refText,
            emotion: requestEmotion,
            emotionMarker: backend.emotionMechanism == .directed ? expression : nil,
            speed: speed,
            temperatureOverride: controls.knobs.temperature != nil ? temperatureOverride : nil,
            exaggerationOverride: controls.knobs.exaggeration != nil ? exaggerationOverride : nil,
            cfgWeight: controls.knobs.cfgWeight != nil ? cfgWeight : nil,
            instruct: controls.instruct != .none ? lineDirection.instruct : nil,
            // Straight from the pack. No `contains` check and no best-first
            // fallback: the gate above already established this backend can
            // speak this voice, so a mismatch here would be a bug worth hearing
            // about (RequestPlanner's speakerRequired) rather than papering over.
            speaker: controls.presetSpeakers.isEmpty ? nil : presetSpeaker,
            styleURL: styleURL,
            language: controls.language
                ? LineLanguage.engineLanguage(picker: language, detected: lineLanguage) : nil,
            topP: controls.knobs.topP == nil ? nil : self[keyPath: sampler.topP],
            topK: controls.knobs.topK == nil ? nil : self[keyPath: sampler.topK],
            repetitionPenalty: controls.knobs.repetitionPenalty == nil ? nil
                : self[keyPath: sampler.repetitionPenalty],
            numStepsOverride: controls.knobs.numSteps != nil ? luxNumSteps : nil,
            guidanceScaleOverride: controls.knobs.guidanceScale != nil ? luxGuidanceScale : nil,
            tShiftOverride: controls.knobs.tShift != nil ? luxTShift : nil,
            returnSmoothOverride: controls.knobs.returnSmooth != nil ? luxReturnSmooth : nil,
            // Breeze's CFG slider. Dia2 also declares the knob, but its slider
            // lives in the Dialogue composer, so the bench leaves it alone.
            cfgScaleOverride: backend == .breezeTTS2 ? lineDirection.cfg : nil,
            referenceGuidanceOverride: backend == .breezeTTS2 ? breezeReferenceGuidance : nil,
            seed: backend == .breezeTTS2 && breezeSeedLocked ? UInt64(breezeSeed) : nil,
            dialoguePrefix: dialoguePrefix)
        return PreparedLine(backend: backend, engine: engine, request: request,
                            resolvedVoice: resolvedVoice)
    }

    /// Loudness and history for a finished `synthesizeLine` render.
    private func finishLine(_ raw: SynthesisResult, text: String, backend: BackendID,
                            emotion: Emotion, resolvedVoice: String?,
                            recordHistory: Bool) async -> SynthesisResult {
        recordTTSSpeed(backend: backend,
                       audioSeconds: Double(raw.samples.count) / Double(raw.sampleRate),
                       wallSeconds: raw.wallSeconds)
        // Even out loudness: Fish output peaks at ~6–9% full-scale vs Chatterbox's
        // ~95%, so without this Fish takes sound much quieter. Normalize once here
        // so history, A/B variants, and script takes all stay consistent.
        // Then the voice's own trim, on top. The standard makes every reference
        // MEASURE the same; this carries the part measurement can't settle, so
        // it goes AFTER the peak normalize above — applied before it, the
        // normalize would simply erase it.
        let trimmed = AudioAssembler.applyGain(
            floats: AudioAssembler.normalizePeak(floats: raw.samples),
            db: resolvedVoice.map { voices.gainDb(for: $0) } ?? 0)
        let result = SynthesisResult(samples: trimmed,
            sampleRate: raw.sampleRate, wallSeconds: raw.wallSeconds)
        await refreshEngineStatus()   // synthesis loads implicitly
        if recordHistory {
            do {
                try history.save(
                    pcm: PCM16.data(from: result.samples), sampleRate: result.sampleRate,
                    text: text, backend: backend.rawValue, voice: resolvedVoice,
                    emotion: emotion.rawValue, wallMs: Int(result.wallSeconds * 1000))
            } catch {
                AppLog.history.error(
                    "history save failed: \(String(describing: error), privacy: .public)")
            }
        }
        return result
    }

    // MARK: - Dialogue scenes

    /// The word aligner Dia2 prefixes are built from — ALWAYS Whisper.
    ///
    /// This used to read `speech.makeTranscriber()`, i.e. the user's dictation
    /// engine preference, which defaults to Apple. Apple's recognizer does not
    /// expose word timings, so `Transcriber`'s protocol default threw and every
    /// Dia2 generate died on "This transcriber does not provide word-level
    /// timings" — a message about an implementation detail, for a setting the
    /// user never connected to Dia2. Word timings are a Dia2 requirement, not a
    /// dictation preference, so this path names Whisper itself; dictation keeps
    /// its own choice (see `SpeechManager.makeTranscriber`).
    ///
    /// Returns an aligner that reports the missing model rather than throwing
    /// here, so the non-throwing callers still have something to hand on. The
    /// interactive paths call `ensureDiaReady` first and never reach that.
    func makeDiaAligner() -> any WordAligning {
        // UI-test mode has no downloaded model; the fake provides timings.
        if UITestMode.isActive { return WhisperWordAligner(transcriber: FakeTranscriber()) }
        guard let folder = speech.wordTimingModelFolder else {
            return Dia2Aligner.unavailable(variant: speech.whisperVariant)
        }
        return Dia2Aligner.make(modelFolder: folder)
    }

    /// Renders the whole script as Dia2 scenes: consecutive lines grouped into
    /// at most two voices each, one pass and one take per scene.
    ///
    /// A voice with no recorded reference does not fail the scene — the prefix
    /// is simply dropped and the take says so, because an unconditioned Dia2
    /// pass is still a usable read.
    func generateDialogueScenes() async {
        guard backend == .dia2 else {
            script.setStatus(script.session.lines.map(\.id),
                             .failed("Scenes need the dia2 engine."))
            return
        }
        guard downloads.state(for: backend) == .ready else {
            script.setStatus(script.session.lines.map(\.id),
                             .failed("Download the dia2 model in Settings → Models first."))
            return
        }
        guard !script.isBatchRunning else { return }
        script.isBatchRunning = true
        defer { script.isBatchRunning = false }

        let lines = script.dialogueLines
        let scenes = DialoguePlanner.scenes(for: lines)
        guard !scenes.isEmpty else { return }
        let aligner = makeDiaAligner()
        let rate = Double(backend.spec.defaultSampleRate)

        for scene in scenes {
            let ids = scene.lines.map { script.session.lines[$0].id }
            script.setStatus(ids, .generating)
            do {
                var notes: [String] = []
                var prefixes: [DialoguePrefix?] = []
                for slug in scene.voices {
                    do {
                        prefixes.append(
                            try await dialoguePrefix(for: slug, aligner: aligner, rate: rate))
                    } catch {
                        prefixes.append(nil)
                        let name = (try? voices.meta(slug).name) ?? slug
                        notes.append("\(name) generated without its voice: \(describeAny(error))")
                    }
                }
                // Dia2 cannot condition speaker 2 alone, so a missing first
                // prefix drops the second too rather than misassigning it.
                if case .some(nil) = prefixes.first {
                    prefixes = Array(repeating: nil, count: prefixes.count)
                }

                let turns = scene.lines.map { index -> DialogueTurn in
                    let line = script.session.lines[index]
                    let slug = line.voiceSlug ?? selectedVoiceSlug
                    let speaker = slug.flatMap { scene.voices.firstIndex(of: $0) }.map { $0 + 1 } ?? 1
                    return DialogueTurn(speaker: speaker, text: line.text)
                }
                let text = try DialoguePlanner.script(
                    for: DialogueRequest(turns: turns, voices: scene.voices.map { $0 }),
                    knownTags: [])

                let started = Date()
                let providerRequest = ProviderDialogueRequest(script: text, prefixes: prefixes)
                let sceneBackend = backend
                let chunk = try await workGate.withPermit(owner: .studio, operation: "dialogue scene") {
                    await self.ttsResidency.willUse(self.engine)
                    return try await self.engine.synthesizeDialogue(
                        backend: sceneBackend, request: providerRequest)
                }
                let wall = Date().timeIntervalSince(started)
                recordTTSSpeed(backend: backend,
                               audioSeconds: Double(chunk.samples.count) / rate,
                               wallSeconds: wall)
                try script.appendSceneTake(
                    lineID: ids[0],
                    samples: AudioAssembler.normalizePeak(floats: chunk.samples),
                    sampleRate: backend.spec.defaultSampleRate, wallSeconds: wall,
                    voices: scene.voices,
                    words: chunk.words.map {
                        ScriptWordTiming(text: $0.text, start: $0.start, end: $0.end)
                    },
                    note: notes.isEmpty ? nil : notes.joined(separator: " "))
                script.setStatus(ids, .idle)
            } catch {
                script.setStatus(ids, .failed(describeAny(error)))
            }
        }
        await refreshEngineStatus()
    }

    /// The chat voice's conditioning clip, capped so Dia2's two-minute context
    /// keeps room for the reply itself. Returns nil rather than throwing: an
    /// unconditioned reply is still a reply.
    func dia2ChatPrefix(for slug: String) async -> DialoguePrefix? {
        let rate = Double(BackendID.dia2.spec.defaultSampleRate)
        guard let prefix = try? await dialoguePrefix(for: slug, aligner: makeDiaAligner(),
                                                     rate: rate)
        else { return nil }
        return ChatPrefixBudget.trim(prefix.words, samples: prefix.samples,
                                     sampleRate: Int(rate), maxSeconds: 15)
    }

    /// One speaker's conditioning clip: the pack's reference decoded at Mimi's
    /// rate, with the cached word timings that tell Dia2 when each word lands.
    func dialoguePrefix(for slug: String, aligner: any WordAligning,
                        rate: Double) async throws -> DialoguePrefix {
        let words = try await Dia2Alignment.resolve(slug, in: voices, using: aligner)
        guard let refURL = try Dia2Alignment.referenceURL(slug, in: voices) else {
            throw Dia2AlignmentError.noReferenceAudio(slug)
        }
        let samples = try RefAudioCombiner.decodeMono(try Data(contentsOf: refURL),
                                                      sampleRate: rate)
        return DialoguePrefix(samples: samples,
                              words: words.map {
                                  AlignedWordTiming(text: $0.w, start: $0.start, end: $0.end)
                              })
    }

    // MARK: - Make Dia-compatible

    /// The slug currently being upgraded for Dialogue, or nil. Drives the
    /// menu item's disabled state — the work loads a TTS model, so it is
    /// minutes, not milliseconds, and must not look like nothing happened.
    var diaUpgradeSlug: String?

    /// What a preset voice says to become its own Dia2 reference.
    ///
    /// Longer than `bakeCarrierLine` and plainly worded on purpose. This clip is
    /// consumed twice: Dia2 conditions on it (more speech = more identity), and
    /// WhisperKit re-transcribes it for the word timings that make it a prefix
    /// (see `WhisperWordAligner.align`, which ignores the transcript we already
    /// know and recognises from scratch). Ordinary words, no names, no numbers,
    /// so the recognition is boring and the timings land where they should.
    static let dia2CarrierLine =
        "Here is a short sample of my voice, read at an even pace. "
        + "I am speaking clearly so that every word can be picked out later."

    /// A voice that isn't Dia-ready yet, and what making it ready will involve.
    /// Non-nil while the confirmation is on screen.
    struct DiaBakeOffer: Identifiable, Equatable {
        var id: String { slug }
        let slug: String
        let voiceName: String
        /// The voice has no reference clip (a preset): one gets recorded with
        /// its own engine before anything can be aligned.
        let needsReference: Bool
        /// The Whisper model has to be downloaded first.
        let needsWhisperDownload: Bool
    }
    var diaBakeOffer: DiaBakeOffer?
    /// Progress line while a bake runs, nil when idle.
    var diaBakeStatus: String?
    @ObservationIgnored private var diaBakeAnswer: CheckedContinuation<Bool, Never>?

    /// Make `slug` usable as a Dia2 speaker, asking first — once per voice.
    ///
    /// Alignment is minutes of Whisper (and a download, if the model isn't
    /// there), which is not something to start behind a spinner because someone
    /// picked a voice. So the first time a voice is used with Dia, this offers
    /// to bake it in; afterwards the pack carries `engines/dia2/alignment.json`
    /// and this returns immediately and silently, forever.
    ///
    /// Returns false when the user declined: the caller aborts, quietly.
    func ensureDiaReady(slug: String) async throws -> Bool {
        let readiness = Dia2Alignment.readiness(of: slug, in: voices)
        guard readiness != .baked else { return true }
        // A second offer while one is already up would clobber the stored
        // continuation and strand the first caller.
        guard diaBakeOffer == nil, diaBakeAnswer == nil else { return false }

        let needsWhisper = !UITestMode.isActive && speech.wordTimingModelFolder == nil
        let name = (try? voices.meta(slug).name) ?? slug
        let offer = DiaBakeOffer(slug: slug, voiceName: name,
                                 needsReference: readiness == .needsReference,
                                 needsWhisperDownload: needsWhisper)
        guard await askDiaBake(offer) else { return false }

        diaBakeStatus = "Preparing “\(name)” for Dia…"
        defer { diaBakeStatus = nil }
        // The model has to be on disk before either step below: the reference
        // synthesis warms the prefix, which aligns.
        if needsWhisper, await !downloadWhisperForDia() { return false }
        if readiness == .needsReference {
            diaBakeStatus = "Recording a reference clip for “\(name)”…"
            if let failure = await makeDiaCompatible(slug: slug) {
                throw AppGenerationError(message: failure)
            }
        }
        diaBakeStatus = "Analyzing “\(name)”…"
        do {
            _ = try await dialoguePrefix(for: slug, aligner: makeDiaAligner(),
                                         rate: Double(BackendID.dia2.spec.defaultSampleRate))
        } catch {
            // A genuine failure (decode, a broken model) still deserves a real
            // error — just one that names the voice and the step.
            throw AppGenerationError(
                message: "Couldn't work out word timings for “\(name)”: \(describeAny(error))")
        }
        voicesVersion += 1
        return true
    }

    /// Show the offer and wait for the answer.
    private func askDiaBake(_ offer: DiaBakeOffer) async -> Bool {
        if UITestMode.isActive { return true }
        diaBakeOffer = offer
        return await withCheckedContinuation { continuation in
            diaBakeAnswer = continuation
        }
    }

    /// The confirmation's answer, from the sheet in `ContentView`.
    func answerDiaBake(_ confirmed: Bool) {
        diaBakeOffer = nil
        let answer = diaBakeAnswer
        diaBakeAnswer = nil
        answer?.resume(returning: confirmed)
    }

    /// Fetch the Whisper model as part of a bake, reporting progress in
    /// `diaBakeStatus`. False = the download was cancelled (abort quietly);
    /// throws only on a real failure.
    private func downloadWhisperForDia() async -> Bool {
        let variant = speech.whisperVariant
        let models = speech.whisperModels
        models.download(variant)
        while true {
            switch models.state(for: variant) {
            case .ready:
                return true
            case .failed(let why):
                diaBakeStatus = nil
                diaError = "Couldn't download the Whisper speech model: \(why)"
                return false
            case .downloading(let fraction):
                diaBakeStatus = "Downloading the speech model… \(Int(fraction * 100))%"
            case .notDownloaded:
                // download() sets .downloading synchronously, so this is a
                // cancel that landed between polls.
                return false
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// A real failure from a bake — shown once, dismissable. Declines never
    /// set this.
    var diaError: String?

    /// Give a preset voice the reference clip Dialogue needs, by having the
    /// voice's OWN engine speak a carrier line.
    ///
    /// Preset packs (Kokoro, SuperTonic, Qwen CustomVoice) are a speaker name and
    /// nothing else — no audio — so `VoiceCapabilities.supports(.dia2)` is false
    /// and Dia2 has nothing to condition on. Synthesizing the missing clip is the
    /// whole upgrade.
    ///
    /// The clip is filed at `engines/dia2/ref.wav`, not at the pack root: it is a
    /// Dia2 conditioning aid, not a recording of a person. A root `ref.wav` would
    /// advertise the preset as cloneable on every cloning backend and would take
    /// the pack out of the bundled set (`PresetVoiceSeeder.isBundled`).
    ///
    /// Returns nil on success, else a message for the caller to show.
    func makeDiaCompatible(slug: String) async -> String? {
        guard diaUpgradeSlug == nil else { return nil }
        guard !voiceCapabilities(slug).supports(.dia2) else { return nil }
        guard let meta = try? voices.meta(slug) else { return "Voice '\(slug)' is missing." }
        guard let (source, rendition) = presetRendition(for: slug) else {
            return "“\(meta.name)” has no engine of its own to record with. "
                + "Import or record a reference clip for it instead."
        }
        if source.spec.needsLicenseAck && !didAck(source) {
            pendingSynthesisAction = .diaCompatible(slug: slug)
            licensePromptBackend = source
            return "Accept the \(source.rawValue) license, then try again."
        }
        guard downloads.state(for: source) == .ready else {
            if case .notDownloaded = downloads.state(for: source) { downloads.download(source) }
            return "Downloading \(source.rawValue) to record with — try again once it's ready."
        }

        diaUpgradeSlug = slug
        defer { diaUpgradeSlug = nil }
        do {
            var request = SynthesisRequest(text: Self.dia2CarrierLine)
            switch rendition {
            case .builtinSpeaker(let speaker): request.speaker = speaker
            case .style(let url): request.styleURL = url
            }
            let finalRequest = request
            // Must precede queuing work on `engine` (TTSResidencyPolicy's
            // deadlock-safety contract). This swaps the resident model to the
            // preset's engine — including out of Dia2, which is fine: the
            // upgrade is preparation for Dialogue, not part of a pass.
            let raw = try await workGate.withPermit(owner: .studio, operation: "prepare dialogue voice") {
                let target = await self.speechEngine(for: source, default: self.engine)
                if source.speechFamily == .gpu { await self.ttsResidency.willUse(target) }
                return try await target.synthesize(backend: source, request: finalRequest)
            }
            let samples = AudioAssembler.normalizePeak(floats: raw.samples)
            let wav = WAVEncoder.encode(pcm16: PCM16.data(from: samples),
                                        sampleRate: raw.sampleRate)
            try voices.writeEngineAsset(slug, engine: Dia2Alignment.engineID,
                                        file: "ref.wav", data: wav)
            voicesVersion += 1
            await refreshEngineStatus()
        } catch {
            return "Couldn't record a reference for “\(meta.name)”: \(describeAny(error))"
        }
        // Pay the alignment cost here rather than at the first Dialogue pick:
        // it loads WhisperKit, and the user is already waiting on this action.
        // A failure is not fatal — the clip exists, so the pick will simply
        // align then, and report it there if it fails again.
        _ = try? await dialoguePrefix(for: slug, aligner: makeDiaAligner(),
                                      rate: Double(BackendID.dia2.spec.defaultSampleRate))
        return nil
    }

    // MARK: - SuperTonic voices

    /// A SuperTonic voice being made: which one, what's happening, how far along.
    struct SupertonicMaking: Equatable {
        var slug: String
        var note: String
        var fraction: Double?
        /// When learning began, to estimate what's left.
        var learningSince: Date?

        /// "about 40 seconds left", once there's enough progress to go on.
        var remaining: String? {
            guard let learningSince, let fraction, fraction > 0.07 else { return nil }
            let left = Date().timeIntervalSince(learningSince) * (1 - fraction) / fraction
            return left > 75 ? "about \(Int((left / 60).rounded(.up))) minutes left"
                : left > 8 ? "about \(Int((left / 10).rounded(.up)) * 10) seconds left" : "almost done"
        }
    }
    /// How the last one ended, until someone sees it. Making runs in the background, so the toolbar
    /// says when it's done.
    struct SupertonicNotice: Equatable { var slug: String; var ready: Bool }
    var supertonicNotice: SupertonicNotice?
    private(set) var supertonicMaking: SupertonicMaking?
    @ObservationIgnored private var supertonicTask: Task<Void, Never>?
    /// Why the last attempt failed, and for which voice.
    private(set) var supertonicError: (slug: String, message: String)?

    /// The voice's own baked SuperTonic style, not one inherited from its base take.
    func supertonicStyleURL(_ slug: String) -> URL? {
        voices.renditionStyleURL(slug, engine: BackendID.supertonic.rawValue)
    }

    func cancelSupertonicVoice() { supertonicTask?.cancel() }

    /// Fit a SuperTonic voice to `slug`'s recording and store it in the voice, so every SuperTonic
    /// engine can speak it. Downloads what's missing first.
    func makeSupertonicVoice(slug: String) {
        guard supertonicMaking == nil else { return }
        supertonicError = nil
        supertonicNotice = nil
        guard didAck(.supertonic) else {
            pendingSynthesisAction = .supertonicVoice(slug: slug)
            licensePromptBackend = .supertonic
            return
        }
        supertonicMaking = SupertonicMaking(slug: slug, note: "Getting ready…")
        supertonicTask = Task {
            defer { supertonicMaking = nil; supertonicTask = nil }
            do { try await runSupertonicVoice(slug: slug) }
            catch is CancellationError {}
            catch {
                let current = supertonicMaking?.slug ?? slug
                supertonicError = (current, describeAny(error))
                supertonicNotice = SupertonicNotice(slug: current, ready: false)
            }
        }
    }

    private func runSupertonicVoice(slug: String) async throws {
        let (meta, _) = try voices.get(slug)
        let (refURL, refText) = try voices.supertonicRecording(slug)
        guard let language = SupertonicVoiceMaker.language(for: meta.language) else {
            throw AppGenerationError(message: "SuperTonic doesn't speak this voice's language.")
        }
        try await downloadSupertonicIfNeeded()
        let models = StoragePaths.models
        if !SupertonicVoiceMaker.encoderReady(in: models) {
            supertonicMaking?.note = "Downloading the voice encoder…"
            try await downloadHFSnapshot(
                repo: SupertonicVoiceMaker.encoderRepo, to: SupertonicVoiceMaker.encoderFolder(in: models)
            ) { part in Task { @MainActor in self.supertonicMaking?.fraction = part } }
        }
        try Task.checkCancellation()
        supertonicMaking?.note = "Listening to the recording…"
        supertonicMaking?.fraction = nil
        let pieces = try await supertonicPieces(refURL: refURL, transcript: refText, language: language)
        let modelDirectory = downloads.directory(for: .supertonic)
        supertonicMaking?.note = "Waiting for the current job…"
        let style = try await workGate.withPermit(owner: .studio, operation: "make SuperTonic voice") {
            await MainActor.run {
                self.supertonicMaking?.note = "Learning the voice…"
                self.supertonicMaking?.fraction = 0
                self.supertonicMaking?.learningSince = Date()
            }
            return try await SupertonicVoiceMaker.makeStyle(
                audioURL: refURL, pieces: pieces, language: language,
                modelDirectory: modelDirectory, models: models
            ) { part in Task { @MainActor in self.supertonicMaking?.fraction = part } }
        }
        try Task.checkCancellation()
        let current = supertonicMaking?.slug ?? slug   // it may have been renamed meanwhile
        try voices.writeEngineAsset(current, engine: BackendID.supertonic.rawValue, file: "style.json", data: style)
        supertonicNotice = SupertonicNotice(slug: current, ready: true)
        voicesVersion += 1
    }

    /// The voices that ship in the app (the iPhone app's set), unpacked once, off the main thread.
    private func installStarterVoices(_ defaults: UserDefaults) {
        let packs = Bundle.main.urls(forResourcesWithExtension: "gvoice", subdirectory: nil) ?? []
        let seeded = Set(defaults.stringArray(forKey: "starterVoicesSeeded") ?? [])
        guard packs.contains(where: { !seeded.contains($0.deletingPathExtension().lastPathComponent) }) else { return }
        let library = voices
        Task {
            let settled = await Task.detached(priority: .utility) {
                StarterVoices.install(packs: packs, into: library, seeded: seeded)
            }.value
            defaults.set(settled.sorted(), forKey: "starterVoicesSeeded")
            voicesVersion += 1
        }
    }

    private func downloadSupertonicIfNeeded() async throws {
        if downloads.state(for: .supertonic) == .ready { return }
        if case .downloading = downloads.state(for: .supertonic) {} else { downloads.download(.supertonic) }
        supertonicMaking?.note = "Downloading SuperTonic…"
        while true {
            try await Task.sleep(for: .milliseconds(400))
            switch downloads.state(for: .supertonic) {
            case .ready: return
            case .downloading(let progress): supertonicMaking?.fraction = progress
            case .failed(let message): throw AppGenerationError(message: "SuperTonic didn't download: \(message)")
            case .notDownloaded: throw CancellationError()
            }
        }
    }

    /// Sentences cut at Whisper's word times when its model is here; otherwise the whole clip with
    /// the voice's own transcript, which works but teaches it less about how lines end.
    private func supertonicPieces(
        refURL: URL, transcript: String, language: String
    ) async throws -> [SupertonicVoiceMaker.Piece] {
        let file = try AVAudioFile(forReading: refURL)
        let seconds = Double(file.length) / file.processingFormat.sampleRate
        guard seconds >= VoiceFitClips.minimumSeconds else {
            throw AppGenerationError(message: String(
                format: "This recording is %.0f seconds. SuperTonic needs at least %.0f, and 20 to 40 works best.",
                seconds, VoiceFitClips.minimumSeconds))
        }
        if let folder = speech.wordTimingModelFolder {
            let words = try await WhisperTranscriber(modelFolder: folder, gpuOnly: true)
                .transcribeWords(audioURL: refURL, languageHint: language)
                .map { AlignedWord(w: $0.text, start: $0.start, end: $0.end) }
            let pieces = VoiceFitClips.pieces(words)
            if !pieces.isEmpty { return pieces.map { .init(start: $0.start, end: $0.end, text: $0.text) } }
        }
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, seconds <= 30 else {
            throw AppGenerationError(message: text.isEmpty
                ? "Add a transcript of the recording first."
                : "Download a Whisper model in Settings → Speech first: a recording this long has to be cut into sentences.")
        }
        return [.init(start: 0, end: seconds, text: text)]
    }

    /// One spoken line in the finished voice, as WAV data.
    func supertonicSample(slug: String) async throws -> Data {
        guard let style = supertonicStyleURL(slug) else { throw AppGenerationError(message: "No SuperTonic voice yet.") }
        let raw = try await workGate.withPermit(owner: .studio, operation: "SuperTonic sample") {
            await self.ttsResidency.willUse(self.engine)
            return try await self.engine.synthesize(
                backend: .supertonic, request: SynthesisRequest(text: Self.bakeCarrierLine, styleURL: style))
        }
        await refreshEngineStatus()
        return WAVEncoder.encode(
            pcm16: PCM16.data(from: AudioAssembler.normalizePeak(floats: raw.samples)), sampleRate: raw.sampleRate)
    }

    /// The engine that can speak `slug` from what the pack carries, and how.
    ///
    /// Preset packs bind to exactly one engine, so the first match is the
    /// answer. Dia2 is skipped for the obvious reason (it is what we are
    /// recording FOR) and qwen3-design because it mints voices rather than
    /// speaking stored ones.
    private func presetRendition(for slug: String) -> (BackendID, VoiceRendition)? {
        for backend in BackendID.allCases where backend != .dia2 && backend != .qwenDesign {
            if let rendition = voices.rendition(slug, engine: backend.rawValue) {
                return (backend, rendition)
            }
        }
        return nil
    }

    // MARK: - Voice Foundry

    /// Generate one qwen3-design candidate speaking the audition line and prepend it
    /// to the candidate list. Each call is a genuinely different voice — that's the
    /// point: design has no stable identity, so you audition several and pick one.
    func generateFoundryCandidate() async {
        foundryError = nil
        let designBackend = BackendID.qwenDesign
        let instruct = foundryDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruct.isEmpty else { foundryError = "Describe the voice first."; return }
        let line = foundryAuditionLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { foundryError = "Add an audition line for the voice to speak."; return }
        // Model not on disk yet (or still downloading, or a prior attempt
        // failed) → offer to download it, same as Studio's `generate()`. The
        // sheet's confirm starts a background download and generates once
        // it's ready — no red error for what's just an unfinished download.
        if downloads.state(for: designBackend) != .ready {
            pendingSynthesisAction = .foundryGenerate
            downloadPrompt = designBackend
            return
        }
        foundryGenerating = true
        defer { foundryGenerating = false }
        do {
            let request = SynthesisRequest(
                text: line, emotion: .neutral, instruct: instruct,
                language: foundryLanguage == "auto" ? nil : foundryLanguage)
            let raw = try await workGate.withPermit(owner: .studio, operation: "design voice") {
                await self.ttsResidency.willUse(self.engine)
                return try await self.engine.synthesize(backend: designBackend, request: request)
            }
            let samples = AudioAssembler.normalizePeak(floats: raw.samples)
            let wav = WAVEncoder.encode(pcm16: PCM16.data(from: samples), sampleRate: raw.sampleRate)
            let seconds = Double(samples.count) / Double(raw.sampleRate)
            let resolvedLanguage = foundryLanguage == "auto" ? nil : foundryLanguage
            let entry = try foundryCandidateStore.save(
                wav: wav, description: instruct, auditionLine: line, language: resolvedLanguage,
                sampleRate: raw.sampleRate, seconds: seconds, wallSeconds: raw.wallSeconds)
            foundryCandidates.insert(
                FoundryCandidate(id: entry.id, wavData: wav, sampleRate: raw.sampleRate,
                                  seconds: seconds, wallSeconds: raw.wallSeconds,
                                  description: instruct, auditionLine: line, language: resolvedLanguage),
                at: 0)
            if foundryCandidates.count > foundryCandidateRetentionCap {
                foundryCandidates.removeLast(foundryCandidates.count - foundryCandidateRetentionCap)
            }
            await refreshEngineStatus()
        } catch {
            foundryError = describeAny(error)
        }
    }

    /// Save a candidate as a Library voice: its audio becomes ref.wav and the exact
    /// audition line becomes refText, so it clones cleanly. Throws on slug collision.
    /// Uses the candidate's OWN audition line (not the possibly-since-edited live
    /// field) so saving an older candidate still matches what it actually said.
    @discardableResult
    func saveFoundryVoice(_ candidate: FoundryCandidate, name: String) throws -> VoiceMeta {
        let meta = try voices.save(name: name, refWav: candidate.wavData, refText: candidate.auditionLine)
        voicesVersion += 1
        selectedVoiceSlug = meta.slug
        lastSavedFoundrySlug = meta.slug
        return meta
    }

    /// Neutral carrier line spoken by every baked emotion variant. Deliberately
    /// distinct from any voice's reference transcript: cloning a voice while
    /// generating its own transcript makes Fish reproduce the neutral reference
    /// delivery and swamps the `[marker]` (proven in Phase 0). A different line lets
    /// the emotion actually render.
    static let bakeCarrierLine =
        "Let me read you a short line so you can hear how this voice sounds."

    /// Bake acted expression variants of a saved voice by cloning its base clip
    /// through Fish with each emotion's inline `[marker]` — Fish's real emotion
    /// mechanism (temperature/exaggeration produce near-identical takes) — or
    /// through Breeze, which directs the clone with the expression phrased as an
    /// instruction. Saved as `<slug>-<expression>` so any backend can clone the
    /// acted performance.
    func bakeExpressionVariants(baseSlug: String, expressions: [VoiceExpression],
                                baker: BackendID) async {
        foundryError = nil
        guard let (meta, refURL) = try? voices.get(baseSlug) else {
            foundryError = "Base voice '\(baseSlug)' is missing."; return
        }
        if baker.spec.needsLicenseAck && !didAck(baker) {
            pendingSynthesisAction = .expressionVariants(baseSlug: baseSlug, expressions: expressions, baker: baker)
            licensePromptBackend = baker
            return
        }
        guard downloads.state(for: baker) == .ready else {
            if case .notDownloaded = downloads.state(for: baker) { downloads.download(baker) }
            foundryError = "Downloading \(baker.rawValue) to generate with — try again once it's ready."
            return
        }
        if baker.needsRefText && meta.refText.isEmpty {
            foundryError = "\(baker.rawValue) clones from the voice's transcript too — "
                + "add one to “\(meta.name)” first."
            return
        }
        foundryBaking = true
        loadedBackend = baker   // reflect the baker as resident while it renders
        defer { foundryBaking = false }
        let text = Self.bakeCarrierLine
        let baseRefText = meta.refText.isEmpty ? nil : meta.refText
        // Breeze bakes over the voice's own Direction, so an acted take keeps
        // the fix it needs to sound like itself (Benson's accent). Other
        // engines clone from the take afterwards, so whatever is missing here
        // is missing for good.
        let ownDirection = baker.emotionMechanism == .directed
            ? voices.direction(for: baseSlug, engine: baker.rawValue) : nil
        for expr in expressions {
            do {
                // Fish renders the emotion from a leading [marker] (a control, not
                // spoken) — injected by the planner from `emotionMarker`. We clone the
                // base voice (refURL/baseRefText) but SPEAK the neutral carrier line,
                // so the marker isn't swamped by the reference's own delivery.
                // Chatterbox has no markers, so fall back to its exaggeration
                // intensity — cruder, but works for users who can't run Fish.
                // Breeze (.directed) takes the same named expression; the planner
                // phrases it into a direction over the cloned base voice.
                let takesExpression = baker.emotionMechanism == .inlineMarker
                    || baker.emotionMechanism == .directed
                let request: SynthesisRequest = takesExpression
                    ? SynthesisRequest(text: text, refAudioPath: refURL.path,
                                       refText: baseRefText, emotionMarker: expr.rawValue,
                                       instruct: ownDirection?.instruct,
                                       cfgScaleOverride: ownDirection?.cfgScale.map(Float.init))
                    : SynthesisRequest(text: text, refAudioPath: refURL.path,
                                       refText: baseRefText,
                                       exaggerationOverride: expr.chatterboxExaggeration)
                let bakeEngine = speechEngine(for: baker, default: engine)
                let raw = try await workGate.withPermit(owner: .studio, operation: "bake expression") {
                    if baker.speechFamily == .gpu { await self.ttsResidency.willUse(bakeEngine) }
                    return try await bakeEngine.synthesize(backend: baker, request: request)
                }
                let samples = AudioAssembler.normalizePeak(floats: raw.samples)
                let wav = WAVEncoder.encode(pcm16: PCM16.data(from: samples), sampleRate: raw.sampleRate)
                try voices.saveAt(slug: "\(baseSlug)-\(expr.rawValue)",
                                  name: "\(meta.name) (\(expr.label))", refWav: wav, refText: text,
                                  provenance: VoiceLibrary.takeProvenance(origin: "generated",
                                                                          engine: baker.rawValue),
                                  variantOf: baseSlug)
                await refreshEngineStatus()   // model resident now — update the RAM chip
            } catch {
                foundryError = "Generation failed for \(expr.label): \(describeAny(error))"
                break
            }
        }
        voicesVersion += 1
        await refreshEngineStatus()   // the baker is resident — confirm loadedBackend + memGB
    }

    func describeAny(_ error: Error) -> String {
        if let appError = error as? AppGenerationError { return appError.message }
        // Reachable only from the callers that don't special-case a decline
        // (chat, the script batch); the bench returns before this.
        if error is DiaBakeDeclined {
            return "This voice isn't baked for Dia yet — bake it in when asked, "
                + "or from its ⋯ menu in the voice sidebar."
        }
        if let engineError = error as? EngineError { return describe(engineError) }
        return "\(error)"
    }

    private func describe(_ error: EngineError) -> String {
        switch error {
        case .licenseAckRequired(let backend):
            licensePromptBackend = backend
            return "Accept the \(backend.rawValue) license, then try again."
        case .refAudioRequired:
            return "This model needs a reference voice."
        case .generationFailed(_, let message):
            return "Generation failed: \(message)"
        case .invalidSpeed(let s):
            return "Invalid speed \(s)."
        case .instructRequired:
            return "This model needs a Direction (instruct)."
        case .speakerRequired:
            return "Pick a preset speaker for this model."
        case .languageProviderUnavailable:
            return "The model is still loading — try again in a moment."
        case .modelNotInstalled(let backend, let detail):
            return "\(backend.rawValue) is not installed: \(detail)"
        }
    }

    // MARK: server

    /// Serializes server rebuilds: didSet triggers (serverEnabled, chatLLM) can
    /// fire while a previous stop/start is suspended; chaining prevents two
    /// LocalAPIServers from interleaving and leaking a bound instance.
    private func scheduleServerSync() {
        let previous = serverSync
        serverSync = Task { [weak self] in
            await previous?.value
            await self?.performServerSync()
        }
    }

    /// The LLM `/v1/chat/completions` falls back to when a request names no
    /// model: the explicit Settings pick if it's on disk, else the Chat tab's
    /// model if it's on disk, else nil (the route 503s with a clear message).
    func resolvedServerDefaultLLM() -> LLMBackendID? {
        if let explicit = LLMBackendID(rawValue: serverDefaultLLM),
           downloads.state(for: explicit) == .ready {
            return explicit
        }
        return downloads.state(for: chatLLM) == .ready ? chatLLM : nil
    }

    /// Deps are immutable — rebuilt fresh by every caller so defaultLLM/
    /// defaultBackend stay current at start time.
    private func makeDependencies() -> APIDependencies {
        APIDependencies(
            engine: engine, voices: voices, defaultBackend: backend,
            defaultLLM: resolvedServerDefaultLLM(),
            log: apiLog,
            modelWorkPermit: workGate,
            neuralEngine: neuralSpeechEngine,
            // Live reads (not captured values): the Settings pickers take
            // effect on the next request without rebuilding the server.
            defaultVoice: { UserDefaults.standard.string(forKey: "serverDefaultVoice") ?? "" },
            defaultModel: { UserDefaults.standard.string(forKey: "serverDefaultModel") ?? "" },
            // Only require a token while LAN mode is actually on — loopback-only
            // stays no-auth. Live read so flipping the toggle applies without a
            // server restart (the toggle already reschedules a sync on its own,
            // but a stale server between the flip and the sync completing must
            // not accept unauthenticated LAN traffic either).
            authToken: {
                UserDefaults.standard.bool(forKey: "serverLANEnabled")
                    ? UserDefaults.standard.string(forKey: "serverAuthToken")
                    : nil
            },
            // Native SpeechKit STT, wired to the same engine the RECORD
            // button uses. Closures hop to the main actor on demand.
            transcribe: { [speech] wav, hint in
                let transcriber = await speech.makeTranscriber()
                let fallback = await speech.effectiveLanguageHint
                return try await transcriber
                    .transcribe(wavData: wav, languageHint: hint ?? fallback).text
            },
            listen: { [speech, listenService] maxSeconds, silenceSeconds, language in
                try await listenService.listen(speech: speech, maxSeconds: maxSeconds,
                                               silenceSeconds: silenceSeconds, language: language)
            },
            // Server synthesis renders on the main engine — hand off TTS
            // residency exactly like the in-app render paths do.
            prepareTTS: { [ttsResidency, engine] in
                await ttsResidency.willUse(engine)
            },
            // Dia2 prefixes need word timings, which only Whisper provides —
            // never the dictation engine (see `makeDiaAligner`). No offer to
            // bake here: an HTTP caller has nobody to ask, so an un-baked voice
            // aligns on demand and a missing model comes back as a clear error.
            makeAligner: { [weak self] in
                await self?.makeDiaAligner()
                    ?? Dia2Aligner.unavailable(variant: WhisperModelCatalog.defaultVariant)
            },
            // The Lab shelf the tab observes, so an agent's lab_put_clip over
            // MCP lands in the same in-process store the UI is showing — and
            // only while Lab is on: nil is what makes the toggle a real gate
            // on the MCP/HTTP surface, not just on the tab.
            lab: labModeEnabled ? LabStore.shared : nil)
    }

    /// Loads the Neural Engine voice in the background and prepares the voice the API will most likely be asked
    /// for (the server's default voice, else the selected one), so the first `qwen3-0.6b-ane` / `qwen3-1.7b-ane`
    /// request does not pay the ~44 s of Core ML load, voice preparation and first-call compilation. The build it
    /// warms is the selected backend when that is a Qwen Neural Engine one; the headless server falls back to the
    /// 0.6B, else the 1.7B (whichever has an installed set). Does nothing when the model
    /// set is not installed, when the `prewarmNeuralSpeech` default is off, or while a warm-up is already running.
    /// Low priority, off the main actor, cancelled by `shutdownForExit`; its wall time is logged (category prewarm).
    /// The Neural Engine backend to warm: the selected one if its set is installed, else the first installed one.
    /// `anyInstalled` is for the headless server, where nobody is waiting on another engine. In the app only the
    /// selected engine is worth it: warming holds the work gate, so loading a model nobody picked used to keep the
    /// first line waiting for minutes.
    func neuralPrewarmBackend(anyInstalled: Bool = false) -> BackendID? {
        let order = [backend].filter(\.isQwenANE) + (anyInstalled ? [BackendID.qwen06BANE, .qwen17BANE] : [])
        return order.first { QwenANEModelSet.of($0).flatMap { try? $0.resolve() } != nil }
    }

    func prewarmNeuralSpeech(anyInstalled: Bool = false) {
        guard neuralPrewarm == nil,
              UserDefaults.standard.object(forKey: "prewarmNeuralSpeech") as? Bool ?? true,
              let warmBackend = neuralPrewarmBackend(anyInstalled: anyInstalled) else { return }
        let candidates = [serverDefaultVoice, selectedVoiceSlug ?? ""].filter { !$0.isEmpty }
        let voices = voices, neural = neuralSpeechEngine
        neuralPrewarm = Task.detached(priority: .background) { [weak self, workGate] in
            let start = Date()
            var request = SynthesisRequest(text: "Ready.", emotion: .neutral, speed: 1.0)
            var slug: String? = nil
            for candidate in candidates {
                if let found = try? voices.get(candidate), !found.meta.refText.isEmpty {
                    request.refAudioPath = found.refURL.path; request.refText = found.meta.refText
                    slug = candidate
                    break
                }
            }
            do {
                try await Self.warmNeuralSpeech(
                    warmBackend, request: request, engine: neural, gate: workGate)
                AppLog.prewarm.log("neural speech ready in \(String(format: "%.1f", Date().timeIntervalSince(start)), privacy: .public)s (voice \(slug ?? "none", privacy: .public))")
            } catch is CancellationError {
                AppLog.prewarm.log("neural speech warm-up cancelled")
            } catch {
                AppLog.prewarm.error("neural speech warm-up failed: \(String(describing: error), privacy: .public)")
            }
            await MainActor.run { self?.neuralPrewarm = nil }
        }
    }

    nonisolated static func warmNeuralSpeech(
        _ backend: BackendID, request: SynthesisRequest, engine: GloamEngine, gate: AppWorkGate
    ) async throws {
        _ = try await gate.withPermit(owner: .studio, operation: "warm neural speech") {
            try await engine.warm(backend: backend, request: request)
        }
    }

    private func performServerSync() async {
        if serverEnabled {
            await server?.stop()
            server = nil
            let newServer = LocalAPIServer(deps: makeDependencies())
            do {
                try await newServer.start(port: serverPort,
                                          host: serverLANEnabled ? "0.0.0.0" : "127.0.0.1")
                server = newServer
                serverError = nil
                prewarmNeuralSpeech()
            } catch {
                server = nil
                serverError = error.localizedDescription
            }
        } else {
            await server?.stop()
            server = nil
            serverError = nil
        }
    }

    /// `--serve` headless entry point: starts the API server directly on the
    /// given port, bypassing the persisted `serverEnabled`/`serverPort`
    /// settings entirely so a one-off headless `--port` never leaks into the
    /// next normal GUI launch.
    func startHeadlessServer(port: Int) async {
        let newServer = LocalAPIServer(deps: makeDependencies())
        do {
            try await newServer.start(port: port)
            server = newServer
            serverError = nil
            prewarmNeuralSpeech(anyInstalled: true)
        } catch {
            server = nil
            serverError = error.localizedDescription
        }
    }

    /// Stops producers, waits for queued accelerator work, then releases the
    /// models. Both the GUI termination handshake and headless signals use
    /// this path so process teardown never races an in-flight Metal command.
    func shutdownForExit() async {
        news?.maker?.shutdown()
        news?.player?.unload()
        chat.stop()
        neuralPrewarm?.cancel()
        await server?.stop()
        await engine.quiesce()
        await chatSpeechEngine.quiesce()
        await neuralSpeechEngine.quiesce()
        await engine.unload()
        await engine.unloadLLM()
        await chatSpeechEngine.unload()
        await neuralSpeechEngine.unload()
    }

    // MARK: memory pressure

    private func installMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let critical = self.memoryPressureSource?.data.contains(.critical) == true
            let busy = self.isGenerating || self.chat.isStreaming
                || self.chat.speech.isSpeaking || self.chat.isSynthesizing
            AppLog.memory.log(
                "memory pressure \(critical ? "CRITICAL" : "warning", privacy: .public); busy=\(busy); keepResident=\(self.keepModelsResident)")
            guard !busy else { return }
            // Warnings are routine on a busy Mac; evicting on every one makes
            // each chat turn a ~20s cold start (LLM + TTS reload). Keep both
            // models resident unless it's critical or the user opted out.
            guard critical || !self.keepModelsResident else { return }
            AppLog.memory.log("evicting resident models (pressure)")
            let engine = self.engine
            let chatSpeechEngine = self.chatSpeechEngine
            let neuralSpeechEngine = self.neuralSpeechEngine
            Task { @MainActor [weak self] in
                await engine.unload()
                await engine.unloadLLM()
                await chatSpeechEngine.unload()
                await neuralSpeechEngine.evictTTSWhenIdle()      // waits for an API render in flight
                await self?.refreshEngineStatus()   // RAM chip must drop the names
            }
        }
        source.resume()
        memoryPressureSource = source
    }
}
