import XCTest

@testable import StudioKit

final class StarterVoicesTests: XCTestCase {
    private var root: URL!
    private var library: VoiceLibrary!
    private static let packs: [URL] = {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("packs")
        return ["benson", "billie-frost", "dot", "jeff", "marcus", "ms-hart", "sonny-vale"]
            .map { folder.appendingPathComponent("\($0).gvoice") }
    }()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        library = VoiceLibrary(directory: root.appendingPathComponent("Voices"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testEveryShippedPackInstallsWithItsPictureTakesAndTranscript() throws {
        let done = StarterVoices.install(packs: Self.packs, into: library, seeded: [])
        XCTAssertEqual(done.count, 7)
        for slug in done {
            XCTAssertNotNil(library.avatarURL(slug), slug)
            XCTAssertFalse(try library.get(slug).meta.refText.isEmpty, slug)
            XCTAssertGreaterThan(library.variantSlugs(of: slug).count, 5, slug)
            XCTAssertNotNil(library.renditionStyleURL(slug, engine: "supertonic"), slug)
            let recording = try library.supertonicRecording(slug)
            XCTAssertEqual(recording.url == (try library.get(slug).refURL), slug == "benson", "\(slug): only Benson's own is long enough")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Voices"], "staging is cleaned up")
    }

    func testAReplacedRecordingNoLongerUsesTheLongerSupertonicOne() throws {
        _ = StarterVoices.install(packs: [Self.packs[2]], into: library, seeded: [])
        let own = try library.get("dot").refURL
        XCTAssertNotEqual(try library.supertonicRecording("dot").url, own)
        try Data("another voice".utf8).write(to: own)
        XCTAssertEqual(try library.supertonicRecording("dot").url, own)
    }

    func testADeletedVoiceStaysDeletedAndAnExistingOneIsLeftAlone() throws {
        let dot = [Self.packs[2]]
        let mine = library.directory.appendingPathComponent("dot/mine.txt")
        try FileManager.default.createDirectory(at: mine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: mine)
        XCTAssertEqual(StarterVoices.install(packs: dot, into: library, seeded: []), ["dot"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mine.deletingLastPathComponent().path), ["mine.txt"])

        try FileManager.default.removeItem(at: mine.deletingLastPathComponent())
        XCTAssertEqual(StarterVoices.install(packs: dot, into: library, seeded: ["dot"]), ["dot"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: mine.deletingLastPathComponent().path))
    }

    func testABrokenPackIsTriedAgainNextTime() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bad = root.appendingPathComponent("bad.gvoice")
        try Data("not a zip".utf8).write(to: bad)
        XCTAssertEqual(StarterVoices.install(packs: [bad], into: library, seeded: []), [])
    }
}
