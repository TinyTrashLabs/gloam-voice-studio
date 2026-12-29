import EngineKit
import Foundation
import Hummingbird
import VoiceFXKit

#if canImport(Darwin)
import Darwin
#endif

/// Host-supplied admission for memory-heavy model calls. StudioKit owns only
/// this narrow protocol; the desktop app owns the actual global gate.
public protocol ModelWorkPermitting: Sendable {
    func withModelPermit<T: Sendable>(
        owner: String,
        operation: String,
        _ body: @Sendable () async throws -> T
    ) async throws -> T
}

/// Default for package clients and tests that do not have an app-wide gate.
public struct ImmediateModelWorkPermit: ModelWorkPermitting {
    public init() {}
    public func withModelPermit<T: Sendable>(
        owner: String,
        operation: String,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try await body()
    }
}

public enum APIRouter {
    /// Peak RSS in GB, 2dp — macOS ru_maxrss is bytes (health-endpoint parity).
    static func memGb() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return (Double(usage.ru_maxrss) / 1e9 * 100).rounded() / 100
    }

    /// Write a server-side error line to stderr with a direct, unbuffered write(2)
    /// syscall. The host shell redirects the engine's stderr into a block-buffered
    /// file, so `print`/NSLog lines can sit unflushed for a long time — a direct
    /// FileHandle write bypasses that libc buffering and lands immediately. Every
    /// 5xx path calls this, so an on-device engine failure is NEVER silent (that
    /// invisibility is what made the brain's `gemma4-26b` 500s undiagnosable).
    static func logError(_ message: String) {
        FileHandle.standardError.write(Data("[studio] ERROR \(message)\n".utf8))
    }

    /// `port` is the port the server is bound to, checked against the `Host`
    /// header in loopback mode (``RequestGuard``); nil accepts any port.
    public static func build(_ deps: APIDependencies, port: Int? = nil) -> Router<BasicRequestContext> {
        let router = Router()

        // CORS for external browser clients (the gloam.fm DJ app) that fetch
        // this loopback API cross-origin. The Studio UI is same-origin and
        // unaffected. Added before routes so it wraps every response and
        // answers the JSON POST preflight (OPTIONS). Allowlist only — note
        // `.oneOf` is exact-match, so `*.gloam.fm` subdomains aren't covered.
        // KEEP IN SYNC with `RequestGuard.allowedOrigins`, which refuses any
        // other Origin outright (CORS alone only stops a page READING replies).
        router.add(middleware: CORSMiddleware(
            allowOrigin: .oneOf("https://gloam.fm", "https://gloam-app.pages.dev"),
            allowHeaders: [.contentType, .authorization],
            allowMethods: [.get, .post, .patch, .delete, .options]))

        router.add(middleware: APILogMiddleware(log: deps.log))

        // CSRF / DNS-rebinding guard (Host, Origin, Sec-Fetch-Site, JSON
        // Content-Type): before auth and every route, after CORS so an allowed
        // origin's preflight is still answered. See `RequestGuard`.
        router.add(middleware: RequestGuardMiddleware(authToken: deps.authToken, port: port))

        // Bearer-token auth for the LAN-exposed server. `authToken()` is a live
        // read (nil while loopback-only, non-nil once the app turns LAN mode
        // on) — same closure idiom as `defaultVoice`. Every route requires it
        // except `/health`, which stays open so a LAN health check needs no
        // credential.
        router.add(middleware: APIAuthMiddleware(authToken: deps.authToken))

        // MCP: agents (Claude Code, Cursor, …) get list_voices + speak at /mcp.
        MCPRoute.add(to: router, deps: deps)

        router.get("health") { _, _ in
            let loaded = await deps.engine.loadedBackend()
            return HealthResponse(
                ok: true,
                engine: deps.defaultBackend.rawValue,
                loaded: loaded == deps.defaultBackend,
                memGb: memGb(),
                honorsTags: deps.defaultBackend.spec.honorsTags,
                loadedBackends: loaded.map { [$0.rawValue] } ?? [])
        }

        // Free memory on demand: evict the resident TTS and/or LLM model without
        // cutting off work already running. No request gate — eviction waits on
        // the engine itself (see `unloadModels`), and holding a gate slot would
        // make an unload 503 behind a queue of renders it has no need to wait for.
        router.post("v1/models/unload") { request, _ -> UnloadResponse in
            // Optional body: empty (or whitespace) means target=all.
            var buffer = try await request.body.collect(upTo: 64 * 1024)
            let data = buffer.readData(length: buffer.readableBytes) ?? Data()
            var raw: String? = nil
            if !data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) {
                guard let body = try? JSONDecoder().decode(UnloadRequest.self, from: data) else {
                    throw APIError(status: .badRequest,
                                   detail: "invalid JSON body — " + UnloadTarget.invalidDetail)
                }
                raw = body.target
            }
            // Absent/null target → all; a present but unknown one → 400.
            guard let target = raw.map({ UnloadTarget(rawValue: $0) }) ?? .all else {
                throw APIError(status: .badRequest, detail: UnloadTarget.invalidDetail)
            }
            return await unloadModels(target, deps: deps)
        }

        router.get("voices") { _, _ in
            VoicesResponse(voices: deps.voices.list().map {
                APIVoice(meta: $0, capabilities: deps.voices.capabilities($0.slug),
                         variants: deps.voices.layout.variantKeys(of: $0.slug),
                         languages: deps.voices.languages(of: $0.slug),
                         hasAvatar: deps.voices.avatarURL($0.slug) != nil)
            })
        }

        router.post("voices") { request, context in
            let req = try await decodeLargeBody(VoiceCreateRequest.self, from: request)
            guard !req.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw APIError(status: .badRequest, detail: "name is empty")
            }
            guard let raw = Data(base64Encoded: req.refAudio) else {
                throw APIError(status: .badRequest, detail: "refAudio is not valid base64")
            }
            let saved = try mapStoreErrors {
                try deps.voices.save(name: req.name, refWav: raw, refText: req.refText ?? "")
            }
            // Section(s) for the engines that take a shorter reference are chosen now, once, and stored in the pack.
            await deps.voices.prepareSections(saved.slug)
            return saved
        }

        router.patch("voices/:slug") { request, context in
            let slug = try context.parameters.require("slug")
            let req = try await decodeLargeBody(VoiceUpdateRequest.self, from: request)
            var raw: Data? = nil
            if let b64 = req.refAudio, !b64.isEmpty {
                guard let decoded = Data(base64Encoded: b64) else {
                    throw APIError(status: .badRequest, detail: "refAudio is not valid base64")
                }
                raw = decoded
            }
            let name = req.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let updated = try mapStoreErrors {
                var meta = try deps.voices.update(slug,
                                                  name: (name?.isEmpty == false) ? name : nil,
                                                  refText: req.refText, refWav: raw, notes: req.notes)
                if let persona = req.persona {
                    meta = try deps.voices.setPersona(meta.slug, persona: persona)
                }
                return meta
            }
            // A replaced master or transcript: sections cut from the old one are stale by hash and are re-chosen here.
            if raw != nil || req.refText != nil { await deps.voices.prepareSections(updated.slug) }
            return updated
        }

        router.delete("voices/:slug") { _, context in
            let slug = try context.parameters.require("slug")
            return try mapStoreErrors { () -> OkResponse in
                try deps.voices.delete(slug)
                return OkResponse(ok: true)
            }
        }

        // Avatar: the voice's picture. PUT takes a raw PNG or JPEG body and stores the pack's
        // conforming 256x256 PNG (AvatarImage), so what is served back is always that PNG.
        router.get("voices/:slug/avatar") { _, context -> Response in
            let slug = try context.parameters.require("slug")
            let url = try mapStoreErrors { () -> URL in
                guard deps.voices.locate(slug) == .voice(slug) else {
                    throw StudioError.voiceNotFound(slug: slug)
                }
                guard let url = deps.voices.avatarURL(slug) else {
                    throw APIError(status: .notFound, detail: "voice '\(slug)' has no avatar")
                }
                return url
            }
            let data = try Data(contentsOf: url)
            var headers = HTTPFields()
            headers[.contentType] = "image/png"
            headers[.contentLength] = String(data.count)
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(data: data)))
        }

        router.put("voices/:slug/avatar") { request, context in
            let slug = try context.parameters.require("slug")
            var buffer = try await request.body.collect(upTo: maxLibraryBodyBytes)
            let body = buffer.readData(length: buffer.readableBytes) ?? Data()
            guard AvatarImage.isPNG(body) || AvatarImage.isJPEG(body),
                  let png = AvatarImage.png(from: body) else {
                throw APIError(status: .badRequest, detail: "body is not a PNG or JPEG image")
            }
            return try mapStoreErrors { () -> VoiceMeta in
                guard deps.voices.locate(slug) == .voice(slug) else {
                    throw StudioError.voiceNotFound(slug: slug)
                }
                try deps.voices.saveAvatar(slug, pngData: png)
                return try deps.voices.meta(slug)
            }
        }

        router.delete("voices/:slug/avatar") { _, context in
            let slug = try context.parameters.require("slug")
            return try mapStoreErrors { () -> OkResponse in
                guard deps.voices.locate(slug) == .voice(slug) else {
                    throw StudioError.voiceNotFound(slug: slug)
                }
                try deps.voices.removeAvatar(slug)
                return OkResponse(ok: true)
            }
        }

        // Language takes: a take of the voice that speaks another language, tagged so a render in
        // that language (`language` on /v1/audio/speech) uses its reference.
        router.post("voices/:slug/variants") { request, context in
            let slug = try context.parameters.require("slug")
            var buffer = try await request.body.collect(upTo: maxLibraryBodyBytes)
            guard let data = buffer.readData(length: buffer.readableBytes),
                  let req = try? JSONDecoder().decode(VariantCreateRequest.self, from: data) else {
                throw APIError(status: .badRequest,
                               detail: "body must be {language, refAudio, refText}")
            }
            guard VoiceLibrary.languageKey(req.language) != nil else {
                throw APIError(status: .badRequest,
                               detail: "language must be a BCP-47 tag such as 'es' or 'en-US'")
            }
            guard let raw = Data(base64Encoded: req.refAudio), !raw.isEmpty else {
                throw APIError(status: .badRequest, detail: "refAudio is not valid base64")
            }
            guard !req.refText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw APIError(status: .badRequest, detail: "refText is empty")
            }
            return try mapStoreErrors {
                try deps.voices.addLanguageTake(slug, language: req.language, refWav: raw,
                                                refText: req.refText)
            }
        }

        // Design and keep: render `script` on qwen3-design from `instruct`, save the result as a voice.
        router.post("voices/design") { request, context in
            let req = try await decodeLargeBody(VoiceDesignRequest.self, from: request)
            return try await designVoice(req, deps: deps)
        }

        router.get("voices/:slug/export") { _, context in
            let slug = try context.parameters.require("slug")
            await deps.voices.prepareQwenSections(slug)
            let data = try mapStoreErrors { try GVoice.export(slug, from: deps.voices) }
            var headers = HTTPFields()
            headers[.contentType] = "application/zip"
            headers[.contentDisposition] = "attachment; filename=\"\(slug).gvoice\""
            headers[.contentLength] = String(data.count)
            return Response(
                status: .ok,
                headers: headers,
                body: .init(byteBuffer: ByteBuffer(data: data)))
        }

        router.post("voices/import") { request, context in
            let req = try await decodeLargeBody(VoiceImportRequest.self, from: request)
            guard let raw = Data(base64Encoded: req.data) else {
                throw APIError(status: .badRequest, detail: "data is not valid base64")
            }
            return try mapStoreErrors {
                try deps.voices.importPack(raw, update: req.update ?? false)
            }
        }

        router.get("voices/:slug/ref.wav") { _, context in
            let slug = try context.parameters.require("slug")
            let (_, refURL) = try mapStoreErrors { try deps.voices.get(slug) }
            let data = try Data(contentsOf: refURL)
            var headers = HTTPFields()
            headers[.contentType] = "audio/wav"
            headers[.contentLength] = String(data.count)
            return Response(
                status: .ok,
                headers: headers,
                body: .init(byteBuffer: ByteBuffer(data: data)))
        }

        router.post("v1/chat/completions") { request, context in
            let start = Date()
            let req = try await request.decode(as: ChatCompletionRequest.self, context: context)
            guard let backend = req.model.flatMap(LLMBackendID.init(rawValue:)) ?? deps.defaultLLM else {
                throw APIError(status: .serviceUnavailable, detail: "no on-device LLM configured")
            }
            let chatReq: ChatRequest
            let temporaryImages: [URL]
            do {
                (chatReq, temporaryImages) = try req.toChatRequest()
            } catch let bad as ChatCompletionRequest.BadImage {
                throw APIError(status: .badRequest, detail: bad.description)
            }
            defer {
                // A streamed reply owns its temp images until the stream ends.
                if req.stream != true { temporaryImages.forEach { try? FileManager.default.removeItem(at: $0) } }
            }
            guard !chatReq.messages.isEmpty else {
                throw APIError(status: .badRequest, detail: "messages is empty")
            }
            guard chatReq.messages.contains(where: { $0.role == .user }) else {
                throw APIError(status: .badRequest, detail: "no user message")
            }
            if req.stream == true {
                return try streamedChatCompletion(backend: backend, request: chatReq,
                                                  temporaryImages: temporaryImages, start: start, deps: deps)
            }
            do {
                // Utility-priority hop: model work must not outrank the host
                // app's audio pipeline (gloam-dj #297) — and because awaiting
                // escalates the awaited task to the WAITER's priority, the cap
                // has to start here at the route, not only inside the engine.
                let result = try await Task(priority: GloamEngine.modelWorkPriority) {
                    try await deps.gate.run {
                        try await deps.modelWorkPermit.withModelPermit(
                            owner: "api", operation: "chat completion")
                        {
                            try await deps.engine.chat(backend: backend, request: chatReq)
                        }
                    }
                }.value
                deps.log.record(.init(
                    method: "POST", path: "/v1/chat/completions", status: 200,
                    model: backend.rawValue, voice: nil, instruct: nil,
                    durationMs: Int(Date().timeIntervalSince(start) * 1000)))
                let resp = ChatCompletionResponse(
                    model: backend.rawValue, content: result.text,
                    promptTokens: result.usage.promptTokens,
                    completionTokens: result.usage.completionTokens)
                let data = try JSONEncoder().encode(resp)
                return Response(status: .ok,
                                headers: [.contentType: "application/json"],
                                body: .init(byteBuffer: ByteBuffer(data: data)))
            } catch is RequestGate.Busy {
                throw APIError(status: .serviceUnavailable, detail: "server busy — try again")
            } catch EngineError.languageProviderUnavailable {
                throw APIError(status: .serviceUnavailable, detail: "no on-device LLM configured")
            } catch LanguageModelProviderError.modelNotDownloaded(let missing) {
                throw APIError(
                    status: .serviceUnavailable,
                    detail: "\(missing.rawValue) is not downloaded — download it in Gloam Voice Studio first")
            } catch {
                // Catch-ALL. Previously only `EngineError` was caught, so a raw
                // MLX/model-load error (NOT an EngineError) fell through to
                // Hummingbird as a bodyless 500 with no server log — exactly why
                // the on-device brain's `gemma4-26b` failure was undiagnosable.
                // Now every failure is logged AND returns its real reason in the body.
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                let detail = "chat failed for \(backend.rawValue): \(error)"
                logError("\(detail) (\(ms)ms)")
                throw APIError(status: .internalServerError, detail: detail)
            }
        }

        router.post("v1/audio/speech") { request, context in
            let start = Date()
            let req = try await request.decode(as: SpeechRequest.self, context: context)
            if (req.response_format ?? "wav") != "wav" {
                throw APIError(status: .badRequest,
                               detail: "only response_format=wav is supported")
            }
            if let format = req.stream_format, format != "audio" {
                throw APIError(status: .badRequest,
                               detail: "only stream_format=audio is supported (a streaming WAV)")
            }
            let wantsStream = req.stream == true || req.stream_format == "audio"
            guard !req.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw APIError(status: .badRequest, detail: "input is empty")
            }
            if let speed = req.speed, !(speed > 0) {
                throw APIError(status: .badRequest, detail: "speed must be greater than 0")
            }
            // Model precedence: request `model` → Settings → API server
            // "Default model" (live-read, `.migrating` so a retired persisted
            // raw value still resolves) → the Studio's own engine.
            let backend = req.model.flatMap(BackendID.init(rawValue:))
                ?? BackendID.migrating(rawValue: deps.defaultModel())
                ?? deps.defaultBackend
            let controls = backend.controls

            func blank(_ s: String?) -> Bool {
                (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if controls.instruct == .required && blank(req.instruct) {
                throw APIError(status: .badRequest, detail: "\(backend.rawValue) requires 'instruct'")
            }
            // Preset-speaker backends (Kokoro): the OpenAI-compat `voice` field IS the
            // voicepack name, so accept it as the speaker. An absent/unknown speaker
            // (e.g. the gloam brain sends a clone-style `voice` slug it can't satisfy)
            // falls back to the backend's default — its best-first `presetSpeakers.first`
            // — rather than 400, mirroring the clone path's `defaultVoice` fallback below.
            // Immutable (`let`) so it can be captured by the concurrent synthesize
            // closure below — a reassigned `var` can't cross that boundary.
            let effectiveSpeaker: String? = {
                let s = blank(req.speaker) ? req.voice : req.speaker
                // Only pure preset-voicepack backends (Kokoro, SuperTonic — no
                // instruct control) default a missing/unknown speaker to their best
                // voice. A backend that pairs a chosen identity with a Direction
                // (qwen3-custom, instruct != .none) must NOT silently substitute a
                // house voice — a missing speaker there is a 400 (speakerRequired),
                // not a synth as "Vivian". (#28 broadened the Kokoro fallback to all
                // preset backends and unintentionally swept in qwen3-custom.)
                if controls.instruct == .none, !controls.presetSpeakers.isEmpty,
                   blank(s) || !controls.presetSpeakers.contains(s ?? "") {
                    return controls.presetSpeakers.first
                }
                return s
            }()

            // Resolve `voice` + `emotion` to an acted `<voice>-<emotion>` variant clip
            // when one exists (e.g. "ogre" + "excited" → the ogre-excited clip); else
            // fall back to the base voice — the "normal" read. `emotion` omitted or
            // "neutral" always uses the base. A variant clip already carries its
            // emotion, so the live knob is left neutral; on the base clip, `emotion`
            // still drives the model knob (chatterbox exaggeration / fish temperature).
            // A request that omits `voice` entirely falls back to the Settings →
            // API server "Default voice", read live off `deps.defaultVoice()` so
            // flipping the picker applies to the next request with no server restart.
            //
            // CONTRACT (2026-08): on a cloning backend this endpoint NEVER
            // synthesizes without a resolved reference. It used to resolve the slug
            // with two `try?`s that threw the `voiceNotFound` away; when both missed
            // on a `voiceClone: .optional` backend (qwen Base, fish) refPath/refText
            // stayed nil, the planner had nothing to reject (`needsRefAudio` is false
            // there), and the model generated UNCONDITIONED — inventing a fresh random
            // speaker per request while returning 200 and logging a normal line naming
            // the voice the caller asked for. An unusable voice is now an explicit,
            // logged 4xx instead: silence about it is worse than a failed request.
            var refPath: String? = nil
            var refText: String? = nil
            var usedVariant = false
            // The resolved voice is itself an acted take (named directly).
            var resolvedIsTake = false
            // The library slug actually rendered, so the voice's own loudness
            // trim can be applied to the output below. Nil for preset/instruct
            // backends, whose `voice` is not a library slug at all.
            var trimSlug: String? = nil
            let defaultVoice = deps.defaultVoice()
            // An `instruct` with no `voice`, on a backend that designs from a
            // direction (Breeze), asks for a DESIGNED voice — reaching for the
            // Settings default would silently clone someone instead.
            let designs = backend.designsFromDirection && req.voice == nil && !blank(req.instruct)
            let effectiveVoice = req.voice ?? (designs || defaultVoice.isEmpty ? nil : defaultVoice)
            // Baked engine rendition: a pack carrying assets for THIS backend
            // (e.g. Billie Frost's engines/supertonic/style.json) renders that
            // voice instead of a house preset. Variant rendition first, then
            // the voice's own (renditionStyleURL also walks variantOf → base).
            // The line's language: the request's, or the input's own when it sends none.
            let lineLanguage = LineLanguage.of(req.input, picker: req.language)
            let rendition: VoiceRendition? = effectiveVoice.flatMap { voice in
                let take = deps.voices.chooseTake(of: voice, language: lineLanguage, style: req.emotion)
                return deps.voices.rendition(take?.slug ?? voice, engine: backend.rawValue)
            }
            let styleURL: URL? = { if case .style(let u)? = rendition { return u }; return nil }()
            // A pack that names the engine's own speaker gets it, ahead of the
            // OpenAI-compat fallback below. That is what makes `"voice":
            // "kokoro-af-heart"` (a built-in preset, now an ordinary pack)
            // address the right voice over the wire, and what stops a personal
            // pack's declared kokoro pointer being quietly replaced by the
            // house default.
            let packSpeaker: String? = {
                if case .builtinSpeaker(let s)? = rendition { return s }; return nil
            }()
            // Preset-speaker backends (kokoro/supertonic/qwen-custom) and
            // instruct-only ones (qwen-design) have `voiceClone == .none`: their
            // `voice` field is not a library slug at all, so an unknown one keeps
            // falling through to the preset default exactly as before.
            let clones = controls.voiceClone != .none
            if let voice = effectiveVoice {
                var resolved: (slug: String, meta: VoiceMeta, refURL: URL)? = nil
                // The take for this line's language × emotion (docs/gvoice-format.md,
                // "Choosing a take"; hype and excited stand in for each other). A take
                // named directly in `voice` renders as given. Only a base miss is fatal.
                if let chosen = deps.voices.chooseRecordedTake(of: voice, language: lineLanguage,
                                                               style: req.emotion) {
                    if let refURL = chosen.refURL {
                        resolved = (chosen.choice.slug, chosen.meta, refURL)
                        usedVariant = chosen.choice.carriesStyle
                    }
                } else if let found = try? deps.voices.get(voice) {
                    resolved = (voice, found.meta, found.refURL)
                }
                if let resolved {
                    // An empty transcript is the same failure wearing a disguise on
                    // the backends whose clone path is conditioned on text as well as
                    // audio: a nil refText drops qwen Base out of its ICL branch into
                    // the same unconditioned generation. Backends that clone from
                    // audio alone (chatterbox, pocket, fish) still accept it.
                    if clones && backend.needsRefText && resolved.meta.refText.isEmpty {
                        logError("/v1/audio/speech: voice '\(resolved.slug)' has an empty"
                            + " refText (model \(backend.rawValue)) — refusing to"
                            + " synthesize an unconditioned, randomly invented speaker")
                        throw APIError(
                            status: .badRequest,
                            detail: "voice '\(resolved.slug)' has an empty reference transcript"
                                + " — \(backend.rawValue) cannot clone from it")
                    }
                    refPath = resolved.refURL.path
                    refText = resolved.meta.refText.isEmpty ? nil : resolved.meta.refText
                    trimSlug = resolved.slug
                    resolvedIsTake = resolved.meta.isTake
                } else if clones {
                    logError("/v1/audio/speech: \(StudioError.voiceNotFound(slug: voice))"
                        + " (model \(backend.rawValue)) — refusing to synthesize an"
                        + " unconditioned, randomly invented speaker")
                    throw APIError(status: .badRequest, detail: "voice '\(voice)' not found")
                }
            } else if clones && !designs {
                // No `voice` and no configured default: a cloning backend would
                // invent a speaker. Say so instead. Design (`designs` above) is
                // the exception: the caller described the speaker, so this is
                // not an unconditioned guess.
                logError("/v1/audio/speech: no voice given and no default voice is set"
                    + " (model \(backend.rawValue)) — refusing to synthesize an"
                    + " unconditioned, randomly invented speaker")
                throw APIError(status: .badRequest,
                               detail: "\(backend.rawValue) requires a 'voice'")
            }
            // `.directed` (Breeze) also treats a take named directly in `voice`
            // ("cruz-excited") as already performing its emotion, so the
            // emotion isn't directed on top of it. Other mechanisms keep
            // their long-standing behaviour.
            let namedTake = backend.emotionMechanism == .directed && resolvedIsTake
            let knobEmotion = usedVariant || namedTake ? Emotion.neutral
                : (req.emotion.flatMap(Emotion.init(rawValue:)) ?? .neutral)
            // Dia2 conditions on a word-aligned prefix, not on `refAudioPath`, so
            // the single-voice route has to build one too — otherwise a request
            // that named a voice would come back unconditioned, which is the
            // "randomly invented speaker" this route refuses above.
            let speechPrefix: DialoguePrefix? = try await {
                guard backend.surfaces.contains(.dialogue), let slug = trimSlug else { return nil }
                guard let prefix = try await dialoguePrefixes([slug], deps: deps).first ?? nil
                else {
                    logError("/v1/audio/speech: no dia2 prefix for voice '\(slug)'"
                        + " — refusing to synthesize an unconditioned speaker")
                    throw APIError(status: .badRequest,
                                   detail: "voice '\(slug)' can't be aligned for dia2")
                }
                return prefix
            }()
            // An unknown preset name is a client error, not a silent fallback:
            // a Furby that quietly speaks in its own voice on a typo is worse
            // than one that tells you the name was wrong.
            // `let` (not `var`) so it can be captured unchanged by the
            // Task closure below under Swift 6 strict concurrency.
            let fxPreset: FXPreset? = try {
                guard let selector = req.fx else { return nil }
                guard let resolved = selector.preset else {
                    throw APIError(status: .badRequest,
                                   detail: "unknown fx preset — known presets: "
                                           + FXPreset.builtInNames.joined(separator: ", "))
                }
                return resolved.clamped()
            }()
            // The voice's own Direction for this engine, used when the caller
            // sent none — the same reason the trim below is applied here: a
            // voice should sound like itself off-machine too. Any `instruct`,
            // even a blank one, is the caller's choice and wins outright,
            // CFG included.
            let voiceDirection = req.instruct == nil
                ? trimSlug.flatMap { deps.voices.direction(for: $0, engine: backend.rawValue) }
                : nil
            do {
                let synthRefPath = refPath, synthRefText = refText
                let synthRequest = SynthesisRequest(
                    text: req.input, refAudioPath: synthRefPath, refText: synthRefText,
                    emotion: knobEmotion,
                    // Clamped to SpeedAdjust.range (0.5-2.0); <= 0 still 400s in the planner.
                    speed: req.speed.map(SpeedAdjust.clamp) ?? 1.0,
                    temperatureOverride: req.temperature,
                    exaggerationOverride: req.exaggeration,
                    exaggerationCeiling: req.exaggeration_ceiling,
                    instruct: req.instruct ?? voiceDirection?.instruct,
                    speaker: packSpeaker ?? effectiveSpeaker,
                    styleURL: styleURL,
                    language: LineLanguage.engineLanguage(picker: req.language, detected: lineLanguage),
                    topP: req.top_p, topK: req.top_k,
                    repetitionPenalty: req.repetition_penalty,
                    cfgScaleOverride: req.cfg_scale
                        ?? voiceDirection?.cfgScale.map(Float.init),
                    referenceGuidanceOverride: req.reference_guidance,
                    seed: req.seed,
                    dialoguePrefix: speechPrefix,
                    fx: fxPreset,
                    firstChunkFrames: req.first_chunk_frames)
                if wantsStream {
                    let gainDb = trimSlug.map { deps.voices.gainDb(for: $0) } ?? 0
                    let response = try await streamedSpeech(
                        backend: backend, request: synthRequest, gainDb: gainDb, deps: deps)
                    deps.log.record(.init(
                        method: "POST", path: "/v1/audio/speech", status: 200,
                        model: backend.rawValue, voice: req.voice, instruct: req.instruct ?? "stream",
                        durationMs: Int(Date().timeIntervalSince(start) * 1000)))
                    return response
                }
                let result: SynthesisResult
                do {
                    // Same utility-priority hop as the chat route — see the
                    // note there and gloam-dj #297. Synthesis is the measured
                    // starver (a sustained generation stalled MusicKit
                    // mid-song on the gloam.fm shell).
                    let lane = deps.speechLane(for: backend)
                    result = try await Task(priority: GloamEngine.modelWorkPriority) {
                        try await lane.gate.run {
                            return try await deps.modelWorkPermit.withModelPermit(
                                owner: "api", operation: "speech")
                            {
                                await lane.prepare()
                                return try await lane.engine.synthesizeInterleaved(
                                    backend: backend, request: synthRequest)
                            }
                        }
                    }.value
                } catch is RequestGate.Busy {
                    throw APIError(status: .serviceUnavailable, detail: "server busy — try again")
                }
                // The voice's own loudness trim. Applied HERE and not only in the
                // app, because this route is how everything off-machine hears a
                // voice — a trim that existed only in the Studio's own playback
                // would mean the voice sounds like itself in exactly one place.
                let trimmed = AudioAssembler.applyGain(
                    floats: result.samples,
                    db: trimSlug.map { deps.voices.gainDb(for: $0) } ?? 0)
                let wav = WAVEncoder.encode(pcm16: PCM16.data(from: trimmed),
                                            sampleRate: result.sampleRate)
                deps.log.record(.init(
                    method: "POST", path: "/v1/audio/speech", status: 200,
                    model: backend.rawValue, voice: req.voice, instruct: req.instruct,
                    durationMs: Int(Date().timeIntervalSince(start) * 1000)))
                return Response(status: .ok,
                                headers: [.contentType: "audio/wav"],
                                body: .init(byteBuffer: ByteBuffer(data: wav)))
            } catch EngineError.licenseAckRequired(let b) {
                throw APIError(status: .forbidden, detail: licenseNotice(for: b))
            } catch EngineError.refAudioRequired(let b) {
                throw APIError(status: .badRequest,
                               detail: "backend '\(b.rawValue)' requires reference audio")
            } catch EngineError.instructRequired(let b) {
                throw APIError(status: .badRequest, detail: "\(b.rawValue) requires 'instruct'")
            } catch EngineError.speakerRequired(let b) {
                throw APIError(status: .badRequest, detail: "\(b.rawValue) requires a preset 'speaker'")
            } catch let error as EngineError {
                throw speechAPIError(error)
            }
        }

        // Warmup: load a model and prepare a voice ahead of the first line. A client that knows what it will
        // speak next (Furby, before a conversation) calls this; on qwen3-0.6b-ane it removes the ~44 s a cold
        // first request pays (Core ML load, voice preparation, first-call compilation, per-voice caches).
        // Runs in the same lane as speech for the model, so it queues behind a render on that lane only.
        router.post("v1/audio/warmup") { request, context in
            let req = try await request.decode(as: WarmupRequest.self, context: context)
            let backend = req.model.flatMap(BackendID.init(rawValue:))
                ?? BackendID.migrating(rawValue: deps.defaultModel())
                ?? deps.defaultBackend
            let controls = backend.controls
            let defaultVoice = deps.defaultVoice()
            let slug = req.voice ?? (defaultVoice.isEmpty ? nil : defaultVoice)
            var refPath: String? = nil, refText: String? = nil
            if controls.voiceClone != .none {
                guard let slug else {
                    throw APIError(status: .badRequest, detail: "\(backend.rawValue) requires a 'voice'")
                }
                guard let found = try? deps.voices.get(slug) else {
                    throw APIError(status: .badRequest, detail: "voice '\(slug)' not found")
                }
                refPath = found.refURL.path
                refText = found.meta.refText.isEmpty ? nil : found.meta.refText
            }
            let warmRequest = SynthesisRequest(
                text: "Ready.", refAudioPath: refPath, refText: refText, emotion: .neutral, speed: 1.0,
                speaker: controls.presetSpeakers.first)
            let lane = deps.speechLane(for: backend)
            do {
                let seconds = try await Task(priority: GloamEngine.modelWorkPriority) {
                    try await lane.gate.run {
                        return try await deps.modelWorkPermit.withModelPermit(
                            owner: "api", operation: "speech warmup")
                        {
                            await lane.prepare()
                            return try await lane.engine.warm(backend: backend, request: warmRequest)
                        }
                    }
                }.value
                var json: [String: Any] = ["model": backend.rawValue, "seconds": seconds]
                if let slug { json["voice"] = slug }
                let body = try JSONSerialization.data(withJSONObject: json)
                return Response(status: .ok, headers: [.contentType: "application/json"],
                                body: .init(byteBuffer: ByteBuffer(data: body)))
            } catch is RequestGate.Busy {
                throw APIError(status: .serviceUnavailable, detail: "server busy — try again")
            } catch EngineError.licenseAckRequired(let b) {
                throw APIError(status: .forbidden, detail: licenseNotice(for: b))
            } catch let error as EngineError {
                throw speechAPIError(error)
            }
        }

        // Dialogue: two voices in one pass. Gloam Radio drives two-host
        // segments over this, so it cannot be Studio-only.
        router.get("v1/audio/dialogue/tags") { _, _ in
            // Clients render these as chips; free text would be spoken aloud,
            // which is why the list comes from the model and not a table here.
            DialogueTagsResponse(tags: try await loadDialogueTags(deps: deps))
        }

        router.post("v1/audio/dialogue") { request, context -> Response in
            let start = Date()
            let body = try await request.decode(as: DialogueBody.self, context: context)
            // Same contract as /v1/audio/speech since #28: an unusable request
            // is an explicit 4xx, never a quietly wrong take.
            let dialogue = DialogueRequest(
                turns: body.turns.map { DialogueTurn(speaker: $0.speaker, text: $0.text) },
                voices: body.voices ?? [],
                temperature: body.temperature, topK: body.top_k, cfgScale: body.cfg_scale,
                textTemperature: body.text_temperature, textTopK: body.text_top_k,
                audioTemperature: body.audio_temperature, audioTopK: body.audio_top_k,
                maxPadding: body.max_padding,
                keepPrefixAudio: body.keep_prefix_audio ?? false)
            let tags = Set(try await loadDialogueTags(deps: deps))
            let script: [String]
            do {
                script = try DialoguePlanner.script(for: dialogue, knownTags: tags)
            } catch {
                throw APIError(status: .badRequest,
                               detail: error.localizedDescription)
            }

            let prefixes = try await dialoguePrefixes(dialogue.voices, deps: deps)
            let providerRequest = ProviderDialogueRequest(
                dialogue, script: script, prefixes: prefixes)
            let rate = BackendID.dia2.spec.defaultSampleRate

            do {
                if body.stream == true {
                    let response = try await streamedDialogue(
                        request: providerRequest, sampleRate: rate, deps: deps)
                    deps.log.record(.init(
                        method: "POST", path: "/v1/audio/dialogue", status: 200,
                        model: BackendID.dia2.rawValue, voice: nil, instruct: nil,
                        durationMs: Int(Date().timeIntervalSince(start) * 1000)))
                    return response
                }
                let chunk: DialogueChunk
                do {
                    chunk = try await Task(priority: GloamEngine.modelWorkPriority) {
                        try await deps.gate.run {
                            return try await deps.modelWorkPermit.withModelPermit(
                                owner: "api", operation: "dialogue")
                            {
                                await deps.prepareTTS()
                                return try await deps.engine.synthesizeDialogue(
                                    backend: .dia2, request: providerRequest)
                            }
                        }
                    }.value
                } catch is RequestGate.Busy {
                    throw APIError(status: .serviceUnavailable, detail: "server busy — try again")
                }
                let wav = WAVEncoder.encode(pcm16: PCM16.data(from: chunk.samples),
                                            sampleRate: rate)
                deps.log.record(.init(
                    method: "POST", path: "/v1/audio/dialogue", status: 200,
                    model: BackendID.dia2.rawValue, voice: nil, instruct: nil,
                    durationMs: Int(Date().timeIntervalSince(start) * 1000)))
                return Response(status: .ok,
                                headers: [.contentType: "audio/wav"],
                                body: .init(byteBuffer: ByteBuffer(data: wav)))
            } catch EngineError.licenseAckRequired(let b) {
                throw APIError(status: .forbidden, detail: licenseNotice(for: b))
            } catch let error as EngineError {
                throw APIError(status: .internalServerError, detail: "\(error)")
            }
        }

        router.post("listen") { request, context in
            let req = try await request.decode(as: ListenRequest.self, context: context)
            // Clamped: these become Durations, which trap on overflow (see ListenLimits).
            let (maxSeconds, silenceSeconds) = ListenLimits.clamp(maxSeconds: req.maxSeconds,
                                                                  silenceSeconds: req.silenceSeconds)
            do {
                let text = try await deps.gate.run {
                    try await deps.listen(maxSeconds, silenceSeconds, req.language)
                }
                return TranscriptResponse(text: text)
            } catch is RequestGate.Busy {
                throw APIError(status: .serviceUnavailable, detail: "server busy — try again")
            } catch {
                logError("listen failed: \(error)")
                throw APIError(status: .internalServerError, detail: "listen failed: \(error)")
            }
        }

        // Lab: the in-app audio-comparison shelf, mirroring the `lab_*` MCP tools
        // for curl/API fallback. Same JSON in and out — the store work lives in
        // LabTools, called on the main actor since LabStore is @MainActor.
        router.post("v1/lab/groups") { request, context -> Response in
            let req = try await request.decode(as: LabGroupRequest.self, context: context)
            let out = try await mapLabErrors {
                try await MainActor.run {
                    try LabTools.setGroup(try LabTools.store(deps), heading: req.heading,
                                          listenFor: req.listen_for ?? "", id: req.id)
                }
            }
            return jsonResponse(out)
        }

        router.post("v1/lab/clips") { request, context -> Response in
            // A clip carries a whole WAV in `audio_b64`, so `request.decode`'s
            // default 2 MB body cap rejects real audio. Collect the body
            // directly at a Lab-sized limit (this is a local dev tool) the way
            // the MCP route does, then decode from the buffer.
            var buffer = try await request.body.collect(upTo: maxLibraryBodyBytes)
            guard let data = buffer.readData(length: buffer.readableBytes),
                  let req = try? JSONDecoder().decode(LabClipRequest.self, from: data)
            else {
                throw APIError(status: .badRequest, detail: "invalid lab clip body")
            }
            let out = try await mapLabErrors {
                try await MainActor.run {
                    try LabTools.putClip(try LabTools.store(deps),
                                         groupID: req.group_id, groupHeading: req.group_heading,
                                         label: req.label, note: req.note,
                                         audioB64: req.audio_b64, path: req.path, source: .mcp)
                }
            }
            return jsonResponse(out)
        }

        router.get("v1/lab/list") { _, _ -> Response in
            let out = try await mapLabErrors {
                try await MainActor.run { LabTools.list(try LabTools.store(deps)) }
            }
            return jsonResponse(out)
        }

        router.get("v1/lab/feedback") { request, _ -> Response in
            let groupID = request.uri.queryParameters["group_id"].map(String.init)
            let data = try await mapLabErrors {
                try await MainActor.run {
                    try LabTools.feedbackJSON(try LabTools.store(deps), groupID: groupID)
                }
            }
            return Response(status: .ok,
                            headers: [.contentType: "application/json"],
                            body: .init(byteBuffer: ByteBuffer(data: data)))
        }

        router.delete("v1/lab/groups/:id") { _, context -> Response in
            let id = try context.parameters.require("id")
            try await mapLabErrors {
                try await MainActor.run { try LabTools.deleteGroup(try LabTools.store(deps), groupID: id) }
            }
            return jsonResponse(Data(#"{"ok":true}"#.utf8))
        }

        router.delete("v1/lab/clips/:id") { _, context -> Response in
            let id = try context.parameters.require("id")
            try await mapLabErrors {
                try await MainActor.run { try LabTools.deleteClip(try LabTools.store(deps), clipID: id) }
            }
            return jsonResponse(Data(#"{"ok":true}"#.utf8))
        }

        return router
    }

    /// Library bodies carry whole recordings and packs as base64 (a normal 3.5 MB pack is 4.7 MB of JSON),
    /// and `request.decode` stops at the framework's 2 MB default, so they are collected at this ceiling
    /// instead — the same one the Lab and variant routes use. A local tool, not an upload endpoint.
    static let maxLibraryBodyBytes = 64 * 1024 * 1024

    static func decodeLargeBody<T: Decodable>(_ type: T.Type, from request: Request) async throws -> T {
        var buffer = try await request.body.collect(upTo: maxLibraryBodyBytes)
        guard let data = buffer.readData(length: buffer.readableBytes),
              let value = try? JSONDecoder().decode(type, from: data) else {
            throw APIError(status: .badRequest, detail: "request body is not valid JSON for this route")
        }
        return value
    }

    /// Renders `script` on qwen3-design from `instruct` and saves it as a new voice — the one call behind
    /// `POST /voices/design` and the `design_voice` MCP tool. The saved reference is the render itself
    /// (script as its transcript), the instruct is kept in `engines/qwen3-design/voice.json`.
    static func designVoice(_ req: VoiceDesignRequest, deps: APIDependencies) async throws -> VoiceMeta {
        func blank(_ s: String) -> Bool { s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !blank(req.name) else { throw APIError(status: .badRequest, detail: "name is empty") }
        guard !blank(req.instruct) else { throw APIError(status: .badRequest, detail: "instruct is empty") }
        guard !blank(req.script) else { throw APIError(status: .badRequest, detail: "script is empty") }
        // Fail on a taken name before spending a render on it.
        let slug = try mapStoreErrors { try Slug.slugify(req.name) }
        guard deps.voices.locate(slug) == nil else {
            throw APIError(status: .conflict, detail: "voice '\(slug)' already exists")
        }
        let backend = BackendID.qwenDesign
        let synth = SynthesisRequest(text: req.script, refAudioPath: nil, refText: nil,
                                     emotion: .neutral, speed: 1.0,
                                     instruct: req.instruct, language: req.language)
        let result: SynthesisResult
        do {
            let lane = deps.speechLane(for: backend)
            result = try await Task(priority: GloamEngine.modelWorkPriority) {
                try await lane.gate.run {
                    return try await deps.modelWorkPermit.withModelPermit(
                        owner: "api", operation: "design voice")
                    {
                        await lane.prepare()
                        return try await lane.engine.synthesize(backend: backend, request: synth)
                    }
                }
            }.value
        } catch is RequestGate.Busy {
            throw APIError(status: .serviceUnavailable, detail: "server busy — try again")
        } catch EngineError.licenseAckRequired(let b) {
            throw APIError(status: .forbidden, detail: licenseNotice(for: b))
        } catch let error as EngineError {
            throw speechAPIError(error)
        }
        let wav = WAVEncoder.encode(pcm16: PCM16.data(from: result.samples), sampleRate: result.sampleRate)
        let direction = try JSONEncoder().encode(["instruct": req.instruct])
        return try mapStoreErrors {
            var meta = try deps.voices.save(name: req.name, refWav: wav, refText: req.script,
                                            engines: [backend.rawValue: ["voice.json": direction]])
            if let persona = req.persona { meta = try deps.voices.setPersona(meta.slug, persona: persona) }
            return meta
        }
    }

    /// Evicts the resident models `target` names from the server's engine and
    /// reports what actually went, plus `/health`'s memory figure. Shared by
    /// `POST /v1/models/unload` and the `unload_models` MCP tool.
    ///
    /// - tts: `evictTTSWhenIdle` — an in-flight speech/dialogue render finishes
    ///   first; an active chat stream is NOT waited on (TTS eviction never is).
    /// - llm: `unloadLLMWhenIdle` — chained onto the engine's task tail, which
    ///   a chat stream holds for its whole reply, so an in-flight
    ///   /v1/chat/completions (streamed or not) completes before the model goes.
    /// - all: LLM first, then TTS, so a live stream's interleaved speech isn't
    ///   evicted mid-reply only to reload for the next sentence.
    static func unloadModels(_ target: UnloadTarget, deps: APIDependencies) async -> UnloadResponse {
        var unloaded: [String] = []
        if target != .tts, let llm = await deps.engine.unloadLLMWhenIdle() {
            unloaded.append(llm.rawValue)
        }
        if target != .llm, let tts = await deps.engine.evictTTSWhenIdle() {
            unloaded.append(tts.rawValue)
        }
        return UnloadResponse(unloaded: unloaded, memGb: memGb())
    }

    /// Wrap already-serialized JSON bytes in a 200 response — the Lab routes hand
    /// back JSON that LabTools built.
    static func jsonResponse(_ data: Data) -> Response {
        Response(status: .ok,
                 headers: [.contentType: "application/json"],
                 body: .init(byteBuffer: ByteBuffer(data: data)))
    }

    /// LabTools.Error → FastAPI-parity status + detail. `.unknownGroup` is a 404
    /// (the named group isn't there); `.badInput` a 400 (a caller mistake);
    /// `.disabled` a 503 (Lab is off — the surface exists but is not serving).
    static func mapLabErrors<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() }
        catch let error as LabTools.Error {
            switch error {
            case .unknownGroup:
                throw APIError(status: .notFound, detail: error.description)
            case .badInput:
                throw APIError(status: .badRequest, detail: error.description)
            case .disabled:
                throw APIError(status: .serviceUnavailable, detail: error.description)
            }
        }
    }

    /// StudioError → FastAPI-parity status + detail strings.
    static func mapStoreErrors<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let error as StudioError {
            switch error {
            case .invalidName(let name):
                throw APIError(status: .badRequest,
                               detail: "name '\(name)' produces an empty slug")
            case .voiceExists(let slug):
                throw APIError(status: .conflict, detail: "voice '\(slug)' already exists")
            case .voiceNotFound(let slug):
                throw APIError(status: .notFound, detail: "voice '\(slug)' not found")
            case .invalidArchive(let message):
                // "archive meta.json has no voice name" → pass through exactly.
                // "not a valid .gvoice archive: ..." → pass through (already prefixed by GVoice.import).
                // Anything else → add the prefix.
                if message.hasPrefix("not a valid .gvoice archive") || message == "archive meta.json has no voice name" {
                    throw APIError(status: .badRequest, detail: message)
                } else {
                    throw APIError(status: .badRequest,
                                   detail: "not a valid .gvoice archive: \(message)")
                }
            case .historyEntryNotFound(let id):
                throw APIError(status: .notFound,
                               detail: "history entry '\(id)' not found")
            case .invalidRefAudio(let message):
                throw APIError(status: .badRequest, detail: message)
            }
        }
    }
}

/// Requires `Authorization: Bearer <token>` on every route except `/health`
/// when `authToken()` is non-nil (LAN mode). Loopback-only mode leaves
/// `authToken` at its `{ nil }` default, so nothing changes there. Full-string
/// `==` only — no prefix matching.
struct APIAuthMiddleware<Context: RequestContext>: RouterMiddleware {
    let authToken: @Sendable () -> String?
    func handle(_ request: Request, context: Context,
                next: (Request, Context) async throws -> Response) async throws -> Response {
        guard let token = authToken(), request.uri.path != "/health" else {
            return try await next(request, context)
        }
        guard let header = request.headers[.authorization],
              header == "Bearer \(token)" else {
            let body = try JSONEncoder().encode(["error": "unauthorized"])
            var headers = HTTPFields()
            headers[.contentType] = "application/json"
            headers[.contentLength] = String(body.count)
            return Response(status: .unauthorized, headers: headers,
                            body: .init(byteBuffer: ByteBuffer(data: body)))
        }
        return try await next(request, context)
    }
}

/// Logs method/path/status/duration for every request. The speech handler adds a
/// richer entry on success/503; this catches everything else (errors, health, CRUD)
/// and speech-endpoint errors (4xx/5xx thrown as APIError).
struct APILogMiddleware<Context: RequestContext>: RouterMiddleware {
    let log: APILog
    func handle(_ request: Request, context: Context,
                next: (Request, Context) async throws -> Response) async throws -> Response {
        let start = ContinuousClock.now
        let isManagedRoute = request.uri.path == "/v1/audio/speech"
            || request.uri.path == "/v1/chat/completions"
        do {
            let response = try await next(request, context)
            if !isManagedRoute {
                let ms = Int(start.duration(to: .now) / .milliseconds(1))
                log.record(.init(method: "\(request.method)", path: request.uri.path,
                                 status: Int(response.status.code), durationMs: ms))
            }
            return response
        } catch {
            let apiError = error as? APIError
            let status = apiError?.status.code ?? 500
            log.record(.init(method: "\(request.method)", path: request.uri.path,
                             status: Int(status), note: apiError?.detail ?? "\(error)"))
            throw error
        }
    }
}

/// The tag vocabulary, as chips a client can offer rather than free text.
struct DialogueTagsResponse: ResponseEncodable {
    let tags: [String]
}

/// A speaker's conditioning clip, or nil. A voice with no reference audio —
/// or no word timings for it — conditions nothing rather than failing the
/// request: unconditioned Dia2 is valid, it just varies.
private func dialoguePrefixes(_ voices: [String?],
                              deps: APIDependencies) async throws -> [DialoguePrefix?] {
    var prefixes: [DialoguePrefix?] = []
    var aligner: (any WordAligning)?
    for slug in voices.prefix(2) {
        guard let slug else { prefixes.append(nil); continue }
        guard let entry = try? deps.voices.entry(slug) else {
            throw APIError(status: .badRequest, detail: "Unknown voice: \(slug)")
        }
        guard let refURL = entry.engines["dia2"]?["ref.wav"] ?? entry.refURL else {
            prefixes.append(nil); continue
        }
        if aligner == nil { aligner = await deps.makeAligner() }
        let words = (try? await Dia2Alignment.resolve(slug, in: deps.voices,
                                                      using: aligner!)) ?? []
        guard !words.isEmpty,
              let samples = try? RefAudioCombiner.decodeMono(
                  try Data(contentsOf: refURL),
                  sampleRate: Double(BackendID.dia2.spec.defaultSampleRate))
        else { prefixes.append(nil); continue }
        prefixes.append(DialoguePrefix(
            samples: samples,
            words: words.map { AlignedWordTiming(text: $0.w, start: $0.start, end: $0.end) }))
    }
    // Dia2 cannot condition speaker 2 alone, so a missing first prefix drops
    // the second rather than misassigning it.
    if case .some(nil) = prefixes.first {
        prefixes = Array(repeating: nil, count: prefixes.count)
    }
    return prefixes
}

/// How an `EngineError` from the speech route reaches the client: a missing
/// model set is a 503 (the server cannot serve it right now), everything else a 500 with its reason.
func speechAPIError(_ error: EngineError) -> APIError {
    switch error {
    case .modelNotInstalled:
        return APIError(status: .serviceUnavailable, detail: error.localizedDescription)
    default:
        return APIError(status: .internalServerError, detail: "\(error)")
    }
}

/// One piece of a streamed speech response: PCM16 bytes at `sampleRate`.
struct SpeechPiece: Sendable {
    let sampleRate: Int
    let pcm: Data
}

/// The not-yet-sent remainder of a streamed speech response. A class so the
/// response body (a `@Sendable` closure) can own the iterator.
private final class SpeechPieces: @unchecked Sendable {
    var iterator: AsyncThrowingStream<SpeechPiece, Error>.AsyncIterator
    init(_ stream: AsyncThrowingStream<SpeechPiece, Error>) { iterator = stream.makeAsyncIterator() }
    func next() async throws -> SpeechPiece? { try await iterator.next() }
}

private actor StreamCompletionCount {
    private var value = 0
    func set(_ value: Int) { self.value = value }
    func get() -> Int { value }
}

/// `stream: true` on /v1/audio/speech: renders through the engine's streaming
/// path and sends a streaming WAV.
///
/// Admission matches the whole-take route: the request holds the gate for the
/// whole render, so bursts still queue (up to the gate's limit) and overflow is
/// a 503. Nothing is sent until the FIRST audio exists, which is what lets a
/// model that is not installed, a voice that cannot be used, or a busy server
/// still be an ordinary 4xx/5xx instead of a 200 with a broken body. A failure
/// after that cuts the stream (the headers are out) and is logged.
///
/// Backends without a native stream (and requests with `speed` != 1 or `fx`,
/// which are whole-take effects) render whole and arrive as one piece.
private func streamedSpeech(backend: BackendID, request: SynthesisRequest, gainDb: Double,
                            deps: APIDependencies) async throws -> Response {
    let (pieces, continuation) = AsyncThrowingStream<SpeechPiece, Error>.makeStream()
    let lane = deps.speechLane(for: backend)
    let work = Task(priority: GloamEngine.modelWorkPriority) {
        do {
            try await lane.gate.run {
                try await deps.modelWorkPermit.withModelPermit(
                    owner: "api", operation: "stream speech")
                {
                    await lane.prepare()
                    for try await chunk in await lane.engine.synthesizeStreamInterleaved(
                        backend: backend, request: request)
                    {
                        let samples = AudioAssembler.applyGain(floats: chunk.samples, db: gainDb)
                        continuation.yield(SpeechPiece(sampleRate: chunk.sampleRate,
                                                       pcm: PCM16.data(from: samples)))
                    }
                }
            }
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }
    // Client gone (or the body finished): stop rendering.
    continuation.onTermination = { _ in work.cancel() }
    let source = SpeechPieces(pieces)
    let first: SpeechPiece?
    do {
        first = try await source.next()
    } catch is RequestGate.Busy {
        throw APIError(status: .serviceUnavailable, detail: "server busy — try again")
    }
    guard let first else {
        throw APIError(status: .internalServerError, detail: "\(backend.rawValue) rendered no audio")
    }
    return streamingSpeechResponse(first: first) { try await source.next() }
}

/// The streaming WAV for `streamedSpeech`: header (open-ended sizes) at the
/// first piece's sample rate, then every piece's PCM as it comes.
func streamingSpeechResponse(first: SpeechPiece,
                             next: @escaping @Sendable () async throws -> SpeechPiece?) -> Response {
    return Response(
        status: .ok,
        headers: [.contentType: "audio/wav", .cacheControl: "no-cache"],
        body: ResponseBody { writer in
            try await writer.write(ByteBuffer(data: WAVEncoder.streamingHeader(sampleRate: first.sampleRate)))
            try await writer.write(ByteBuffer(data: first.pcm))
            do {
                while let piece = try await next() {
                    try await writer.write(ByteBuffer(data: piece.pcm))
                }
            } catch {
                APIRouter.logError("/v1/audio/speech stream cut after headers: \(error)")
                throw error
            }
            try await writer.finish(nil)
        })
}

private func loadDialogueTags(deps: APIDependencies) async throws -> [String] {
    try await deps.modelWorkPermit.withModelPermit(owner: "api", operation: "load dialogue tags") {
        await deps.prepareTTS()
        return try await deps.engine.nonverbalTags(backend: .dia2)
    }
}

private func streamedDialogue(request: ProviderDialogueRequest, sampleRate: Int,
                              deps: APIDependencies) async throws -> Response {
    let (pieces, continuation) = AsyncThrowingStream<SpeechPiece, Error>.makeStream()
    let work = Task(priority: GloamEngine.modelWorkPriority) {
        do {
            try await deps.gate.run {
                try await deps.modelWorkPermit.withModelPermit(owner: "api", operation: "stream dialogue") {
                    await deps.prepareTTS()
                    try await deps.engine.streamFiniteDialogue(backend: .dia2, request: request) { chunk in
                        continuation.yield(SpeechPiece(sampleRate: sampleRate,
                                                       pcm: PCM16.data(from: chunk.samples)))
                    }
                }
            }
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }
    continuation.onTermination = { _ in work.cancel() }
    let source = SpeechPieces(pieces)
    let first: SpeechPiece?
    do {
        first = try await source.next()
    } catch is RequestGate.Busy {
        throw APIError(status: .serviceUnavailable, detail: "server busy — try again")
    }
    guard let first else {
        throw APIError(status: .internalServerError, detail: "dialogue rendered no audio")
    }
    return streamingSpeechResponse(first: first) { try await source.next() }
}

/// `stream: true` on /v1/chat/completions: server-sent events straight off
/// `GloamEngine.chatStream`. The stream takes the injected model-work permit
/// for decode and leaves the HTTP request gate available for other requests.
private func streamedChatCompletion(backend: LLMBackendID, request: ChatRequest,
                                    temporaryImages: [URL], start: Date,
                                    deps: APIDependencies) throws -> Response {
    let model = backend.rawValue
    let (frames, continuation) = AsyncThrowingStream<ByteBuffer, Error>.makeStream()
    let work = Task(priority: GloamEngine.modelWorkPriority) {
        defer { temporaryImages.forEach { try? FileManager.default.removeItem(at: $0) } }
        let completionTokens = StreamCompletionCount()
        do {
            try await deps.modelWorkPermit.withModelPermit(
                owner: "api", operation: "stream chat completion")
            {
                var first = true
                for try await event in await deps.engine.chatStream(backend: backend, request: request) {
                    switch event {
                    case .delta(let text):
                        guard !text.isEmpty else { continue }
                        continuation.yield(ByteBuffer(string: try ChatCompletionChunk.delta(model: model, text: text, first: first).sseFrame()))
                        first = false
                    case .finished(let result):
                        await completionTokens.set(result.usage.completionTokens)
                        continuation.yield(ByteBuffer(string: try ChatCompletionChunk.stop(
                            model: model, promptTokens: result.usage.promptTokens,
                            completionTokens: result.usage.completionTokens).sseFrame()))
                    }
                }
            }
            continuation.yield(ByteBuffer(string: "data: [DONE]\n\n"))
            deps.log.record(.init(
                method: "POST", path: "/v1/chat/completions", status: 200,
                model: model, voice: nil, instruct: "stream",
                durationMs: Int(Date().timeIntervalSince(start) * 1000)))
            continuation.finish()
        } catch {
            // Headers are already out, so the failure travels in-band.
            let detail = "chat failed for \(model): \(error)"
            APIRouter.logError("\(detail) (stream, \(await completionTokens.get()) tokens out)")
            let payload = (try? JSONSerialization.data(withJSONObject: ["error": ["message": detail]])) ?? Data()
            continuation.yield(ByteBuffer(string: "data: " + String(decoding: payload, as: UTF8.self) + "\n\n"))
            continuation.finish()
        }
    }
    continuation.onTermination = { _ in work.cancel() }
    return Response(status: .ok,
                    headers: [.contentType: "text/event-stream", .cacheControl: "no-cache"],
                    body: .init(asyncSequence: frames))
}
