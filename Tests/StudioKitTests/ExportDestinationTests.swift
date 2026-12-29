import EngineKit
import Hummingbird
import HummingbirdTesting
import XCTest
@testable import StudioKit

/// `export_voice` writes only `.gvoice` files, never into Gloam's own data,
/// and never over an existing file unless asked.
final class ExportDestinationTests: XCTestCase, @unchecked Sendable {
    private var tmp: URL!
    private var protected: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("export-dest-\(UUID().uuidString)")
        protected = tmp.appendingPathComponent("Shared")
        try FileManager.default.createDirectory(at: protected.appendingPathComponent("Models"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("out"),
                                                withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func resolve(_ path: String, overwrite: Bool = false) throws -> URL {
        try ExportDestination.resolve(path, protectedRoots: [protected], overwrite: overwrite)
    }

    private func assertRefused(_ path: String, overwrite: Bool = false, _ needle: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try resolve(path, overwrite: overwrite), file: file, line: line) {
            let detail = ($0 as? APIError)?.detail ?? "\($0)"
            XCTAssertTrue(detail.contains(needle), detail, file: file, line: line)
        }
    }

    func testAppendsTheExtensionAndAcceptsAPlainDestination() throws {
        let out = tmp.appendingPathComponent("out")
        XCTAssertEqual(try resolve(out.appendingPathComponent("cruz").path).lastPathComponent, "cruz.gvoice")
        XCTAssertEqual(try resolve(out.appendingPathComponent("cruz.GVOICE").path).lastPathComponent,
                       "cruz.GVOICE")
    }

    func testRefusesOtherExtensions() {
        for name in ["model.safetensors", "voice.zip", "ref.wav", "x.gvoice.json"] {
            assertRefused(tmp.appendingPathComponent("out/\(name)").path, "must be a .gvoice")
        }
    }

    func testRefusesGloamsOwnDataIncludingViaDotDotAndSymlinks() throws {
        assertRefused(protected.appendingPathComponent("Models/x.gvoice").path, "Gloam's own data")
        assertRefused(protected.appendingPathComponent("x.gvoice").path, "Gloam's own data")
        let link = tmp.appendingPathComponent("innocent")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: protected)
        assertRefused(link.appendingPathComponent("Models/x.gvoice").path, "Gloam's own data")
        // A pre-planted symlink file pointing into the protected tree.
        let fileLink = tmp.appendingPathComponent("out/planted.gvoice")
        try FileManager.default.createSymbolicLink(at: fileLink,
                                                   withDestinationURL: protected.appendingPathComponent("Models/w.gvoice"))
        assertRefused(fileLink.path, overwrite: true, "symbolic link")
        // A sibling whose name merely starts with the root's is fine.
        XCTAssertNoThrow(try resolve(tmp.appendingPathComponent("Shared-exports.gvoice").path))
    }

    func testRefusesDotDotEscapesPlainAndPercentEncoded() {
        let out = tmp.appendingPathComponent("out").path
        assertRefused(out + "/../Shared/Models/x.gvoice", "'..' segments")
        assertRefused(out + "/../../escape.gvoice", "'..' segments")
        assertRefused(out + "/%2e%2e/Shared/x.gvoice", "'..' segments")
        assertRefused(out + "/%2E%2E/x.gvoice", "'..' segments")
        assertRefused(out + "/./x.gvoice", "'..' segments")
    }

    func testSiblingPrefixDirectoryIsNotInsideTheRoot() throws {
        let sibling = tmp.appendingPathComponent("SharedX")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        XCTAssertNoThrow(try resolve(sibling.appendingPathComponent("x.gvoice").path))
        XCTAssertNoThrow(try resolve(tmp.appendingPathComponent("Shared-exports.gvoice").path))
    }

    func testSymlinkedSubdirectoryPointingIntoTheRootIsRefused() throws {
        let out = tmp.appendingPathComponent("out")
        let link = out.appendingPathComponent("models-link")
        try FileManager.default.createSymbolicLink(at: link,
                                                   withDestinationURL: protected.appendingPathComponent("Models"))
        assertRefused(link.appendingPathComponent("x.gvoice").path, "Gloam's own data")
        // ...and a not-yet-existing subfolder under that link.
        assertRefused(link.appendingPathComponent("new/x.gvoice").path, "Gloam's own data")
    }

    func testAbsolutePathsIntoTheRootAndTrailingSlashesAreRefused() {
        assertRefused(protected.path + "/Models/weights.gvoice", "Gloam's own data")
        // The root given with a trailing slash protects the same tree.
        XCTAssertThrowsError(try ExportDestination.resolve(protected.path + "/Models/a.gvoice",
                                                           protectedRoots: [URL(fileURLWithPath: protected.path + "/")],
                                                           overwrite: false))
        assertRefused(protected.path + "/", "not a directory")
        assertRefused(tmp.appendingPathComponent("out").path + "/x.gvoice/", "not a directory")
    }

    func testRefusesNulTildeAndRelativePaths() {
        assertRefused(tmp.appendingPathComponent("out").path + "/a\0b.gvoice", "NUL")
        assertRefused("~root/x.gvoice", "leading ~/")
        assertRefused(tmp.appendingPathComponent("out").path + "/~/x.gvoice", "leading ~/")
        assertRefused("relative/x.gvoice", "absolute")
        XCTAssertNoThrow(try resolve("~/gloam-export-test-\(UUID().uuidString).gvoice"))
    }

    func testWriteRevalidatesAndRefusesALinkSwappedIn() throws {
        let dest = try resolve(tmp.appendingPathComponent("out/race.gvoice").path)
        // Between resolve and write, someone plants a symlink at the destination.
        try FileManager.default.createSymbolicLink(at: dest,
                                                   withDestinationURL: protected.appendingPathComponent("Models/w.gvoice"))
        XCTAssertThrowsError(try ExportDestination.write(Data([1]), to: dest, protectedRoots: [protected],
                                                         overwrite: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: protected.appendingPathComponent("Models/w.gvoice").path))
        // A plain write works, and O_EXCL refuses a second one without overwrite.
        let ok = try resolve(tmp.appendingPathComponent("out/ok.gvoice").path)
        try ExportDestination.write(Data([1, 2]), to: ok, protectedRoots: [protected], overwrite: false)
        XCTAssertEqual(try Data(contentsOf: ok), Data([1, 2]))
        XCTAssertThrowsError(try ExportDestination.write(Data([3]), to: ok, protectedRoots: [protected],
                                                         overwrite: false))
        try ExportDestination.write(Data([3]), to: ok, protectedRoots: [protected], overwrite: true)
        XCTAssertEqual(try Data(contentsOf: ok), Data([3]))
    }

    func testDoesNotOverwriteUnlessAsked() throws {
        let existing = tmp.appendingPathComponent("out/old.gvoice")
        try Data([1]).write(to: existing)
        assertRefused(existing.path, "already exists")
        XCTAssertEqual(try resolve(existing.path, overwrite: true).path, existing.standardizedFileURL.path)
        let dir = tmp.appendingPathComponent("out/dir.gvoice")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        assertRefused(dir.path, overwrite: true, "is a directory")
    }

    func testDefaultProtectedRootsCoverTheLibraryAndAppData() {
        let library = tmp.appendingPathComponent("Voices")
        let roots = ExportDestination.protectedRoots(library: library)
        XCTAssertTrue(roots.contains(library))
        XCTAssertTrue(roots.contains(StoragePaths.appSupport))
    }

    // MARK: through the MCP tool

    private final class ToneModel: SpeechModel, @unchecked Sendable {
        let sampleRate = 24_000
        func synthesize(_ request: ProviderRequest) async throws -> [Float] { [0] }
    }
    private final class ToneProvider: ModelProviding, @unchecked Sendable {
        func loadModel(backend: BackendID) async throws -> any SpeechModel { ToneModel() }
        func didEvictModel() {}
    }

    private func call(_ client: some TestClientProtocol, _ args: [String: Any]) async throws -> (isError: Bool, text: String) {
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "export_voice", "arguments": args],
        ])
        var out = (false, "")
        try await client.execute(uri: "/mcp", method: .post, headers: [.contentType: "application/json"],
                                 body: ByteBuffer(data: body)) { resp in
            let result = (try JSONSerialization.jsonObject(with: Data(buffer: resp.body)) as? [String: Any])?["result"]
                as? [String: Any]
            let text = ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            out = (result?["isError"] as? Bool ?? false, text)
        }
        return out
    }

    func testExportVoiceToolEnforcesTheDestinationRules() async throws {
        let libraryDir = tmp.appendingPathComponent("Voices")
        let voices = VoiceLibrary(directory: libraryDir)
        _ = try voices.save(name: "Cruz", refWav: Data([0, 1, 2]), refText: "hi")
        let deps = APIDependencies(engine: GloamEngine(provider: ToneProvider()), voices: voices,
                                   defaultBackend: .qwen17B)
        let target = tmp.appendingPathComponent("out/cruz")
        try await Application(router: APIRouter.build(deps)).test(.router) { client in
            var r = try await self.call(client, ["voice": "cruz", "path": target.path])
            XCTAssertFalse(r.isError, r.text)
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.path + ".gvoice"))

            r = try await self.call(client, ["voice": "cruz", "path": target.path])
            XCTAssertTrue(r.isError); XCTAssertTrue(r.text.contains("already exists"), r.text)
            r = try await self.call(client, ["voice": "cruz", "path": target.path, "overwrite": true])
            XCTAssertFalse(r.isError, r.text)

            r = try await self.call(client, ["voice": "cruz",
                                             "path": libraryDir.appendingPathComponent("cruz/evil.gvoice").path])
            XCTAssertTrue(r.isError); XCTAssertTrue(r.text.contains("Gloam's own data"), r.text)
            r = try await self.call(client, ["voice": "cruz",
                                             "path": tmp.appendingPathComponent("out/weights.safetensors").path])
            XCTAssertTrue(r.isError); XCTAssertTrue(r.text.contains(".gvoice"), r.text)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryDir.appendingPathComponent("cruz/evil.gvoice").path))
    }
}
