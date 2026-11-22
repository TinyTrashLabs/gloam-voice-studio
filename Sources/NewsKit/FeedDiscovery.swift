import Foundation

/// The app executes requests and must enforce the byte limit while receiving data,
/// as well as validate every redirect using the same credential-free HTTP(S) policy.
public protocol NewsFetching: Sendable {
    func fetch(_ request: NewsFetchRequest) async throws -> NewsFetchResponse
}

public struct NewsFetchRequest: Sendable {
    public let url: URL
    public let limits: FeedFetchLimits
    public let headers: [String: String]
    public init(url: URL, limits: FeedFetchLimits = .init(), headers: [String: String] = [:]) {
        self.url = url
        self.limits = limits
        self.headers = headers
    }
}

public struct NewsFetchResponse: Sendable {
    public let data: Data
    public let finalURL: URL
    public let statusCode: Int
    public let headers: [String: String]
    public init(data: Data, finalURL: URL, statusCode: Int = 200, headers: [String: String] = [:]) {
        self.data = data
        self.finalURL = finalURL
        self.statusCode = statusCode
        self.headers = headers
    }
}

public struct DiscoveredFeed: Sendable {
    public let feedURL: URL
    public let feed: NewsFeed
}

/// Discovery errors omit request bodies, raw URLs and underlying network diagnostics.
public enum FeedDiscoveryError: Error, Equatable, Sendable {
    case invalidURL, responseTooLarge, fetchFailed, notFound
    case httpStatus(Int)
}

public enum FeedDiscoveryPolicy {
    /// Plain HTTP addresses are upgraded, matching the app's feed discovery behavior.
    public static func upgraded(_ url: URL) -> URL? {
        guard safeURL(url) != nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        if parts.scheme?.lowercased() == "http" {
            parts.scheme = "https"
            if parts.port == 80 { parts.port = nil }
        }
        return parts.url
    }

    /// Conservative origin-only fallbacks, in the order they should be attempted.
    public static func candidateURLs(for url: URL) -> [URL] {
        guard let url = upgraded(url) else { return [] }
        var parts = URLComponents()
        parts.scheme = url.scheme
        parts.host = url.host
        parts.port = url.port
        guard let origin = parts.url else { return [] }
        return ["feed", "rss", "rss.xml", "atom.xml", "index.xml", "feed.xml"].map { origin.appendingPathComponent($0) }
    }
}

/// Tries the address itself, the page's declared feed, then conservative origin paths.
/// All network execution belongs to the injected app-owned fetcher.
public struct FeedDiscovery: Sendable {
    public let fetcher: any NewsFetching
    public let limits: FeedFetchLimits
    public init(fetcher: any NewsFetching, limits: FeedFetchLimits = .init()) {
        self.fetcher = fetcher
        self.limits = limits
    }

    /// Pass the followed source ID when known. Otherwise provisional story IDs are
    /// scoped to the final feed URL; reparse with the chosen source ID before saving.
    public func discover(_ url: URL, sourceID: String? = nil, fetchedAt: Date = Date()) async throws -> DiscoveredFeed {
        try Task.checkCancellation()
        guard let start = FeedDiscoveryPolicy.upgraded(url) else { throw FeedDiscoveryError.invalidURL }
        let response = try await response(for: start)
        if let feed = try parse(response, sourceID: sourceID, fetchedAt: fetchedAt) {
            return DiscoveredFeed(feedURL: response.finalURL, feed: feed)
        }
        let html = Self.decodePage(response)
        var candidates: [URL] = []
        if let href = Self.alternateHref(in: html),
           let linked = URL(string: href, relativeTo: response.finalURL)?.absoluteURL,
           let safe = FeedDiscoveryPolicy.upgraded(linked) { candidates.append(safe) }
        candidates += FeedDiscoveryPolicy.candidateURLs(for: response.finalURL)
        var visited: Set<URL> = [start, response.finalURL]
        for candidate in candidates where visited.insert(candidate).inserted {
            try Task.checkCancellation()
            do {
                let result = try await self.response(for: candidate)
                if let feed = try parse(result, sourceID: sourceID, fetchedAt: fetchedAt) {
                    return DiscoveredFeed(feedURL: result.finalURL, feed: feed)
                }
            } catch is CancellationError { throw CancellationError() }
            catch let error as FeedParseError { throw error }
            catch FeedDiscoveryError.responseTooLarge { throw FeedDiscoveryError.responseTooLarge }
            catch { try Task.checkCancellation() }
        }
        throw FeedDiscoveryError.notFound
    }

    private func response(for url: URL) async throws -> NewsFetchResponse {
        try Task.checkCancellation()
        let response: NewsFetchResponse
        do { response = try await fetcher.fetch(.init(url: url, limits: limits)) }
        catch is CancellationError { throw CancellationError() }
        catch let error as FeedParseError { throw error }
        catch FeedDiscoveryError.responseTooLarge { throw FeedDiscoveryError.responseTooLarge }
        catch { try Task.checkCancellation(); throw FeedDiscoveryError.fetchFailed }
        try Task.checkCancellation()
        guard safeURL(response.finalURL) != nil else { throw FeedDiscoveryError.invalidURL }
        guard (200..<300).contains(response.statusCode) else { throw FeedDiscoveryError.httpStatus(response.statusCode) }
        guard response.data.count <= limits.maxResponseBytes else { throw FeedDiscoveryError.responseTooLarge }
        return response
    }

    private func parse(_ response: NewsFetchResponse, sourceID: String?, fetchedAt: Date) throws -> NewsFeed? {
        do {
            return try NewsFeedParser(limits: limits, feedURL: response.finalURL)
                .parse(data: response.data, sourceID: sourceID ?? response.finalURL.absoluteString, fetchedAt: fetchedAt)
        } catch FeedParseError.notFeed { return nil }
        catch FeedParseError.malformedXML { return nil }
    }

    private static func decodePage(_ response: NewsFetchResponse) -> String {
        let contentType = response.headers.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value.lowercased() ?? ""
        if contentType.contains("iso-8859-1") { return String(data: response.data, encoding: .isoLatin1) ?? "" }
        if contentType.contains("windows-1252") { return String(data: response.data, encoding: .windowsCP1252) ?? "" }
        return String(data: response.data, encoding: .utf8) ?? String(data: response.data, encoding: .utf16) ?? ""
    }

    private static let linkTag = try! NSRegularExpression(pattern: "<link\\b[^>]*>", options: [.caseInsensitive])
    private static let attribute = try! NSRegularExpression(
        pattern: "([a-zA-Z-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))")

    private static func alternateHref(in html: String) -> String? {
        let ns = html as NSString
        for tag in linkTag.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let text = ns.substring(with: tag.range)
            var attrs: [String: String] = [:]
            let tns = text as NSString
            for match in attribute.matches(in: text, range: NSRange(location: 0, length: tns.length)) {
                let name = tns.substring(with: match.range(at: 1)).lowercased()
                let value = (2...4).lazy.map { match.range(at: $0) }.first { $0.location != NSNotFound }
                    .map { tns.substring(with: $0) } ?? ""
                attrs[name] = value
            }
            let rel = (attrs["rel"] ?? "").lowercased().split(whereSeparator: \.isWhitespace)
            let type = (attrs["type"] ?? "").lowercased()
            guard rel.contains("alternate"), ["application/rss+xml", "application/atom+xml"].contains(type),
                  let href = attrs["href"], !href.isEmpty else { continue }
            return FeedText.decodeEntities(href)
        }
        return nil
    }
}
