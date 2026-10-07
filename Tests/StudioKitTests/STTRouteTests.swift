import EngineKit
import Hummingbird
import HummingbirdTesting
import XCTest
@testable import StudioKit

/// Tests for the speech-to-text surface (transcribe / listen) added to the
/// local API. The STT engines are injected as closures on APIDependencies, so
/// these tests drive the routing + JSON shaping with fake transcribers.
final class STTRouteTests: XCTestCase, @unchecked Sendable {
    private final class NoopModel: SpeechModel, @unchecked Sendable {
        let sampleRate = 24_000
        func synthesize(_ request: ProviderRequest) async throws -> [Float] { [0.0] }
    }
    private final class NoopProvider: ModelProviding, @unchecked Sendable {
        func loadModel(backend: BackendID) async throws -> any SpeechModel { NoopModel() }
        func didEvictModel() {}
    }

    private func makeApp(
        transcribe: @escaping @Sendable (Data, String?) async throws -> String
            = { _, _ in "" },
        listen: @escaping @Sendable (Double, Double, String?) async throws -> String
            = { _, _, _ in "" }
    ) -> some ApplicationProtocol {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stt-tests-\(UUID().uuidString)")
        let deps = APIDependencies(engine: GloamEngine(provider: NoopProvider()),
                                   voices: VoiceLibrary(directory: dir),
                                   defaultBackend: .qwen17B,
                                   transcribe: transcribe, listen: listen)
        return Application(router: APIRouter.build(deps))
    }

    private func rpc(_ client: some TestClientProtocol,
                     _ body: String) async throws -> [String: Any] {
        var result: [String: Any] = [:]
        try await client.execute(uri: "/mcp", method: .post,
                                 headers: [.contentType: "application/json"],
                                 body: ByteBuffer(string: body)) { resp in
            XCTAssertEqual(resp.status, .ok)
            result = try JSONSerialization.jsonObject(
                with: Data(buffer: resp.body)) as? [String: Any] ?? [:]
        }
        return result
    }

    func testTranscribeToolReturnsText() async throws {
        let app = makeApp(transcribe: { _, _ in "the quick brown fox" })
        try await app.test(.router) { client in
            let audioB64 = Data("fakewav".utf8).base64EncodedString()
            let reply = try await self.rpc(client, """
            {"jsonrpc":"2.0","id":1,"method":"tools/call",
             "params":{"name":"transcribe","arguments":{"audio":"\(audioB64)"}}}
            """)
            let result = reply["result"] as? [String: Any]
            XCTAssertEqual(result?["isError"] as? Bool, false)
            let content = result?["content"] as? [[String: Any]] ?? []
            let text = content.first { $0["type"] as? String == "text" }?["text"] as? String
            XCTAssertEqual(text, "the quick brown fox")
        }
    }

    func testTranscribeToolRejectsMissingAudio() async throws {
        let app = makeApp(transcribe: { _, _ in "should not run" })
        try await app.test(.router) { client in
            let reply = try await self.rpc(client, """
            {"jsonrpc":"2.0","id":1,"method":"tools/call",
             "params":{"name":"transcribe","arguments":{}}}
            """)
            XCTAssertEqual((reply["result"] as? [String: Any])?["isError"] as? Bool, true)
        }
    }

    func testListenToolReturnsTranscript() async throws {
        let app = makeApp(listen: { _, _, _ in "hello from the mic" })
        try await app.test(.router) { client in
            let reply = try await self.rpc(client, """
            {"jsonrpc":"2.0","id":2,"method":"tools/call",
             "params":{"name":"listen","arguments":{}}}
            """)
            let result = reply["result"] as? [String: Any]
            XCTAssertEqual(result?["isError"] as? Bool, false)
            let content = result?["content"] as? [[String: Any]] ?? []
            let text = content.first { $0["type"] as? String == "text" }?["text"] as? String
            XCTAssertEqual(text, "hello from the mic")
        }
    }

    // MARK: POST /listen (HTTP)

    func testPostListenReturnsTranscript() async throws {
        let app = makeApp(listen: { _, _, _ in "hello over http" })
        try await app.test(.router) { client in
            try await client.execute(uri: "/listen", method: .post,
                                     headers: [.contentType: "application/json"],
                                     body: ByteBuffer(string: "{}")) { resp in
                XCTAssertEqual(resp.status, .ok)
                let json = try JSONSerialization.jsonObject(
                    with: Data(buffer: resp.body)) as? [String: Any]
                XCTAssertEqual(json?["text"] as? String, "hello over http")
            }
        }
    }

    func testPostListenForwardsOptions() async throws {
        let received = Received()
        let app = makeApp(listen: { maxSeconds, silenceSeconds, language in
            await received.set(maxSeconds: maxSeconds, silenceSeconds: silenceSeconds,
                               language: language)
            return "ok"
        })
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/listen", method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(string: #"{"maxSeconds":5,"silenceSeconds":0.8,"language":"es"}"#)
            ) { resp in
                XCTAssertEqual(resp.status, .ok)
            }
        }
        let got = await received.value
        XCTAssertEqual(got.maxSeconds, 5)
        XCTAssertEqual(got.silenceSeconds, 0.8)
        XCTAssertEqual(got.language, "es")
    }

    func testPostListenDefaultsOptionsWhenOmitted() async throws {
        let received = Received()
        let app = makeApp(listen: { maxSeconds, silenceSeconds, language in
            await received.set(maxSeconds: maxSeconds, silenceSeconds: silenceSeconds,
                               language: language)
            return "ok"
        })
        try await app.test(.router) { client in
            try await client.execute(uri: "/listen", method: .post,
                                     headers: [.contentType: "application/json"],
                                     body: ByteBuffer(string: "{}")) { resp in
                XCTAssertEqual(resp.status, .ok)
            }
        }
        let got = await received.value
        XCTAssertEqual(got.maxSeconds, 30)
        XCTAssertEqual(got.silenceSeconds, 1.2)
        XCTAssertNil(got.language)
    }

    func testPostListenFailurePropagatesAsServerError() async throws {
        struct Boom: Error {}
        let app = makeApp(listen: { _, _, _ in throw Boom() })
        try await app.test(.router) { client in
            try await client.execute(uri: "/listen", method: .post,
                                     headers: [.contentType: "application/json"],
                                     body: ByteBuffer(string: "{}")) { resp in
                XCTAssertEqual(resp.status, .internalServerError)
                let json = try JSONSerialization.jsonObject(
                    with: Data(buffer: resp.body)) as? [String: Any]
                XCTAssertNotNil(json?["detail"] as? String)
            }
        }
    }

    // MARK: clamping (a huge maxSeconds trapped Duration.seconds and killed the app)

    func testListenLimitsClamp() {
        typealias L = ListenLimits
        XCTAssertTrue(L.clamp(maxSeconds: nil, silenceSeconds: nil) == (30, 1.2))
        XCTAssertTrue(L.clamp(maxSeconds: .nan, silenceSeconds: .nan) == (30, 1.2))
        XCTAssertTrue(L.clamp(maxSeconds: 1e25, silenceSeconds: 1e25) == (120, 10))
        XCTAssertTrue(L.clamp(maxSeconds: .infinity, silenceSeconds: .infinity) == (120, 10))
        XCTAssertTrue(L.clamp(maxSeconds: -.infinity, silenceSeconds: -5) == (1, 0.2))
        XCTAssertTrue(L.clamp(maxSeconds: 0, silenceSeconds: 0) == (1, 0.2))
        XCTAssertTrue(L.clamp(maxSeconds: 45, silenceSeconds: 2.5) == (45, 2.5))
        // Every clamped value is safe to turn into a Duration.
        for v in [1e308, -1e308, Double.greatestFiniteMagnitude] {
            let c = L.clamp(maxSeconds: v, silenceSeconds: v)
            _ = Duration.seconds(c.maxSeconds) + Duration.seconds(c.silenceSeconds)
        }
    }

    func testPostListenClampsHostileOptions() async throws {
        let received = Received()
        let app = makeApp(listen: { maxSeconds, silenceSeconds, language in
            await received.set(maxSeconds: maxSeconds, silenceSeconds: silenceSeconds,
                               language: language)
            return "ok"
        })
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/listen", method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(string: #"{"maxSeconds":1e25,"silenceSeconds":-3}"#)
            ) { resp in
                XCTAssertEqual(resp.status, .ok)
            }
        }
        let got = await received.value
        XCTAssertEqual(got.maxSeconds, 120)
        XCTAssertEqual(got.silenceSeconds, 0.2)
    }

    func testListenToolClampsHostileOptions() async throws {
        let received = Received()
        let app = makeApp(listen: { maxSeconds, silenceSeconds, language in
            await received.set(maxSeconds: maxSeconds, silenceSeconds: silenceSeconds,
                               language: language)
            return "ok"
        })
        try await app.test(.router) { client in
            let reply = try await self.rpc(client, """
            {"jsonrpc":"2.0","id":3,"method":"tools/call",
             "params":{"name":"listen","arguments":{"maxSeconds":1e25,"silenceSeconds":1e9}}}
            """)
            XCTAssertEqual((reply["result"] as? [String: Any])?["isError"] as? Bool, false)
        }
        let got = await received.value
        XCTAssertEqual(got.maxSeconds, 120)
        XCTAssertEqual(got.silenceSeconds, 10)
    }

    private actor Received {
        private(set) var value: (maxSeconds: Double, silenceSeconds: Double, language: String?)
            = (0, 0, nil)
        func set(maxSeconds: Double, silenceSeconds: Double, language: String?) {
            value = (maxSeconds, silenceSeconds, language)
        }
    }
}
