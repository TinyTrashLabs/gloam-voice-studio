import XCTest
import ZIPFoundation
@testable import GVoiceKit
@testable import StudioKit

final class GVoiceTests: XCTestCase {
    var dir: URL!
    var lib: VoiceLibrary!

    /// Stands in for a Supertonic style: the shape the app cares about is the
    /// two tensor blocks, not the floats.
    static let style = Data(#"{"style_ttl":{"dims":[1,50,256]},"style_dp":{"dims":[1,8,16]}}"#.utf8)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gvoice-\(UUID().uuidString)")
        lib = VoiceLibrary(directory: dir)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func manifest(_ pack: Data) throws -> GVoice.Manifest {
        let archive = try Archive(data: pack, accessMode: .read)
        var out = Data()
        _ = try archive.extract(archive["manifest.json"]!) { out.append($0) }
        return try JSONDecoder().decode(GVoice.Manifest.self, from: out)
    }

    private func members(_ pack: Data) throws -> Set<String> {
        Set(try Archive(data: pack, accessMode: .read).map(\.path))
    }

    // MARK: round trips

    func testExportImportRoundTrip() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1, 2, 3, 4]), refText: "hello there")
        let pack = try GVoice.export("cruz", from: lib)
        try lib.delete("cruz")
        let meta = try GVoice.import(pack, into: lib)
        XCTAssertEqual(meta.name, "Cruz")
        XCTAssertEqual(meta.slug, "cruz")
        XCTAssertEqual(meta.refText, "hello there")
        XCTAssertEqual(try Data(contentsOf: try lib.get("cruz").refURL), Data([1, 2, 3, 4]))
    }

    func testDia2ReferenceAndAlignmentRoundTripTogether() throws {
        let alignment = try JSONEncoder().encode([AlignedWord(w: "clip", start: 0, end: 0.2)])
        _ = try lib.save(name: "Cruz", refWav: Data([1, 2]), refText: "master recording",
            engines: ["dia2": ["ref.wav": Data([3, 4]), "alignment.json": alignment]])
        let pack = try GVoice.export("cruz", from: lib)
        XCTAssertEqual(Set(try manifest(pack).engines?["dia2"]?["base"] ?? []),
            ["engines/dia2/ref.wav", "engines/dia2/alignment.json"])
        let destination = VoiceLibrary(directory: dir.appendingPathComponent("imported"))
        _ = try GVoice.import(pack, into: destination)
        let clip = try XCTUnwrap(Dia2Alignment.referenceURL("cruz", in: destination))
        XCTAssertEqual(try Data(contentsOf: clip), Data([3, 4]))
        XCTAssertEqual(Dia2Alignment.cached("cruz", in: destination)?.map(\.w), ["clip"])
        XCTAssertEqual(try Data(contentsOf: try destination.get("cruz").refURL), Data([1, 2]))
    }

    func testManifestCarriesTheCurrentVersion() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "")
        XCTAssertEqual(try manifest(try GVoice.export("cruz", from: lib)).gvoice, 2)
    }

    // MARK: voices that are not recordings

    func testSaveWithoutReferenceAudio() throws {
        let meta = try lib.save(name: "Billie Frost", refWav: nil, refText: "",
                                engines: ["supertonic-3": ["style.json": Self.style]])
        XCTAssertEqual(meta.slug, "billie-frost")
        let entry = try lib.entry("billie-frost")
        XCTAssertNil(entry.refURL)
        XCTAssertNotNil(entry.engines["supertonic-3"]?["style.json"])
    }

    func testSaveWithNeitherAudioNorAssetsThrows() {
        XCTAssertThrowsError(try lib.save(name: "Empty", refWav: nil, refText: ""))
    }

    func testStyleOnlyPackRoundTrips() throws {
        _ = try lib.save(name: "Billie", refWav: nil, refText: "",
                         engines: ["supertonic-3": ["style.json": Self.style]])
        let pack = try GVoice.export("billie", from: lib)
        XCTAssertEqual(try members(pack), ["manifest.json", "engines/supertonic-3/style.json"])
        try lib.delete("billie")
        let meta = try GVoice.import(pack, into: lib)
        XCTAssertEqual(meta.slug, "billie")
        XCTAssertNil(try lib.entry("billie").refURL)
    }

    // MARK: source audio

    func testExportCarriesSourceAndEngines() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "hi",
                         engines: ["supertonic-3": ["style.json": Self.style]])
        let pack = try GVoice.export("cruz", from: lib)
        XCTAssertEqual(try members(pack),
                       ["manifest.json", "source/ref.wav", "engines/supertonic-3/style.json"])
        let m = try manifest(pack)
        XCTAssertEqual(m.source?["base"]?.audio, "source/ref.wav")
        XCTAssertEqual(m.engines?["supertonic-3"]?["base"], ["engines/supertonic-3/style.json"])
    }

    /// A pack is handed to another PERSON, so members that only mean something
    /// on the exporter's own machine must not ride along: an `elevenlabs`
    /// voiceId resolves against the exporter's account alone, and
    /// kokoro/qwen3-design are preset/instruct engines that cannot be the cloned
    /// identity the pack exists for. The local library keeps them either way.
    func testExportStripsEnginesThatCannotTravel() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "hi", engines: [
            "supertonic": ["style.json": Self.style],
            "elevenlabs": ["voice.json": Data(#"{"voiceId":"abc123"}"#.utf8)],
            "kokoro": ["voice.json": Data(#"{"speaker":"am_onyx"}"#.utf8)],
            "qwen3-design": ["voice.json": Data(#"{"instruct":"a warm host"}"#.utf8)],
        ])
        let pack = try GVoice.export("cruz", from: lib)

        XCTAssertEqual(try members(pack).sorted(),
                       ["engines/supertonic/style.json", "manifest.json", "source/ref.wav"])
        XCTAssertEqual(Set(try manifest(pack).engines?.keys ?? [:].keys), ["supertonic"])
        // The account-scoped id must not survive anywhere in the bytes, manifest
        // or member — this is the half that would leak.
        XCTAssertFalse(String(decoding: pack, as: UTF8.self).contains("abc123"))

        // Stripped on the way OUT only: the studio still auditions with them.
        XCTAssertEqual(Set(try lib.entry("cruz").engines.keys),
                       ["supertonic", "elevenlabs", "kokoro", "qwen3-design"])
    }

    /// The defect that took gvoice to 2: a rendition of more than one file
    /// (lux-tts is window audio + its transcript) wrote every file into the zip
    /// but could name only one in the manifest, so import dropped the rest.
    func testMultiFileEngineRenditionSurvivesRoundTrip() throws {
        _ = try lib.save(
            name: "Cruz", refWav: Data([1]), refText: "hi",
            engines: ["lux-tts": ["ref.wav": Data([2]), "voice.json": Self.style]])
        let pack = try GVoice.export("cruz", from: lib)
        let listed = try manifest(pack).engines?["lux-tts"]?["base"] ?? []
        XCTAssertEqual(listed.sorted(),
                       ["engines/lux-tts/ref.wav", "engines/lux-tts/voice.json"])

        let other = VoiceLibrary(directory: dir.appendingPathComponent("other"))
        let meta = try GVoice.import(pack, into: other)
        let installed = try other.entry(meta.slug).engines["lux-tts"] ?? [:]
        XCTAssertEqual(Set(installed.keys), ["ref.wav", "voice.json"])
    }

    func testExportWithoutSourceOmitsAudio() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "hi",
                         engines: ["supertonic-3": ["style.json": Self.style]])
        let pack = try GVoice.export("cruz", from: lib, includeSource: false)
        XCTAssertFalse(try members(pack).contains("source/ref.wav"))
        XCTAssertTrue(try members(pack).contains("engines/supertonic-3/style.json"))
        XCTAssertEqual(try manifest(pack).source, [:])
    }

    // MARK: variants

    func testExportGathersEmotionVariants() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "calm")
        try lib.saveAt(slug: "cruz-hype", name: "Cruz hype", refWav: Data([2]), refText: "loud",
                       variantOf: "cruz")
        let pack = try GVoice.export("cruz", from: lib)
        XCTAssertEqual(try manifest(pack).variants, ["base", "hype"])
        XCTAssertTrue(try members(pack).contains("source/ref-hype.wav"))
    }

    func testImportRoundTripsVariants() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "calm")
        try lib.saveAt(slug: "cruz-hype", name: "Cruz hype", refWav: Data([2]), refText: "loud",
                       variantOf: "cruz")
        let pack = try GVoice.export("cruz", from: lib)
        try lib.delete("cruz")
        XCTAssertThrowsError(try lib.get("cruz-hype"), "a take goes with its voice")
        _ = try GVoice.import(pack, into: lib)
        XCTAssertEqual(try lib.resolve("cruz", emotion: .hype).meta.slug, "cruz-hype")
        XCTAssertEqual(try Data(contentsOf: try lib.get("cruz-hype").refURL), Data([2]))
    }

    func testBreezeDirectionTravelsPerVariantInItsEngineMember() throws {
        _ = try lib.save(name: "Benson", refWav: Data([1]), refText: "hi")
        try lib.saveAt(slug: "benson-long", name: "Benson long", refWav: Data([2]), refText: "hello",
                       variantOf: "benson")
        let accent = VoiceDirection(instruct: "Speaks English with an Argentine accent.", cfgScale: 2)
        let warm = VoiceDirection(instruct: "Warm and unhurried.")
        try lib.setDirection("benson", engine: "breeze-tts-2", accent)
        try lib.setDirection("benson-long", engine: "breeze-tts-2", warm)
        let pack = try GVoice.export("benson", from: lib)
        let breeze = try manifest(pack).engines?["breeze-tts-2"]
        XCTAssertEqual(breeze?.keys.sorted(), ["base", "long"])
        for paths in breeze?.values.map({ $0 }) ?? [] {
            XCTAssertTrue(try members(pack).isSuperset(of: paths))
        }
        try lib.delete("benson")
        _ = try GVoice.import(pack, into: lib)
        XCTAssertEqual(lib.direction(for: "benson", engine: "breeze-tts-2"), accent)
        XCTAssertEqual(lib.direction(for: "benson-long", engine: "breeze-tts-2"), warm)
    }

    func testVariantStyleFilenamesCarrySuffix() throws {
        _ = try lib.save(name: "Cruz", refWav: nil, refText: "",
                         engines: ["supertonic-3": ["style.json": Self.style]])
        try lib.saveAt(slug: "cruz-hype", name: "Cruz hype", refWav: nil, refText: "",
                       variantOf: "cruz", engines: ["supertonic-3": ["style.json": Self.style]])
        let m = try members(try GVoice.export("cruz", from: lib))
        XCTAssertTrue(m.contains("engines/supertonic-3/style.json"))
        XCTAssertTrue(m.contains("engines/supertonic-3/style-hype.json"))
    }

    func testATakesEngineFilesInstallUnderTheirPlainNames() throws {
        // A take's lux-tts window is engines/lux-tts/voice-hype.json in the
        // pack; installed as that name, lux looked up voice.json, missed, and
        // the take rendered from its base's window.
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "calm",
                         engines: ["lux-tts": ["voice.json": Data("{}".utf8)]])
        try lib.saveAt(slug: "cruz-hype", name: "Cruz hype", refWav: Data([2]), refText: "loud",
                       variantOf: "cruz", engines: ["lux-tts": ["voice.json": Data(#"{"h":1}"#.utf8),
                                                                "ref.wav": Data([3])]])
        let pack = try GVoice.export("cruz", from: lib)
        try lib.delete("cruz")
        _ = try GVoice.import(pack, into: lib)
        XCTAssertEqual(try lib.entry("cruz-hype").engines["lux-tts"]?.keys.sorted(),
                       ["ref.wav", "voice.json"])
        XCTAssertEqual(GVoice.unstem("style-hype.json", key: "hype"), "style.json")
        XCTAssertEqual(GVoice.unstem("style.json", key: "hype"), "style.json", "foreign names kept")
        XCTAssertEqual(GVoice.unstem("voice-hype.json", key: "base"), "voice-hype.json")
        XCTAssertEqual(GVoice.unstem("-hype.json", key: "hype"), "-hype.json", "never an empty name")
    }

    // MARK: forward compatibility

    func testImportKeepsUnrecognisedEngine() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "hi",
                         engines: ["engine-from-2027": ["blob.bin": Data([9])]])
        let pack = try GVoice.export("cruz", from: lib)
        try lib.delete("cruz")
        _ = try GVoice.import(pack, into: lib)
        XCTAssertNotNil(try lib.entry("cruz").engines["engine-from-2027"]?["blob.bin"])
    }

    // MARK: rejections

    func testImportRejectsUnknownVersion() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"{"gvoice":99,"name":"X"}"#.utf8)),
        ])
        XCTAssertThrowsError(try GVoice.import(pack, into: lib)) {
            guard case .invalidArchive(let m) = $0 as? StudioError else {
                return XCTFail("expected invalidArchive, got \($0)")
            }
            XCTAssertTrue(m.contains("unsupported"), m)
        }
    }

    func testImportRejectsPackWithoutManifest() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("meta.json", Data(#"{"name":"X"}"#.utf8)),
            ("ref.wav", Data([1])),
        ])
        XCTAssertThrowsError(try GVoice.import(pack, into: lib)) {
            guard case .invalidArchive(let m) = $0 as? StudioError else {
                return XCTFail("expected invalidArchive, got \($0)")
            }
            XCTAssertTrue(m.contains("no manifest.json"), m)
        }
    }

    /// A dangling member reference degrades to "skip that one asset" (Rule
    /// 1/2's graceful-degradation philosophy), not a hard failure — as long as
    /// something else in the base variant is actually installable.
    func testImportSkipsDanglingSourceMemberWhenOtherAssetsExist() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"X","variants":["base"],
             "source":{"base":{"audio":"source/ref.wav"}},
             "engines":{"supertonic":{"base":["engines/supertonic/style.json"]}}}
            """#.utf8)),
            ("engines/supertonic/style.json", Self.style),
        ])
        let meta = try GVoice.import(pack, into: lib)
        XCTAssertNil(try lib.entry(meta.slug).refURL)
        XCTAssertNotNil(try lib.entry(meta.slug).engines["supertonic"]?["style.json"])
    }

    /// If EVERY asset in the base variant is dangling, there is nothing left
    /// to install — that still throws, just for "no base variant" rather than
    /// the specific dangling reference (which was silently skipped).
    func testImportThrowsWhenAllBaseAssetsAreDangling() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"X","variants":["base"],"source":{"base":{"audio":"source/ref.wav"}}}
            """#.utf8)),
        ])
        XCTAssertThrowsError(try GVoice.import(pack, into: lib)) {
            guard case .invalidArchive(let m) = $0 as? StudioError else {
                return XCTFail("expected invalidArchive, got \($0)")
            }
            XCTAssertTrue(m.contains("no base variant"), m)
        }
    }

    // MARK: the pack's slug

    private func renamedPack(slug: String?, name: String) throws -> Data {
        let slugField = slug.map { #","slug":"\#($0)""# } ?? ""
        return try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"\#(name)"\#(slugField),"variants":["base","excited"],
             "source":{"base":{"audio":"source/base.wav","text":"hi"},
                       "excited":{"audio":"source/excited.wav","text":"hi!"}}}
            """#.utf8)),
            ("source/base.wav", Data([1, 2])),
            ("source/excited.wav", Data([3, 4])),
        ])
    }

    /// A display name can change while the voice keeps its address: the
    /// included "Billie Frost" became "Billie" and must still install at
    /// billie-frost (the slug the apps look for), takes and all.
    func testImportKeepsThePacksSlugWhenTheNameChanged() throws {
        let meta = try GVoice.import(try renamedPack(slug: "billie-frost", name: "Billie"), into: lib)
        XCTAssertEqual(meta.slug, "billie-frost")
        XCTAssertEqual(meta.name, "Billie")
        XCTAssertNoThrow(try lib.get("billie-frost"))
        XCTAssertNoThrow(try lib.get("billie-frost-excited"))
        XCTAssertThrowsError(try lib.get("billie"))
    }

    /// No slug, or one that isn't a slug (it comes from a zip someone sent
    /// us): named from the display name, as before.
    func testImportIgnoresAMissingOrMalformedSlug() throws {
        XCTAssertEqual(try GVoice.import(try renamedPack(slug: nil, name: "Ada Lane"), into: lib).slug, "ada-lane")
        for bad in ["../escape", "Billie", "a--b", "-a", "a b"] {
            let other = VoiceLibrary(directory: dir.appendingPathComponent(UUID().uuidString))
            XCTAssertEqual(try GVoice.import(try renamedPack(slug: bad, name: "Ada Lane"), into: other).slug,
                           "ada-lane", bad)
        }
    }

    // MARK: byte budgets (zip bombs: headers lie, so the inflated bytes are what count)

    func testImportSkipsAMemberThatInflatesPastItsLimitDespiteItsHeader() throws {
        let bomb = Data(repeating: 0, count: 1_000_000)
        let pack = try GVoiceExtractionBudgetTestsSupport.lyingPack([
            ("manifest.json", Data(#"{"gvoice":2,"name":"Bomb","avatar":"avatar.png","source":{"base":{"audio":"source/ref.wav","text":"hi"}}}"#.utf8)),
            ("source/ref.wav", Data([1, 2, 3])),
            ("avatar.png", bomb),
        ], lieAbout: "avatar.png", declared: 8)
        let meta = try GVoice.import(pack, into: lib, limits: .init(entryBytes: 64_000))
        XCTAssertEqual(meta.slug, "bomb")
        XCTAssertNil(lib.avatarURL("bomb"))
    }

    func testImportFailsWhenThePackInflatesPastTheTotalBudget() throws {
        let take = Data(repeating: 7, count: 4_000)
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"Big","variants":["base","a","b"],
             "source":{"base":{"audio":"source/ref.wav"},"a":{"audio":"source/a.wav"},
                       "b":{"audio":"source/b.wav"}}}
            """#.utf8)),
            ("source/ref.wav", take), ("source/a.wav", take), ("source/b.wav", take),
        ])
        XCTAssertThrowsError(try GVoice.import(pack, into: lib, limits: .init(totalBytes: 10_000))) {
            guard case .invalidArchive(let m) = $0 as? StudioError else {
                return XCTFail("expected invalidArchive, got \($0)")
            }
            XCTAssertTrue(m.contains("import limit"), m)
        }
        // Nothing was half-installed: every member is read before the first write.
        XCTAssertNil(lib.locate("big"))
        // The default budget takes the same pack without complaint.
        XCTAssertEqual(try GVoice.import(pack, into: lib).slug, "big")
    }

    /// A member listed by many variants is inflated once, not once per listing.
    func testImportInflatesARepeatedMemberOnce() throws {
        let take = Data(repeating: 7, count: 4_000)
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"Echo","variants":["base","a","b","c"],
             "source":{"base":{"audio":"source/ref.wav"},"a":{"audio":"source/ref.wav"},
                       "b":{"audio":"source/ref.wav"},"c":{"audio":"source/ref.wav"}}}
            """#.utf8)),
            ("source/ref.wav", take),
        ])
        let meta = try GVoice.import(pack, into: lib, limits: .init(totalBytes: 6_000))
        XCTAssertEqual(meta.slug, "echo")
        XCTAssertEqual(lib.layout.variantKeys(of: "echo").sorted(), ["a", "b", "c"])
    }

    func testImportRefusesAnOversizedManifest() throws {
        let manifest = Data(("{\"gvoice\":2,\"name\":\"X\"" + String(repeating: " ", count: 5_000) + "}").utf8)
        let pack = try GVoiceExtractionBudgetTestsSupport.lyingPack([("manifest.json", manifest)],
                                                                    lieAbout: "manifest.json", declared: 30)
        XCTAssertThrowsError(try GVoice.import(pack, into: lib, limits: .init(manifestBytes: 1_000))) {
            guard case .invalidArchive(let m) = $0 as? StudioError else {
                return XCTFail("expected invalidArchive, got \($0)")
            }
            XCTAssertTrue(m.contains("manifest.json is larger"), m)
        }
    }

    /// Manifest paths come from a zip someone sent us.
    func testImportRejectsPathTraversal() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"X","variants":["base"],"engines":{"../../escape":{"base":["engines/x/y.json"]}}}
            """#.utf8)),
            ("engines/x/y.json", Data("{}".utf8)),
        ])
        XCTAssertThrowsError(try GVoice.import(pack, into: lib)) {
            guard case .invalidArchive(let m) = $0 as? StudioError else {
                return XCTFail("expected invalidArchive, got \($0)")
            }
            XCTAssertTrue(m.contains("unsafe"), m)
        }
    }

    /// The variant KEY (not just the engine id) is attacker-controlled too —
    /// it used to flow unsanitized into a filesystem path via `saveAt`.
    func testImportRejectsPathTraversalViaVariantKey() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"X","variants":["base","../../escape"],
             "source":{"base":{"audio":"source/ref.wav"},
                       "../../escape":{"audio":"source/ref-escape.wav"}}}
            """#.utf8)),
            ("source/ref.wav", Data([1])),
            ("source/ref-escape.wav", Data([2])),
        ])
        XCTAssertThrowsError(try GVoice.import(pack, into: lib)) {
            guard case .invalidArchive(let m) = $0 as? StudioError else {
                return XCTFail("expected invalidArchive, got \($0)")
            }
            XCTAssertTrue(m.contains("unsafe"), m)
        }
    }

    /// A malicious/malformed manifest can order `variants` however it likes —
    /// import must still resolve "base" first and refuse to write ANY variant
    /// if base turns out to be uninstallable, regardless of list order.
    func testImportIsAtomicWhenBaseFailsEvenIfListedLast() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"X","variants":["hype","base"],
             "source":{"hype":{"audio":"source/ref-hype.wav"}}}
            """#.utf8)),
            ("source/ref-hype.wav", Data([1])),
        ])
        XCTAssertThrowsError(try GVoice.import(pack, into: lib))
        // No orphaned "x-hype" directory left behind despite "hype" being listed
        // (and thus resolvable) before the failing "base".
        XCTAssertThrowsError(try lib.get("x-hype"))
    }

    /// `provenance` is opaque to this build but must not be dropped on
    /// import -> re-export — it's how a re-bake stays reproducible.
    func testProvenanceRoundTrips() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"Cruz","variants":["base"],
             "source":{"base":{"audio":"source/ref.wav"}},
             "provenance":{"source":"latent-inversion","config":{"seed":7}}}
            """#.utf8)),
            ("source/ref.wav", Data([1])),
        ])
        let meta = try GVoice.import(pack, into: lib)
        XCTAssertEqual(meta.provenance, .object([
            "source": .string("latent-inversion"),
            "config": .object(["seed": .number(7)]),
        ]))
        let reexported = try manifest(try GVoice.export(meta.slug, from: lib))
        XCTAssertEqual(reexported.provenance, meta.provenance)
    }

    /// An independently-named voice that merely LOOKS like a variant by slug
    /// (e.g. "dj-nova" next to "dj") must never be swept into "dj"'s export —
    /// only real variants (created via `saveAt`, carrying `variantOf`) count.
    func testExportDoesNotAdoptSlugCoincidentalSiblings() throws {
        _ = try lib.save(name: "Dj", refWav: Data([1]), refText: "")
        _ = try lib.save(name: "Dj Nova", refWav: Data([2]), refText: "")
        let pack = try GVoice.export("dj", from: lib)
        XCTAssertEqual(try manifest(pack).variants, ["base"])
        XCTAssertFalse(try members(pack).contains { $0.contains("nova") })
    }

    func testExportUnknownSlugThrows() {
        XCTAssertThrowsError(try GVoice.export("nope", from: lib)) {
            XCTAssertEqual($0 as? StudioError, .voiceNotFound(slug: "nope"))
        }
    }

    func testImportGarbageThrowsInvalidArchive() {
        XCTAssertThrowsError(try GVoice.import(Data([0xDE, 0xAD, 0xBE, 0xEF]), into: lib)) {
            guard case .invalidArchive = $0 as? StudioError else {
                return XCTFail("expected invalidArchive, got \($0)")
            }
        }
    }

    func testImportCollisionThrowsVoiceExists() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "")
        let pack = try GVoice.export("cruz", from: lib)
        XCTAssertThrowsError(try GVoice.import(pack, into: lib)) {
            XCTAssertEqual($0 as? StudioError, .voiceExists(slug: "cruz"))
        }
    }

    // MARK: avatar

    func testAvatarTravelsWithThePack() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1, 2]), refText: "hi")
        let png = try AvatarImageTests.solidPNG(width: 256, height: 256)
        try lib.saveAvatar("cruz", pngData: png)
        let pack = try GVoice.export("cruz", from: lib)
        XCTAssertEqual(try manifest(pack).avatar, GVoice.avatarMember)
        XCTAssertTrue(try members(pack).contains(GVoice.avatarMember))

        let destination = VoiceLibrary(directory: dir.appendingPathComponent("imported"))
        _ = try GVoice.import(pack, into: destination)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(destination.avatarURL("cruz"))), png)
    }

    /// A pack carries its voice's character; the importing library keeps it (2026-10-04: every
    /// voice is a host, so the persona must travel with the voice).
    func testPersonaAndNotesTravelWithThePack() throws {
        _ = try lib.save(name: "Benson", refWav: Data([1, 2]), refText: "hi")
        let persona = Persona(systemPrompt: "You are Benson, a warm late-night bartender from Mendoza.",
                              greeting: "Pasá, pasá.", tagline: "late-night bartender",
                              catchphrases: ["Take your time.", "No clock in here."], color: "#C77D3A")
        try lib.setPersona("benson", persona: persona)
        let pack = try GVoice.export("benson", from: lib)
        XCTAssertEqual(try manifest(pack).persona, persona)

        let destination = VoiceLibrary(directory: dir.appendingPathComponent("imported"))
        let meta = try GVoice.import(pack, into: destination)
        XCTAssertEqual(try destination.meta(meta.slug).persona, persona)
    }

    func testPackWithoutPersonaNamesNone() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "")
        XCTAssertNil(try manifest(try GVoice.export("cruz", from: lib)).persona)
    }

    func testAvatarTravelsWithoutSourceToo() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1, 2]), refText: "hi",
                         engines: ["supertonic": ["style.json": Self.style]])
        try lib.saveAvatar("cruz", pngData: try AvatarImageTests.solidPNG(width: 256, height: 256))
        let pack = try GVoice.export("cruz", from: lib, includeSource: false)
        XCTAssertTrue(try members(pack).contains(GVoice.avatarMember))
    }

    func testPackWithoutAvatarNamesNone() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "")
        let pack = try GVoice.export("cruz", from: lib)
        XCTAssertNil(try manifest(pack).avatar)
        XCTAssertFalse(try members(pack).contains(GVoice.avatarMember))
    }

    /// Rule 1: a bad avatar is one skipped asset, never a failed import.
    func testAvatarThatIsNotAPNGIsSkippedNotFatal() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"Cruz","avatar":"avatar.png",
             "source":{"base":{"audio":"source/ref.wav"}}}
            """#.utf8)),
            ("source/ref.wav", Data([1])),
            ("avatar.png", Data("not an image".utf8)),
        ])
        let meta = try GVoice.import(pack, into: lib)
        XCTAssertNil(lib.avatarURL(meta.slug))
    }

    func testDanglingAvatarReferenceIsSkippedNotFatal() throws {
        let pack = try GVoice.makeArchive(entries: [
            ("manifest.json", Data(#"""
            {"gvoice":2,"name":"Cruz","avatar":"avatar.png",
             "source":{"base":{"audio":"source/ref.wav"}}}
            """#.utf8)),
            ("source/ref.wav", Data([1])),
        ])
        let meta = try GVoice.import(pack, into: lib)
        XCTAssertNil(lib.avatarURL(meta.slug))
    }

    /// An old reader that knows nothing of `avatar` still imports the pack;
    /// a new reader importing an old pack simply has no avatar. Both are the
    /// same statement: the key is optional and additive, no `gvoice` bump.
    func testAvatarIsAdditiveNoVersionBump() throws {
        _ = try lib.save(name: "Cruz", refWav: Data([1]), refText: "")
        try lib.saveAvatar("cruz", pngData: try AvatarImageTests.solidPNG(width: 256, height: 256))
        XCTAssertEqual(try manifest(try GVoice.export("cruz", from: lib)).gvoice, 2)
    }

    // MARK: per-engine pace

    private func makeManifest(pace: Double? = nil,
                              enginePace: [String: Double]? = nil) -> GVoice.Manifest {
        var m = GVoice.Manifest(gvoice: 2, name: "Sonny Vale")
        m.pace = pace
        m.enginePace = enginePace
        return m
    }

    func testEnginePaceWinsOverVoicePace() {
        let m = makeManifest(pace: 1.0, enginePace: ["supertonic": 1.08])
        XCTAssertEqual(GVoice.pace(for: "supertonic", in: m), 1.08, accuracy: 0.0001)
    }

    func testEnginesWithoutAnOverrideFallBackToVoicePace() {
        let m = makeManifest(pace: 1.3, enginePace: ["supertonic": 1.08])
        XCTAssertEqual(GVoice.pace(for: "qwen3-1.7b", in: m), 1.3, accuracy: 0.0001)
    }

    func testAbsentPaceIsOne() {
        XCTAssertEqual(GVoice.pace(for: "lux-tts", in: makeManifest()), 1.0, accuracy: 0.0001)
    }

    func testNonPositivePaceIsIgnoredRatherThanApplied() {
        // A zero or negative pace would divide a predicted duration to infinity
        // or flip it negative. Treat it as absent, the same way the web parser
        // gates `manifest.pace > 0`.
        let m = makeManifest(pace: 1.2, enginePace: ["supertonic": 0])
        XCTAssertEqual(GVoice.pace(for: "supertonic", in: m), 1.2, accuracy: 0.0001)
    }

    func testUnknownEngineIdIsHonouredNotRejected() {
        let m = makeManifest(enginePace: ["x-mycompany-engine": 1.5])
        XCTAssertEqual(GVoice.pace(for: "x-mycompany-engine", in: m), 1.5, accuracy: 0.0001)
    }

    func testEnginePaceSurvivesExportImportRoundTrip() throws {
        _ = try lib.save(name: "Sonny Vale", refWav: Data([1, 2, 3, 4]),
                         refText: "Evening, and welcome in.",
                         pace: 1.0, enginePace: ["supertonic": 1.08, "lux-tts": 1.0])
        let pack = try GVoice.export("sonny-vale", from: lib)

        XCTAssertEqual(try manifest(pack).enginePace?["supertonic"] ?? 0, 1.08, accuracy: 0.0001)

        try lib.delete("sonny-vale")
        let meta = try GVoice.import(pack, into: lib)
        XCTAssertEqual(meta.enginePace?["supertonic"] ?? 0, 1.08, accuracy: 0.0001)
        XCTAssertEqual(meta.enginePace?["lux-tts"] ?? 0, 1.0, accuracy: 0.0001)
        XCTAssertEqual(meta.pace ?? 0, 1.0, accuracy: 0.0001)
    }

    func testAPackWithoutPaceImportsWithNilRatherThanOne() throws {
        // Absent must stay absent through the round trip: writing a default 1.0
        // into every pack would make "unset" indistinguishable from
        // "deliberately 1.0" on the next export.
        _ = try lib.save(name: "No Pace", refWav: Data([1]), refText: "Hi.")
        let pack = try GVoice.export("no-pace", from: lib)
        XCTAssertNil(try manifest(pack).pace)
        XCTAssertNil(try manifest(pack).enginePace)

        try lib.delete("no-pace")
        let meta = try GVoice.import(pack, into: lib)
        XCTAssertNil(meta.pace)
        XCTAssertNil(meta.enginePace)
    }

    // MARK: standalone take packs (older builds exported takes as voices)

    private func standalonePack(name: String, ref: Data) throws -> Data {
        let other = VoiceLibrary(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("gvoice-other-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: other.directory) }
        let meta = try other.save(name: name, refWav: ref, refText: "t")
        return try GVoice.export(meta.slug, from: other)
    }

    func testImportOfStandaloneTakePackFoldsIntoExistingVoice() throws {
        _ = try lib.save(name: "Nova", refWav: Data([1]), refText: "")
        let meta = try GVoice.import(try standalonePack(name: "Nova (excited)", ref: Data([2])), into: lib)
        XCTAssertEqual(meta.slug, "nova-excited")
        XCTAssertEqual(lib.list().map(\.slug), ["nova"])
        XCTAssertEqual(try lib.get("nova-excited").meta.variantOf, "nova")
    }

    func testReimportOfFoldedTakeLeavesTheVoicePackUnchanged() throws {
        _ = try lib.save(name: "Nova", refWav: Data([1]), refText: "")
        let pack = try standalonePack(name: "Nova (excited)", ref: Data([2]))
        _ = try GVoice.import(pack, into: lib)
        let before = try GVoice.export("nova", from: lib)
        let again = try GVoice.import(pack, into: lib)
        XCTAssertEqual(again.slug, "nova-excited")
        XCTAssertEqual(try GVoice.export("nova", from: lib), before)
    }

    func testImportOfUnrelatedHyphenatedVoiceStaysAVoice() throws {
        _ = try lib.save(name: "Jo", refWav: Data([1]), refText: "")
        let meta = try GVoice.import(try standalonePack(name: "Jo Smith", ref: Data([2])), into: lib)
        XCTAssertEqual(meta.slug, "jo-smith")
        XCTAssertEqual(Set(lib.list().map(\.slug)), ["jo", "jo-smith"])
    }

    func testExportIsByteForByteDeterministic() throws {
        // Sync clients hash the export to decide whether a voice changed; a
        // pack that differs only by zip timestamps re-uploads every cycle.
        _ = try lib.save(name: "Nova", refWav: Data([1]), refText: "")
        let first = try GVoice.export("nova", from: lib)
        Thread.sleep(forTimeInterval: 2.1)   // DOS timestamps tick every 2 s
        XCTAssertEqual(try GVoice.export("nova", from: lib), first)
    }
}
