import EngineKit
import NewsKit
import XCTest
@testable import GloamVoiceStudio

final class NewsStorageTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private lazy var storage = NewsStorage(root: root)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testPrivateRootAndAtomicRevisions() throws {
        XCTAssertEqual(StoragePaths.news, StoragePaths.appSupport.appendingPathComponent("News"))
        XCTAssertEqual(try storage.loadSnapshot(), NewsSnapshot())
        let first = NewsSnapshot(starterVersion: 1)
        let second = NewsSnapshot(starterVersion: 2)
        try storage.saveSnapshot(first)
        let oldHandle = try FileHandle(forReadingFrom: root.appending(path: "state.json"))
        defer { try? oldHandle.close() }
        try storage.saveSnapshot(second)
        XCTAssertEqual(try NewsSnapshot.decodeMigrating(oldHandle.readToEnd()!), first)
        XCTAssertEqual(try NewsStorage(root: root).loadSnapshot(), second)
        XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testCorruptPrimaryRecoversTemporaryThenBackup() throws {
        let previous = NewsSnapshot(starterVersion: 1)
        let latest = NewsSnapshot(starterVersion: 3)
        try storage.saveSnapshot(previous)
        try storage.saveSnapshot(NewsSnapshot(starterVersion: 2))
        let state = root.appending(path: "state.json")
        try Data("bad".utf8).write(to: state)
        XCTAssertEqual(try storage.loadSnapshot(), previous)
        try Data("bad".utf8).write(to: state)
        try JSONEncoder().encode(latest).write(to: root.appending(path: "state.json.tmp"))
        XCTAssertEqual(try storage.loadSnapshot(), latest)
        XCTAssertEqual(try NewsSnapshot.decodeMigrating(Data(contentsOf: state)), latest)
    }

    func testFutureSchemaPreventsRecoveryAndSave() throws {
        try storage.saveSnapshot(NewsSnapshot(starterVersion: 1))
        try storage.saveSnapshot(NewsSnapshot(starterVersion: 2))
        let state = root.appending(path: "state.json")
        let future = Data(#"{"schemaVersion":23}"#.utf8)
        try future.write(to: state)
        XCTAssertThrowsError(try storage.loadSnapshot()) { XCTAssertEqual($0 as? NewsModelError, .unsupportedSchema(23)) }
        XCTAssertThrowsError(try storage.saveSnapshot(.init())) { XCTAssertEqual($0 as? NewsModelError, .unsupportedSchema(23)) }
        XCTAssertEqual(try Data(contentsOf: state), future)
    }

    func testInvalidSnapshotCannotReplaceLastGoodRevision() throws {
        let original = NewsSnapshot(starterVersion: 1)
        try storage.saveSnapshot(original)
        let unsafe = NewsStory(id: "one", sourceID: "test", title: "Story", link: URL(fileURLWithPath: "/tmp/a"),
                               fetched: Date())
        XCTAssertThrowsError(try storage.saveSnapshot(.init(stories: [unsafe])))
        XCTAssertEqual(try storage.loadSnapshot(), original)
        let data = try Data(contentsOf: root.appending(path: "state.json"))
        XCTAssertEqual(try NewsSnapshot.decodeMigrating(data), original)
    }

    func testOrphanSweepAndChildConfinement() throws {
        try storage.saveSnapshot(.init())
        for name in ["", ".", "..", "../state.json", "sub/file", "/absolute", "x\u{0}y"] {
            XCTAssertThrowsError(try storage.workingFile(named: name))
        }
        let kept = try storage.workingFile(named: "active.pcm")
        let orphan = try storage.workingFile(named: "orphan.pcm")
        try Data([1]).write(to: kept)
        try Data([2]).write(to: orphan)
        let outside = root.appending(path: "state.json")
        let alias = kept.deletingLastPathComponent().appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        XCTAssertThrowsError(try storage.workingFile(named: "alias"))
        try storage.sweepWorkingFiles(referenced: ["active.pcm"])
        XCTAssertEqual(try Data(contentsOf: kept), Data([1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(try storage.loadSnapshot(), .init())

        let working = kept.deletingLastPathComponent()
        try FileManager.default.removeItem(at: working)
        try FileManager.default.createSymbolicLink(at: working, withDestinationURL: root)
        XCTAssertThrowsError(try storage.sweepWorkingFiles(referenced: []))
        XCTAssertEqual(try storage.loadSnapshot(), .init())
    }
}
