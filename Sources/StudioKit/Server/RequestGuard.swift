import Foundation
import HTTPTypes
import Hummingbird

/// Browser-attack hardening for the local API server: the checks that stop a
/// web page the user happens to have open from driving the loopback API.
///
/// Loopback mode has no credential, so without these any site could
/// - **CSRF** it: a `fetch(..., {mode: "no-cors"})` POST with a `text/plain`
///   body is a CORS "simple request" — no preflight — and executes, so
///   `delete_voice`, `listen` (the mic) or `export_voice` run on the page's say;
/// - **DNS-rebind** it: the attacker's hostname re-resolves to 127.0.0.1, the
///   browser treats the server as same-origin and the page can read replies
///   (a `listen` transcript, a voice's reference audio).
///
/// The rules (``check(_:)`` — pure, so every branch is unit-tested):
/// 1. **Host** must name loopback (`127.0.0.1`, `localhost`, `[::1]`, and the
///    server's port when one is given) while the server is loopback-only. A
///    rebinding page always sends its own hostname. Skipped in LAN mode, where
///    the host is whatever the LAN calls this Mac and every request already
///    carries the Bearer token (``APIAuthMiddleware``).
/// 2. **Origin**, when present, must be one of ``allowedOrigins``. Browsers
///    attach `Origin` to every cross-origin request that can change state
///    (any POST/PATCH/PUT/DELETE, `no-cors` included) — `Origin: null` from a
///    sandboxed frame or `file:` page is refused like any other. Non-browser
///    clients (curl, Python, URLSession, Claude Code's MCP client) send none.
/// 3. **Sec-Fetch-Site** `cross-site`/`same-site` with no allowed Origin is
///    refused: that is a browser's `<img>`/`<script>`/navigation GET, which
///    carries no Origin header but is still a cross-site request.
/// 4. **Content-Type** on POST/PATCH with a body must be `application/json`
///    (parameters such as `charset` allowed). Defence in depth behind rule 2:
///    a form or `no-cors` fetch cannot send that type without a preflight.
///    An empty-bodied POST (`curl -X POST /v1/models/unload`) needs none.
///    PUT is exempt: its one route takes a raw PNG/JPEG, and PUT always
///    preflights.
enum RequestGuard {
    /// Browser origins allowed to call the API — the gloam.fm DJ app, which
    /// reads this loopback server cross-origin. Exact-match. KEEP IN SYNC with
    /// the `CORSMiddleware(allowOrigin: .oneOf(...))` list in `APIRouter.build`
    /// (Hummingbird's `.oneOf` is variadic-only, so it can't take this set).
    static let allowedOrigins: Set<String> = ["https://gloam.fm", "https://gloam-app.pages.dev"]

    /// The headers a decision depends on, pulled off a request.
    struct Facts: Equatable {
        var method: String
        /// `Host` (HTTP/1) / `:authority` (HTTP/2).
        var host: String?
        var origin: String?
        var secFetchSite: String?
        var contentType: String?
        /// True when the request declares a body (`Content-Length` > 0 or any
        /// `Transfer-Encoding`).
        var hasBody: Bool
    }

    struct Policy: Equatable {
        /// Enforce rule 1. False in LAN mode (Bearer token required instead).
        var enforceLoopbackHost: Bool
        /// The port the server is bound to; nil accepts any port (router tests).
        var port: Int?
        var allowedOrigins: Set<String> = RequestGuard.allowedOrigins
    }

    enum Rejection: Equatable, Error {
        case hostNotAllowed(String?)
        case originNotAllowed(String)
        case crossSiteRequest(String)
        case unsupportedMediaType(String?)

        var status: HTTPResponse.Status {
            switch self {
            case .unsupportedMediaType: return .unsupportedMediaType
            default: return .forbidden
            }
        }

        var detail: String {
            switch self {
            case .hostNotAllowed(let host):
                return "Host '\(host ?? "")' is not allowed: the loopback API answers only to "
                    + "127.0.0.1, localhost or [::1]"
            case .originNotAllowed(let origin):
                return "Origin '\(origin)' is not allowed to call this API"
            case .crossSiteRequest(let site):
                return "cross-site browser request refused (Sec-Fetch-Site: \(site))"
            case .unsupportedMediaType(let type):
                return "Content-Type must be application/json (got '\(type ?? "none")')"
            }
        }
    }

    /// nil = allowed. Order matters only for which reason is reported.
    static func check(_ facts: Facts, policy: Policy) -> Rejection? {
        if policy.enforceLoopbackHost, !isLoopbackHost(facts.host, port: policy.port) {
            return .hostNotAllowed(facts.host)
        }
        let originAllowed: Bool
        if let origin = facts.origin {
            guard policy.allowedOrigins.contains(origin) else { return .originNotAllowed(origin) }
            originAllowed = true
        } else {
            originAllowed = false
        }
        if !originAllowed, let site = facts.secFetchSite?.lowercased(),
           site == "cross-site" || site == "same-site" {
            return .crossSiteRequest(site)
        }
        let method = facts.method.uppercased()
        if (method == "POST" || method == "PATCH"), facts.hasBody, !isJSON(facts.contentType) {
            return .unsupportedMediaType(facts.contentType)
        }
        return nil
    }

    /// `127.0.0.1`, `localhost` or `[::1]`, with `:port` optional; when present
    /// the port must be numeric and, if `port` is given, equal to it.
    static func isLoopbackHost(_ raw: String?, port: Int?) -> Bool {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else {
            return false
        }
        let name: Substring
        let portPart: Substring?
        if raw.hasPrefix("[") {
            guard let close = raw.firstIndex(of: "]") else { return false }
            name = raw[raw.index(after: raw.startIndex)..<close]
            let rest = raw[raw.index(after: close)...]
            if rest.isEmpty {
                portPart = nil
            } else {
                guard rest.hasPrefix(":") else { return false }
                portPart = rest.dropFirst()
            }
        } else {
            let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { return false }  // a bare IPv6 literal is not a valid Host
            name = parts[0]
            portPart = parts.count == 2 ? parts[1] : nil
        }
        guard ["127.0.0.1", "localhost", "::1"].contains(String(name)) else { return false }
        guard let portPart else { return true }
        guard !portPart.isEmpty, portPart.allSatisfy(\.isASCII), let value = Int(portPart),
              (1...65535).contains(value) else { return false }
        return port.map { $0 == value } ?? true
    }

    /// `application/json`, case-insensitive, parameters ignored.
    static func isJSON(_ contentType: String?) -> Bool {
        guard let contentType else { return false }
        let mediaType = contentType.split(separator: ";", maxSplits: 1).first ?? ""
        return mediaType.trimmingCharacters(in: .whitespaces).lowercased() == "application/json"
    }

    static func facts(of request: Request) -> Facts {
        let headers = request.headers
        let length = headers[.contentLength].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let hasBody = (length ?? 0) > 0 || headers[.transferEncoding] != nil
        return Facts(method: request.method.rawValue,
                     host: request.head.authority,
                     origin: headers[.origin],
                     secFetchSite: headers[HTTPField.Name("Sec-Fetch-Site")!],
                     contentType: headers[.contentType],
                     hasBody: hasBody)
    }
}

/// Applies ``RequestGuard`` to every request, before auth and routing.
struct RequestGuardMiddleware<Context: RequestContext>: RouterMiddleware {
    /// Same live read as ``APIAuthMiddleware``: non-nil = LAN mode.
    let authToken: @Sendable () -> String?
    let port: Int?

    func handle(_ request: Request, context: Context,
                next: (Request, Context) async throws -> Response) async throws -> Response {
        let policy = RequestGuard.Policy(enforceLoopbackHost: authToken() == nil, port: port)
        if let rejection = RequestGuard.check(RequestGuard.facts(of: request), policy: policy) {
            let body = try JSONEncoder().encode(["error": rejection.detail])
            var headers = HTTPFields()
            headers[.contentType] = "application/json"
            headers[.contentLength] = String(body.count)
            return Response(status: rejection.status, headers: headers,
                            body: .init(byteBuffer: ByteBuffer(data: body)))
        }
        return try await next(request, context)
    }
}
