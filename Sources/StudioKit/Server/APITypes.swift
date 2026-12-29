import EngineKit
import Foundation
import Hummingbird
import VoiceFXKit

/// Mirrors backends.FISH_NOTICE in the Python engine — served on 403s.
public let fishLicenseNotice =
    "Fish S2-Pro weights are under the Fish Audio Research License: research and "
    + "personal/non-commercial use only. Commercial use requires a license from "
    + "business@fish.audio. By enabling this backend you confirm your use is personal."

/// In-app attribution + use-restriction notice for the SuperTonic backend.
/// Shown by the license-ack surface and returned by the API server when the
/// backend is used un-acked. Full text + EULA pass-down clause:
/// docs/supertonic-licensing.md.
public let supertonicLicenseNotice =
    "SuperTonic voices are powered by SuperTonic 3 by Supertone Inc. "
    + "(huggingface.co/Supertone/supertonic-3), used under the BigScience Open "
    + "RAIL-M license; the weights are format-converted (modified) for MLX. The "
    + "license carries use restrictions that pass down to you: no unlawful use, no "
    + "impersonation or deepfakes of real people without their consent, no "
    + "harassment or defamation, no generating harmful disinformation, and no "
    + "undisclosed machine-generated content. By enabling this backend you agree "
    + "to these restrictions."

/// In-app notice for the Breeze TTS 2 backend, from the model card's
/// "BreezeBlue Research and Non-Commercial License". Unlike Fish, the
/// restriction reaches the AUDIO too: self-hosted outputs are themselves
/// research/non-commercial, and a BreezeBlue subscription does not change that.
public let breezeLicenseNotice =
    "Breeze TTS 2 weights (by BreezeBlue, converted to MLX by mlx-community) are "
    + "under the BreezeBlue Research and Non-Commercial License. The weights AND "
    + "the audio you generate with them locally are for research and non-commercial "
    + "use only — a paid BreezeBlue subscription does not grant commercial rights "
    + "to self-hosted output. Commercial use requires a separate agreement with "
    + "BreezeBlue (breezeblue.ai). By enabling this backend you confirm your use "
    + "is non-commercial."

/// The license notice matching a backend that requires an ack.
///
/// Exhaustive on purpose: this used to be `supertonic ? … : fish`, which
/// would have shown any newly gated backend the Fish license.
public func licenseNotice(for backend: BackendID) -> String {
    switch backend {
    case .supertonic, .supertonicANE: supertonicLicenseNotice
    case .breezeTTS2: breezeLicenseNotice
    default: fishLicenseNotice
    }
}

/// The license's name, for the acknowledgement sheet's title.
public func licenseTitle(for backend: BackendID) -> String {
    switch backend {
    case .supertonic, .supertonicANE: "SuperTonic — BigScience Open RAIL-M License"
    case .breezeTTS2: "Breeze TTS 2 — BreezeBlue Research and Non-Commercial License"
    default: "Fish Audio Research License"
    }
}

/// A few words for the Settings → Models size line.
public func licenseSummary(for backend: BackendID) -> String {
    switch backend {
    case .supertonic, .supertonicANE: "Open RAIL-M use restrictions"
    case .breezeTTS2: "non-commercial license (output too)"
    default: "research/personal license"
    }
}

/// FastAPI-compatible HTTP error: serializes as {"detail": "<message>"}.
struct APIError: Error {
    let status: HTTPResponse.Status
    let detail: String
}

extension APIError: HTTPResponseError {
    func response(from request: Request, context: some RequestContext) throws -> Response {
        let body = try JSONEncoder().encode(["detail": detail])
        let buffer = ByteBuffer(data: body)
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        headers[.contentLength] = String(buffer.readableBytes)
        return Response(
            status: status,
            headers: headers,
            body: .init(byteBuffer: buffer))
    }
}

struct HealthResponse: Codable, ResponseEncodable {
    let ok: Bool
    let engine: String
    let loaded: Bool
    let memGb: Double
    let honorsTags: Bool
    let loadedBackends: [String]
}

/// One /voices row: the stored meta plus what the pack can render, so external
/// clients (the gloam.fm DJ) can pick a voice the target engine supports.
/// Encodes meta's own keys flat with `hasSource`/`engines` alongside — purely
/// additive over the previous [VoiceMeta] payload.
struct APIVoice: Codable, ResponseEncodable {
    let meta: VoiceMeta
    let hasSource: Bool
    let engines: [String]
    /// The takes inside this voice's folder (`nova` → `["excited"]`), each
    /// addressable as `"<slug>-<key>"`. Additive: older clients ignore it.
    let variants: [String]
    /// Every language the voice speaks (its own plus its takes'), as written. Additive.
    let languages: [String]
    /// Whether the voice carries an avatar (`GET /voices/<slug>/avatar`). Additive.
    let hasAvatar: Bool

    init(meta: VoiceMeta, capabilities: VoiceCapabilities, variants: [String] = [],
         languages: [String] = [], hasAvatar: Bool = false) {
        self.meta = meta
        self.hasSource = capabilities.hasSource
        self.engines = capabilities.engines.sorted()
        self.variants = variants
        self.languages = languages
        self.hasAvatar = hasAvatar
    }

    enum ExtraKeys: String, CodingKey { case hasSource, engines, variants, languages, hasAvatar }
    func encode(to encoder: Encoder) throws {
        try meta.encode(to: encoder)
        var c = encoder.container(keyedBy: ExtraKeys.self)
        try c.encode(hasSource, forKey: .hasSource)
        try c.encode(engines, forKey: .engines)
        try c.encode(variants, forKey: .variants)
        try c.encode(languages, forKey: .languages)
        try c.encode(hasAvatar, forKey: .hasAvatar)
    }
    init(from decoder: Decoder) throws {
        meta = try VoiceMeta(from: decoder)
        let c = try decoder.container(keyedBy: ExtraKeys.self)
        hasSource = try c.decodeIfPresent(Bool.self, forKey: .hasSource) ?? false
        engines = try c.decodeIfPresent([String].self, forKey: .engines) ?? []
        variants = try c.decodeIfPresent([String].self, forKey: .variants) ?? []
        languages = try c.decodeIfPresent([String].self, forKey: .languages) ?? []
        hasAvatar = try c.decodeIfPresent(Bool.self, forKey: .hasAvatar) ?? false
    }
}

struct VoicesResponse: Codable, ResponseEncodable { let voices: [APIVoice] }
struct OkResponse: Codable, ResponseEncodable { let ok: Bool }

/// Which resident models `POST /v1/models/unload` (and the `unload_models` MCP
/// tool) evicts. `all` when the caller doesn't say.
enum UnloadTarget: String, Sendable {
    case tts, llm, all

    static let invalidDetail = "target must be one of: tts, llm, all"
}

struct UnloadRequest: Codable {
    let target: String?
}

/// Backend ids actually evicted (empty when nothing of that kind was
/// resident), plus the same `memGb` figure `/health` reports.
struct UnloadResponse: Codable, ResponseEncodable {
    let unloaded: [String]
    let memGb: Double
}

struct VoiceCreateRequest: Codable {
    let name: String
    let refAudio: String          // base64 wav
    let refText: String?
}

struct VoiceUpdateRequest: Decodable {
    let name: String?
    let refAudio: String?         // base64 wav, replaces ref.wav
    let refText: String?
    /// Free-form description; "" clears it.
    let notes: String?
    /// Absent leaves the persona alone; a full object sets it; `null` clears it.
    let persona: Persona??

    enum CodingKeys: String, CodingKey { case name, refAudio, refText, notes, persona }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        refAudio = try c.decodeIfPresent(String.self, forKey: .refAudio)
        refText = try c.decodeIfPresent(String.self, forKey: .refText)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        // `decodeIfPresent` is nil for both a missing key and `null`, so presence is read off the key.
        persona = c.contains(.persona) ? .some(try c.decodeIfPresent(Persona.self, forKey: .persona)) : nil
    }
}

struct VoiceImportRequest: Codable {
    let data: String              // base64 .gvoice zip
    /// Replace the local voice when the pack is a newer version of it (same `id`, higher `revision`).
    /// Default false: a known id is kept alongside as a copy with a new id.
    let update: Bool?
}

/// `POST /voices/<slug>/variants` — a take that speaks another language.
struct VariantCreateRequest: Codable {
    let language: String          // BCP-47 ("es", "en-US")
    let refAudio: String          // base64 wav
    let refText: String           // what the reference says, in that language
}

/// `POST /voices/design` — design a voice from a description and keep it.
struct VoiceDesignRequest: Codable {
    let name: String
    let instruct: String          // the voice, described
    let script: String            // what it says in the saved reference
    let language: String?
    let persona: Persona?
}

struct ListenRequest: Codable {
    let maxSeconds: Double?
    let silenceSeconds: Double?
    let language: String?
}

struct TranscriptResponse: Codable, ResponseEncodable { let text: String }


/// `fx` accepts either a built-in preset name ("demon") or a full inline
/// preset object, so a controller can drive parameters live without
/// registering a preset first.
enum FXSelector: Codable {
    case named(String)
    case inline(FXPreset)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let name = try? container.decode(String.self) {
            self = .named(name)
        } else {
            self = .inline(try container.decode(FXPreset.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .named(let name): try container.encode(name)
        case .inline(let preset): try container.encode(preset)
        }
    }

    /// Resolves to a preset, or nil for an unknown built-in name.
    var preset: FXPreset? {
        switch self {
        case .named(let name): return FXPreset.builtIn(named: name)
        case .inline(let preset): return preset
        }
    }
}

struct SpeechRequest: Codable {
    let input: String
    let model: String?
    let voice: String?
    let speaker: String?
    let instruct: String?
    let language: String?
    // Chatterbox expressiveness. `emotion` picks a preset (flat|neutral|warm|
    // excited|hype); `exaggeration` (0–1) overrides it directly. Both no-ops on
    // backends without an emotion knob (Qwen). Extra fields, so the endpoint stays
    // OpenAI-compatible for clients that don't send them.
    let emotion: String?
    let exaggeration: Float?
    // Upper bound on the resolved exaggeration (Chatterbox). Lets a client keep an
    // expressive per-line `emotion` dial while capping the knob below the range
    // where Chatterbox timbre degrades. nil = no cap. No-op on backends without an
    // exaggeration knob.
    let exaggeration_ceiling: Float?
    let speed: Float?
    let temperature: Float?
    let top_p: Float?
    let top_k: Int?
    let repetition_penalty: Float?
    /// Classifier-free guidance scale where the backend offers one (Breeze:
    /// default 4, 1 = off; acts only when there is an instruct/emotion to
    /// follow). Ignored elsewhere.
    let cfg_scale: Float?
    /// Breeze identity strength: guidance toward the reference voice, clamped
    /// to 1–4 (1 = off). Only acts on a cloned take. Ignored elsewhere.
    let reference_guidance: Float?
    /// Fixed sampling seed: the same seed and settings give the same take.
    /// Breeze only; ignored elsewhere.
    let seed: UInt64?
    let response_format: String?
    /// Character-voice effects. Either a built-in name ("demon", "glitch",
    /// "whisper") or an inline preset object. Absent = unprocessed audio, so
    /// the endpoint stays OpenAI-compatible for clients that never send it.
    let fx: FXSelector?
    /// OpenAI-style streaming. `true` returns an open-ended streaming WAV (44-byte header with
    /// 0xFFFFFFFF sizes, then PCM16 as it is rendered) instead of one finished WAV.
    let stream: Bool?
    /// OpenAI's `stream_format`. Only `"audio"` (the raw audio stream, which is what `stream: true`
    /// means here) is supported; `"sse"` is a 400. `"audio"` alone also turns streaming on.
    let stream_format: String?
    /// qwen3-0.6b-ane streaming: frames (1...12, 80 ms each) in the first chunk. nil/12 = default. 4 puts the
    /// first audio out about half a second sooner, with less audio buffered ahead of playback.
    let first_chunk_frames: Int?
}

/// `POST /v1/audio/warmup`: get a model and a voice ready before the first line, so that line does not pay
/// for the load and the voice preparation. Both fields fall back like `/v1/audio/speech` (Settings default
/// model / default voice).
struct WarmupRequest: Codable {
    let model: String?
    let voice: String?
}

/// Thrown by the default STT closures when the server was built without a
/// speech-to-text engine wired in (e.g. a headless run before Speech
/// Recognition is authorized). Public so any consumer's default init compiles.
public struct STTUnavailable: Error, Sendable {
    public let detail: String
    public init(detail: String =
        "speech-to-text is not configured — launch the studio GUI once to grant "
        + "Speech Recognition, or install a Whisper model") {
        self.detail = detail
    }
}

/// Everything the HTTP layer needs. The engine and stores are owned by the
/// app; the server only borrows them.
public struct APIDependencies: Sendable {
    public let engine: GloamEngine
    public let voices: VoiceLibrary
    public let defaultBackend: BackendID
    public let defaultLLM: LLMBackendID?
    public let log: APILog
    public let gate: RequestGate
    /// App-wide memory-work admission, distinct from the API's bounded request
    /// queue. The host injects one shared gate used by every app surface.
    public let modelWorkPermit: any ModelWorkPermitting
    /// A second engine that renders only Neural Engine backends (`BackendID.speechFamily == .neuralEngine`),
    /// with its own task chain and its own gate, so a `qwen3-0.6b-ane` request and a GPU request render at
    /// the same time instead of queueing behind one another. nil = one lane: everything goes through `engine`
    /// and `gate`, as before. Requests on the SAME family still queue (one render at a time per lane).
    public let neuralEngine: GloamEngine?
    public let neuralGate: RequestGate
    /// Slug of the library voice that answers `/v1/audio/speech` requests
    /// which don't name a `voice` ("" = none — today's raw-backend behavior).
    /// A closure, not a captured value, so flipping the Settings picker takes
    /// effect on the NEXT request without restarting the server — same
    /// resolver-closure shape as EngineKit's model-path providers.
    public let defaultVoice: @Sendable () -> String
    /// Raw `BackendID` that answers `/v1/audio/speech` requests which don't
    /// name a `model` ("" or unknown = fall through to `defaultBackend`).
    /// Live-read like `defaultVoice` so the Settings picker applies to the
    /// next request with no server restart.
    public let defaultModel: @Sendable () -> String
    /// Bearer token required on every route except `/health` when non-nil
    /// (nil = no auth, today's loopback-only behavior). A closure, not a
    /// captured value — same live-read idiom as `defaultVoice` — so the app
    /// only starts requiring the token once LAN mode is actually on, with no
    /// server restart.
    public let authToken: @Sendable () -> String?
    /// Transcribe a WAV to text (native SpeechKit engine, supplied by the app).
    /// Given: WAV bytes + optional BCP-47 language hint. Defaults to unavailable.
    public let transcribe: @Sendable (_ wav: Data, _ languageHint: String?) async throws -> String
    /// Open the mic, listen for one utterance, and return the transcript.
    /// Given: max seconds, trailing-silence seconds, optional language hint.
    /// Defaults to unavailable.
    public let listen: @Sendable (_ maxSeconds: Double, _ silenceSeconds: Double,
                                  _ language: String?) async throws -> String
    /// Runs before any route synthesizes on `engine`. The app supplies its
    /// TTS residency hand-off here (one resident model across engines) —
    /// server-triggered synthesis must honor the same invariant as in-app
    /// renders. Defaults to a no-op.
    public let prepareTTS: @Sendable () async -> Void
    /// Builds the word aligner Dia2 prefixes need. A closure because the real
    /// one owns a transcriber the app makes on demand; defaults to one that
    /// finds no timings, which the dialogue route reads as "no prefix" and
    /// generates unconditioned rather than failing.
    public let makeAligner: @Sendable () async -> any WordAligning
    /// The in-app audio comparison shelf the Lab tools mutate. `nil` when Lab
    /// is off in Settings, or the server is built without one (a test, a
    /// headless run): the `/v1/lab/*` routes then 503, the `lab_*` MCP tools
    /// return a tool error, and `tools/list` omits them entirely.
    /// `@MainActor`-isolated, so the handlers hop to the main actor to touch it.
    public let lab: LabStore?

    public init(engine: GloamEngine, voices: VoiceLibrary, defaultBackend: BackendID,
                defaultLLM: LLMBackendID? = nil,
                log: APILog = APILog(),
                gate: RequestGate = RequestGate(maxConcurrent: 1, maxQueued: 3),
                modelWorkPermit: any ModelWorkPermitting = ImmediateModelWorkPermit(),
                neuralEngine: GloamEngine? = nil,
                neuralGate: RequestGate = RequestGate(maxConcurrent: 1, maxQueued: 3),
                defaultVoice: @escaping @Sendable () -> String = { "" },
                defaultModel: @escaping @Sendable () -> String = { "" },
                authToken: @escaping @Sendable () -> String? = { nil },
                transcribe: @escaping @Sendable (Data, String?) async throws -> String
                    = { _, _ in throw STTUnavailable() },
                listen: @escaping @Sendable (Double, Double, String?) async throws -> String
                    = { _, _, _ in throw STTUnavailable() },
                prepareTTS: @escaping @Sendable () async -> Void = {},
                makeAligner: @escaping @Sendable () async -> any WordAligning
                    = { UntimedWordAligner() },
                lab: LabStore? = nil) {
        self.engine = engine
        self.voices = voices
        self.defaultBackend = defaultBackend
        self.defaultLLM = defaultLLM
        self.log = log
        self.gate = gate
        self.modelWorkPermit = modelWorkPermit
        self.neuralEngine = neuralEngine
        self.neuralGate = neuralGate
        self.defaultVoice = defaultVoice
        self.defaultModel = defaultModel
        self.authToken = authToken
        self.transcribe = transcribe
        self.listen = listen
        self.prepareTTS = prepareTTS
        self.makeAligner = makeAligner
        self.lab = lab
    }
}

/// Where one speech request renders: an engine, the gate that admits work to it, and the hook that runs
/// before it (the app's TTS residency hand-off, which only the GPU lane needs).
public struct SpeechLane: Sendable {
    public let engine: GloamEngine
    public let gate: RequestGate
    public let prepare: @Sendable () async -> Void
}

extension APIDependencies {
    /// The lane `backend` renders on: the Neural Engine lane (when the app supplied one) for Neural Engine
    /// backends, the main lane for everything else. Different lanes run concurrently; one lane serializes.
    public func speechLane(for backend: BackendID) -> SpeechLane {
        if backend.speechFamily == .neuralEngine, let neuralEngine {
            // No residency hand-off: the Neural Engine model lives in its own engine, which the residency policy
            // (one resident GPU model across the main engines) neither evicts nor needs to evict for.
            return SpeechLane(engine: neuralEngine, gate: neuralGate, prepare: {})
        }
        return SpeechLane(engine: engine, gate: gate, prepare: prepareTTS)
    }
}

/// Stand-in aligner for a server with no transcriber wired up. It reports no
/// timings, and a prefix with no timings is no prefix at all — Dia2 then
/// generates unconditioned, which varies the voice but still answers.
public struct UntimedWordAligner: WordAligning {
    public init() {}
    public func align(audioURL: URL, transcript: String?) async throws -> [AlignedWord] { [] }
}

/// `POST /v1/audio/dialogue`.
public struct DialogueBody: Codable, Sendable {
    public struct Turn: Codable, Sendable {
        public var speaker: Int
        public var text: String
    }
    public var turns: [Turn]
    /// Voice slug per speaker index; a null or a missing entry conditions
    /// nothing for that speaker.
    public var voices: [String?]?
    public var stream: Bool?
    /// Legacy aliases for the audio sampler, kept for clients written before
    /// the split. The explicit `audio_*` fields below win when both are sent.
    public var temperature: Float?
    public var top_k: Int?
    public var cfg_scale: Float?
    /// Dia2 samples the text/action state machine separately from the audio
    /// codebooks, so the two halves take their own settings.
    public var text_temperature: Float?
    public var text_top_k: Int?
    public var audio_temperature: Float?
    public var audio_top_k: Int?
    public var max_padding: Int?
    public var keep_prefix_audio: Bool?
}

// Make VoiceMeta ResponseEncodable so handlers can return it directly.
extension VoiceMeta: ResponseEncodable {}

/// `POST /v1/lab/groups` — create or update a comparison group. Mirrors the
/// `lab_set_group` MCP tool; same snake_case field names.
struct LabGroupRequest: Codable {
    let heading: String
    let listen_for: String?
    let id: String?
}

/// `POST /v1/lab/clips` — add a WAV to a group. Mirrors `lab_put_clip`: address
/// the group by `group_id` or by `group_heading` (create-if-absent), and supply
/// the audio as `audio_b64` (inline base64 WAV) or `path` (a local file).
struct LabClipRequest: Codable {
    let group_id: String?
    let group_heading: String?
    let label: String
    let note: String?
    let audio_b64: String?
    let path: String?
}
