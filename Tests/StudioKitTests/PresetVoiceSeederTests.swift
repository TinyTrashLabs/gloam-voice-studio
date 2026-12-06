import XCTest
import EngineKit
@testable import GVoiceKit
@testable import StudioKit

final class PresetVoiceSeederTests: XCTestCase {
    var dir: URL!
    var lib: VoiceLibrary!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voices-\(UUID().uuidString)")
        lib = VoiceLibrary(directory: dir)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: the catalog

    func testCatalogCoversEveryEnginePreset() {
        XCTAssertEqual(PresetVoiceCatalog.supertonic.count, BackendID.supertonicVoices.count)
        XCTAssertEqual(PresetVoiceCatalog.kokoro.count, BackendID.kokoroVoices.count)
        XCTAssertEqual(PresetVoiceCatalog.qwenCustom.count, BackendID.qwenPresetSpeakers.count)
    }

    /// `af_dora`/`ef_dora`/`pf_dora`, the three Santas, both Alexes and both
    /// Alphas share a stem — engine-prefixed slugs and language-qualified names
    /// are what keep them apart.
    func testSlugsAndNamesAreUnique() {
        let slugs = PresetVoiceCatalog.all.map(\.slug)
        XCTAssertEqual(Set(slugs).count, slugs.count)
        let names = PresetVoiceCatalog.all.map(\.name)
        XCTAssertEqual(Set(names).count, names.count)
    }

    /// A preset slug must never look like an emotion variant of another voice.
    func testNoSlugIsAPrefixOfAnother() {
        let slugs = Set(PresetVoiceCatalog.all.map(\.slug))
        for slug in slugs {
            for other in slugs where other != slug {
                XCTAssertFalse(other.hasPrefix("\(slug)-"),
                               "\(other) reads as a variant of \(slug)")
            }
        }
    }

    // MARK: seeding

    func testSeedsEveryPresetAsARenderablePack() {
        let report = PresetVoiceSeeder.seed(into: lib)
        XCTAssertEqual(report.created, PresetVoiceCatalog.all.count)
        XCTAssertEqual(lib.list().count, PresetVoiceCatalog.all.count)

        XCTAssertEqual(lib.rendition("supertonic-m1", engine: "supertonic"),
                       .builtinSpeaker("M1"))
        XCTAssertEqual(lib.rendition("kokoro-af-heart", engine: "kokoro"),
                       .builtinSpeaker("af_heart"))
        XCTAssertEqual(lib.rendition("qwen3-custom-uncle-fu", engine: "qwen3-custom"),
                       .builtinSpeaker("Uncle_Fu"))
    }

    func testSeededPackSupportsOnlyItsOwnEngine() {
        PresetVoiceSeeder.seed(into: lib)
        let caps = lib.capabilities("supertonic-m1")
        XCTAssertTrue(caps.supports(.supertonic))
        XCTAssertFalse(caps.supports(.kokoro))
        XCTAssertFalse(caps.supports(.chatterbox))
        XCTAssertFalse(caps.supports(.luxTTS))
    }

    func testNotesAreSeeded() {
        PresetVoiceSeeder.seed(into: lib)
        XCTAssertEqual(try lib.meta("kokoro-af-heart").notes?.contains("Graded A"), true)
        XCTAssertEqual(try lib.meta("supertonic-f3").notes?.contains("female"), true)
    }

    func testReseedingIsANoOp() {
        PresetVoiceSeeder.seed(into: lib)
        let second = PresetVoiceSeeder.seed(into: lib)
        XCTAssertEqual(second.created, 0)
        XCTAssertEqual(second.refreshed, 0)
        XCTAssertEqual(second.skipped, PresetVoiceCatalog.all.count)
    }

    func testAVersionBumpRefreshesUntouchedPacks() throws {
        PresetVoiceSeeder.seed(into: lib, version: 1)
        let renamedCatalog = [PresetVoice(slug: "supertonic-m1", name: "SuperTonic M1 (v2)",
                                          engine: "supertonic", speaker: "M1", notes: "new")]
        let report = PresetVoiceSeeder.seed(into: lib, catalog: renamedCatalog, version: 2)
        XCTAssertEqual(report.refreshed, 1)
        XCTAssertEqual(try lib.meta("supertonic-m1").name, "SuperTonic M1 (v2)")
    }

    // MARK: the rule that must not break

    func testARenamedPresetIsNeverClobbered() throws {
        PresetVoiceSeeder.seed(into: lib)
        _ = try lib.update("supertonic-m1", name: "Gravel")

        // Both a re-seed at the same version and a catalog version bump.
        PresetVoiceSeeder.seed(into: lib)
        PresetVoiceSeeder.seed(into: lib, version: PresetVoiceCatalog.version + 1)

        XCTAssertEqual(try lib.meta("gravel").name, "Gravel")
        XCTAssertEqual(lib.rendition("gravel", engine: "supertonic"), .builtinSpeaker("M1"))
        // The rename freed the old slug; re-seeding may legitimately refill it,
        // but it must never have reached into the renamed pack.
        XCTAssertNotEqual(try? lib.meta("supertonic-m1").name, "Gravel")
    }

    func testAPresetGivenAPersonaIsUserOwned() throws {
        PresetVoiceSeeder.seed(into: lib, version: 1)
        _ = try lib.setPersona("supertonic-m2", persona: Persona(systemPrompt: "gruff"))

        let bumped = [PresetVoice(slug: "supertonic-m2", name: "Something Else",
                                  engine: "supertonic", speaker: "M2", notes: "new")]
        let report = PresetVoiceSeeder.seed(into: lib, catalog: bumped, version: 2)
        XCTAssertEqual(report.skipped, 1)
        XCTAssertEqual(try lib.meta("supertonic-m2").persona?.systemPrompt, "gruff")
        XCTAssertNotEqual(try lib.meta("supertonic-m2").name, "Something Else")
    }

    func testAPresetGivenAnAvatarIsUserOwned() throws {
        PresetVoiceSeeder.seed(into: lib, version: 1)
        try lib.saveAvatar("supertonic-m3", pngData: Data([1, 2, 3]))

        let bumped = [PresetVoice(slug: "supertonic-m3", name: "Something Else",
                                  engine: "supertonic", speaker: "M3", notes: "new")]
        XCTAssertEqual(PresetVoiceSeeder.seed(into: lib, catalog: bumped, version: 2).skipped, 1)
        XCTAssertNotEqual(try lib.meta("supertonic-m3").name, "Something Else")
    }

    /// The sidebar's Bundled shelf is the seeder's own "may I overwrite this?"
    /// test: untouched presets are bundled, anything a user edited is theirs.
    func testBundledIsUntouchedAndPromotionLeavesIt() throws {
        PresetVoiceSeeder.seed(into: lib)
        XCTAssertTrue(PresetVoiceSeeder.isBundled(try lib.meta("supertonic-m1"), in: lib))
        XCTAssertTrue(PresetVoiceSeeder.isBundled(try lib.meta("kokoro-af-heart"), in: lib))

        _ = try lib.setPersona("supertonic-m1", persona: Persona(systemPrompt: "gruff"))
        XCTAssertFalse(PresetVoiceSeeder.isBundled(try lib.meta("supertonic-m1"), in: lib))

        _ = try lib.update("kokoro-af-heart", name: "Heart of Gold")
        XCTAssertFalse(PresetVoiceSeeder.isBundled(try lib.meta("heart-of-gold"), in: lib))

        let mine = try lib.save(name: "Mine", refWav: Data([1]), refText: "hello")
        XCTAssertFalse(PresetVoiceSeeder.isBundled(mine, in: lib))
    }

    func testAUsersOwnVoiceAtAPresetSlugIsNeverTouched() throws {
        _ = try lib.saveAt(slug: "supertonic-m1", name: "Mine", refWav: Data([1]),
                           refText: "hello")
        let report = PresetVoiceSeeder.seed(into: lib)
        XCTAssertEqual(try lib.meta("supertonic-m1").name, "Mine")
        XCTAssertEqual(report.created, PresetVoiceCatalog.all.count - 1)
    }

    // MARK: packs written by an older import

    /// Rewrites a seeded pack the way an import from before 2026-10-04 left it: the preset mark
    /// is there, `notes` is not.
    private func dropNotes(_ slug: String) throws {
        var meta = try lib.meta(slug)
        meta.notes = nil
        try lib.write(meta, to: try lib.folder(slug))
    }

    func testAPackWhoseNotesWereDroppedIsStillBundledAndGetsThemBack() throws {
        PresetVoiceSeeder.seed(into: lib)
        let notes = try XCTUnwrap(try lib.meta("supertonic-m1").notes)
        try dropNotes("supertonic-m1")
        XCTAssertTrue(PresetVoiceSeeder.isBundled(try lib.meta("supertonic-m1"), in: lib))

        let report = PresetVoiceSeeder.seed(into: lib)
        XCTAssertEqual(report.refreshed, 1)
        XCTAssertEqual(try lib.meta("supertonic-m1").notes, notes)
    }

    func testClearingNotesIsAnEditEvenThoughTheyAreAbsent() throws {
        PresetVoiceSeeder.seed(into: lib)
        _ = try lib.update("supertonic-m2", notes: "")   // mints the voice's id
        XCTAssertNil(try lib.meta("supertonic-m2").notes)
        XCTAssertFalse(PresetVoiceSeeder.isBundled(try lib.meta("supertonic-m2"), in: lib))
        PresetVoiceSeeder.seed(into: lib)
        XCTAssertNil(try lib.meta("supertonic-m2").notes)
    }

    // MARK: stray copies

    /// A second pack for the same preset at a name-derived slug, as an import leaves one.
    private func importCopy(of slug: String, as copy: String) throws {
        let source = try lib.entry(slug)
        let files = try source.engines.mapValues { try $0.mapValues { try Data(contentsOf: $0) } }
        _ = try lib.saveAt(slug: copy, name: source.meta.name, refWav: nil, refText: "",
                           provenance: source.meta.provenance, engines: files)
    }

    func testAnUntouchedStrayCopyOfAPresetIsRemoved() throws {
        PresetVoiceSeeder.seed(into: lib)
        try importCopy(of: "kokoro-af-heart", as: "heart-american-english")
        let before = lib.list().count

        let report = PresetVoiceSeeder.seed(into: lib)
        XCTAssertEqual(report.removed, 1)
        XCTAssertEqual(lib.list().count, before - 1)
        XCTAssertNil(try? lib.meta("heart-american-english"))
        XCTAssertNotNil(try? lib.meta("kokoro-af-heart"))
        XCTAssertEqual(PresetVoiceSeeder.seed(into: lib).removed, 0)
    }

    func testAStrayCopyAPersonEditedIsKept() throws {
        PresetVoiceSeeder.seed(into: lib)
        try importCopy(of: "kokoro-af-heart", as: "heart-american-english")
        _ = try lib.setPersona("heart-american-english", persona: Persona(systemPrompt: "mine"))

        XCTAssertEqual(PresetVoiceSeeder.seed(into: lib).removed, 0)
        XCTAssertNotNil(try? lib.meta("heart-american-english"))
    }

    func testAStrayIsKeptWhenThePresetsOwnPackIsMissing() throws {
        // Seeding only a narrower catalog: the copy's preset has no pack of its own to stand in for.
        PresetVoiceSeeder.seed(into: lib)
        try importCopy(of: "supertonic-m3", as: "m3-copy")
        let narrow = PresetVoiceCatalog.all.filter { $0.slug != "supertonic-m3" }
        try lib.delete("supertonic-m3")

        XCTAssertEqual(PresetVoiceSeeder.seed(into: lib, catalog: narrow).removed, 0)
        XCTAssertNotNil(try? lib.meta("m3-copy"))
    }
}
