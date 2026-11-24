import Foundation
import NewsKit

struct NewsHTTPClient: NewsFetching {
    static let limits = FeedFetchLimits(maxResponseBytes: 4 * 1024 * 1024)
    private let session: URLSession
    private let allowsURL: @Sendable (URL) -> Bool

    init(configuration: URLSessionConfiguration = .ephemeral, allowsURL: @escaping @Sendable (URL) -> Bool = { _ in true }) {
        session = URLSession(configuration: configuration)
        self.allowsURL = allowsURL
    }

    func fetch(_ request: NewsFetchRequest) async throws -> NewsFetchResponse {
        try Task.checkCancellation()
        guard FeedDiscoveryPolicy.upgraded(request.url) != nil, allowsURL(request.url) else {
            throw FeedDiscoveryError.invalidURL
        }
        var urlRequest = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        for (key, value) in request.headers {
            guard key.rangeOfCharacter(from: .controlCharacters) == nil,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { continue }
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        urlRequest.setValue("GloamVoiceStudio/1.0 (macOS; News)", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: urlRequest, delegate: NewsRedirects(allowsURL: allowsURL))
        let task = bytes.task
        defer { task.cancel() }
        guard let http = response as? HTTPURLResponse, let url = http.url,
              FeedDiscoveryPolicy.upgraded(url) != nil, allowsURL(url) else { throw FeedDiscoveryError.invalidURL }
        let cap = min(Self.limits.maxResponseBytes, request.limits.maxResponseBytes)
        guard http.expectedContentLength <= Int64(cap) else { throw FeedDiscoveryError.responseTooLarge }
        return try await withTaskCancellationHandler {
            var data = Data()
            for try await byte in bytes {
                guard data.count < cap else { throw FeedDiscoveryError.responseTooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            return .init(data: data, finalURL: url, statusCode: http.statusCode,
                         headers: http.allHeaderFields as? [String: String] ?? [:])
        } onCancel: { task.cancel() }
    }
}

private final class NewsRedirects: NSObject, URLSessionTaskDelegate {
    let allowsURL: @Sendable (URL) -> Bool

    init(allowsURL: @escaping @Sendable (URL) -> Bool) { self.allowsURL = allowsURL }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, FeedDiscoveryPolicy.upgraded(url) != nil, allowsURL(url) else { return nil }
        var next = request
        if response.url != url {
            next.setValue(nil, forHTTPHeaderField: "If-None-Match")
            next.setValue(nil, forHTTPHeaderField: "If-Modified-Since")
        }
        return next
    }
}
