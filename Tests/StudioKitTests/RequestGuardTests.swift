import EngineKit
import Hummingbird
import HummingbirdTesting
import HTTPTypes
import XCTest
@testable import StudioKit

/// CSRF / DNS-rebinding hardening of the local API (`RequestGuard`): the pure
/// decision first, then the middleware wired into the real router.
final class RequestGuardTests: XCTestCase, @unchecked Sendable {
    private let loopback = RequestGuard.Policy(enforceLoopbackHost: true, port: 8790)
    private let lan = RequestGuard.Policy(enforceLoopbackHost: false, port: 8790)

    private func facts(_ method: String = "POST", host: String? = "127.0.0.1:8790",
                       origin: String? = nil, site: String? = nil,
                       type: String? = "application/json", body: Bool = true) -> RequestGuard.Facts {
        .init(method: method, host: host, origin: origin, secFetchSite: site,
              contentType: type, hasBody: body)
    }

    // MARK: Host

    func testLoopbackHostsAreAccepted() {
        for host in ["127.0.0.1:8790", "localhost:8790", "[::1]:8790", "LOCALHOST:8790",
                     "127.0.0.1", "localhost", "[::1]"] {
            XCTAssertNil(RequestGuard.check(facts(host: host), policy: loopback), host)
        }
    }

    func testForeignHostIsRejectedInLoopbackMode() {
        for host in ["evil.example:8790", "evil.example", "127.0.0.1.evil.example:8790",
                     "localhost.evil.example", "192.168.1.5:8790", "0.0.0.0:8790",
                     "127.0.0.2:8790", "[::2]:8790", "::1", "[::1", "localhost:", "localhost:abc",
                     "localhost:8790:1", "", " "] {
            XCTAssertEqual(RequestGuard.check(facts(host: host), policy: loopback),
                           .hostNotAllowed(host), host)
        }
        XCTAssertEqual(RequestGuard.check(facts(host: nil), policy: loopback), .hostNotAllowed(nil))
    }

    func testLoopbackHostOnAnotherPortIsRejected() {
        XCTAssertEqual(RequestGuard.check(facts(host: "127.0.0.1:9999"), policy: loopback),
                       .hostNotAllowed("127.0.0.1:9999"))
        // No bound port known (router tests): any port is fine.
        let anyPort = RequestGuard.Policy(enforceLoopbackHost: true, port: nil)
        XCTAssertNil(RequestGuard.check(facts(host: "127.0.0.1:9999"), policy: anyPort))
    }

    func testLANModeSkipsTheHostCheck() {
        XCTAssertNil(RequestGuard.check(facts(host: "192.168.1.5:8790"), policy: lan))
        XCTAssertNil(RequestGuard.check(facts(host: "studio-mac.local:8790"), policy: lan))
    }

    // MARK: Origin / Sec-Fetch-Site

    func testNoOriginIsAccepted() {
        // curl, Python urllib, URLSession, Claude Code's MCP client.
        XCTAssertNil(RequestGuard.check(facts(), policy: loopback))
        XCTAssertNil(RequestGuard.check(facts("GET", type: nil, body: false), policy: loopback))
    }

    func testAllowedOriginIsAccepted() {
        for origin in ["https://gloam.fm", "https://gloam-app.pages.dev"] {
            XCTAssertNil(RequestGuard.check(facts(origin: origin, site: "cross-site"), policy: loopback))
            XCTAssertNil(RequestGuard.check(facts(origin: origin), policy: lan))
        }
    }

    func testOtherOriginsAreRejectedInBothModes() {
        for origin in ["https://evil.example", "null", "http://127.0.0.1:8790", "http://localhost:5173",
                       "https://gloam.fm.evil.example", "https://sub.gloam.fm", "http://gloam.fm"] {
            XCTAssertEqual(RequestGuard.check(facts(origin: origin), policy: loopback),
                           .originNotAllowed(origin), origin)
            XCTAssertEqual(RequestGuard.check(facts(origin: origin), policy: lan),
                           .originNotAllowed(origin), origin)
        }
    }

    func testCrossSiteBrowserRequestWithoutOriginIsRejected() {
        // An <img>/<script> GET carries no Origin, but does carry Sec-Fetch-Site.
        let get = facts("GET", site: "cross-site", type: nil, body: false)
        XCTAssertEqual(RequestGuard.check(get, policy: loopback), .crossSiteRequest("cross-site"))
        XCTAssertEqual(RequestGuard.check(facts("GET", site: "same-site", type: nil, body: false),
                                          policy: loopback), .crossSiteRequest("same-site"))
        XCTAssertNil(RequestGuard.check(facts("GET", site: "none", type: nil, body: false), policy: loopback))
        XCTAssertNil(RequestGuard.check(facts("GET", site: "same-origin", type: nil, body: false),
                                        policy: loopback))
    }

    // MARK: Content-Type

    func testJSONBodiesNeedAJSONContentType() {
        for method in ["POST", "PATCH", "post"] {
            XCTAssertEqual(RequestGuard.check(facts(method, type: "text/plain"), policy: loopback),
                           .unsupportedMediaType("text/plain"))
            XCTAssertEqual(RequestGuard.check(facts(method, type: nil), policy: loopback),
                           .unsupportedMediaType(nil))
            XCTAssertEqual(RequestGuard.check(facts(method, type: "application/x-www-form-urlencoded"),
                                              policy: lan),
                           .unsupportedMediaType("application/x-www-form-urlencoded"))
        }
        for type in ["application/json", "application/json; charset=utf-8", "Application/JSON",
                     " application/json ;charset=UTF-8"] {
            XCTAssertNil(RequestGuard.check(facts(type: type), policy: loopback), type)
        }
        XCTAssertEqual(RequestGuard.check(facts(type: "application/jsonp"), policy: loopback),
                       .unsupportedMediaType("application/jsonp"))
    }

    func testEmptyBodiedPostAndOtherMethodsNeedNoContentType() {
        XCTAssertNil(RequestGuard.check(facts("POST", type: nil, body: false), policy: loopback))
        XCTAssertNil(RequestGuard.check(facts("PUT", type: "image/png"), policy: loopback))
        XCTAssertNil(RequestGuard.check(facts("DELETE", type: nil, body: false), policy: loopback))
        XCTAssertNil(RequestGuard.check(facts("GET", type: nil, body: false), policy: loopback))
    }

    func testRejectionStatuses() {
        XCTAssertEqual(RequestGuard.Rejection.hostNotAllowed("x").status, .forbidden)
        XCTAssertEqual(RequestGuard.Rejection.originNotAllowed("x").status, .forbidden)
        XCTAssertEqual(RequestGuard.Rejection.crossSiteRequest("cross-site").status, .forbidden)
        XCTAssertEqual(RequestGuard.Rejection.unsupportedMediaType(nil).status, .unsupportedMediaType)
    }

    // MARK: Wired into the router

    private final class ToneModel: SpeechModel, @unchecked Sendable {
        let sampleRate = 24_000
        func synthesize(_ request: ProviderRequest) async throws -> [Float] { [Float](repeating: 0, count: 240) }
    }
    private final class ToneProvider: ModelProviding, @unchecked Sendable {
        func loadModel(backend: BackendID) async throws -> any SpeechModel { ToneModel() }
        func didEvictModel() {}
    }

    private func app(authToken: @escaping @Sendable () -> String? = { nil },
                     port: Int? = nil) throws -> (some ApplicationProtocol, VoiceLibrary) {
        let voices = VoiceLibrary(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("guard-\(UUID().uuidString)"))
        _ = try voices.save(name: "Benson", refWav: Data([0, 1, 2]), refText: "hi")
        let deps = APIDependencies(engine: GloamEngine(provider: ToneProvider()), voices: voices,
                                   defaultBackend: .qwen17B, authToken: authToken)
        return (Application(router: APIRouter.build(deps, port: port)), voices)
    }

    private let deleteBenson = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"delete_voice","arguments":{"voice":"benson"}}}"#

    /// The review's CSRF: a `no-cors` fetch POSTs `text/plain` to /mcp. It must not run.
    func testTextPlainMCPCallIsRefusedAndDoesNothing() async throws {
        let (app, voices) = try app()
        try await app.test(.router) { client in
            try await client.execute(uri: "/mcp", method: .post,
                                     headers: [.contentType: "text/plain;charset=UTF-8"],
                                     body: ByteBuffer(string: self.deleteBenson)) { resp in
                XCTAssertEqual(resp.status, .unsupportedMediaType)
            }
        }
        XCTAssertEqual(voices.locate("benson"), .voice("benson"))
    }

    func testForeignOriginMCPCallIsRefusedEvenAsJSON() async throws {
        let (app, voices) = try app()
        try await app.test(.router) { client in
            try await client.execute(uri: "/mcp", method: .post,
                                     headers: [.contentType: "application/json",
                                               .origin: "https://evil.example"],
                                     body: ByteBuffer(string: self.deleteBenson)) { resp in
                XCTAssertEqual(resp.status, .forbidden)
                let json = try JSONSerialization.jsonObject(with: Data(buffer: resp.body)) as? [String: Any]
                XCTAssertNotNil(json?["error"] as? String)
            }
            try await client.execute(uri: "/voices/benson/ref.wav", method: .get,
                                     headers: [HTTPField.Name("Sec-Fetch-Site")!: "cross-site"]) { resp in
                XCTAssertEqual(resp.status, .forbidden)
            }
        }
        XCTAssertEqual(voices.locate("benson"), .voice("benson"))
    }

    /// A non-browser MCP client (Claude Code: JSON, no Origin) still works.
    func testPlainJSONMCPClientStillWorks() async throws {
        let (app, voices) = try app()
        try await app.test(.router) { client in
            try await client.execute(uri: "/mcp", method: .post,
                                     headers: [.contentType: "application/json",
                                               .accept: "application/json, text/event-stream"],
                                     body: ByteBuffer(string: self.deleteBenson)) { resp in
                XCTAssertEqual(resp.status, .ok)
            }
            // The allowed browser origin (gloam.fm DJ app) keeps working too.
            try await client.execute(uri: "/voices", method: .get,
                                     headers: [.origin: "https://gloam.fm",
                                               HTTPField.Name("Sec-Fetch-Site")!: "cross-site"]) { resp in
                XCTAssertEqual(resp.status, .ok)
            }
        }
        XCTAssertNil(voices.locate("benson"))
    }

    /// DNS rebinding over a real socket: the attacker's hostname arrives in `Host`.
    func testRebindingHostIsRefusedOverTheWire() async throws {
        let (app, _) = try app()
        try await app.test(.live) { client in
            let port = try XCTUnwrap(client.port)
            try await TestClient.withClient(host: "localhost", port: port) { c in
                let evil = try await c.execute(.init("/voices", method: .get, authority: "rebind.evil.example:\(port)"))
                XCTAssertEqual(evil.status, .forbidden)
                let ok = try await c.execute(.init("/voices", method: .get, authority: "127.0.0.1:\(port)"))
                XCTAssertEqual(ok.status, .ok)
            }
        }
    }

    func testLANModeAcceptsALANHostWithTheToken() async throws {
        let (app, _) = try app(authToken: { "sekrit" })
        try await app.test(.live) { client in
            let port = try XCTUnwrap(client.port)
            try await TestClient.withClient(host: "localhost", port: port) { c in
                let r = try await c.execute(.init("/voices", method: .get,
                                                  authority: "studio-mac.local:\(port)",
                                                  headers: [.authorization: "Bearer sekrit"]))
                XCTAssertEqual(r.status, .ok)
                let noToken = try await c.execute(.init("/voices", method: .get,
                                                        authority: "studio-mac.local:\(port)"))
                XCTAssertEqual(noToken.status, .unauthorized)
            }
        }
    }
}
