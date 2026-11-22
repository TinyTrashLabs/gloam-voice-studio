import Foundation

/// Intent only: hosts perform any site discovery or article fetching after selection.
public enum NewsQuery: Equatable, Sendable {
    case empty
    case words(String)
    case page(URL)
    case site(URL)
    case invalid

    public static func classify(_ text: String) -> NewsQuery {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }
        let hasScheme = text.range(of: #"^(?:[a-z][a-z0-9+.\-]*://|(?:https?|file|javascript|data|ftp|mailto|tel|wss?|vbscript):\S)"#,
                                   options: [.regularExpression, .caseInsensitive]) != nil
        // For prose, a scheme at the start is the only explicit URL signal.
        // Domain, path and credential syntax below applies to a single token.
        guard !text.contains(where: \.isWhitespace) else {
            return hasScheme ? .invalid : .words(text)
        }
        if hasScheme {
            guard let url = webURL(text) else { return .invalid }
            return .page(url)
        }
        if text.hasPrefix("/") { return .invalid }
        let authority = text.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        if let at = authority.firstIndex(of: "@"), at != authority.startIndex,
           authority.index(after: at) < authority.endIndex { return .invalid }
        if authority.contains(".") {
            guard let url = webURL(text), let host = url.host else {
                return authority.endIndex < text.endIndex ? .invalid : .words(text)
            }
            let domain = host.hasSuffix(".") ? host.dropLast() : host[...]
            let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
            guard domain.utf8.count <= 253, labels.count >= 2, let suffix = labels.last,
                  labels.allSatisfy(isDNSLabel) else { return .words(text) }
            // webURL canonicalization requires Foundation to decode the host, which
            // rejects malformed IDNA labels before we inspect its ASCII spelling.
            let isDomain = suffix.hasPrefix("xn--") || (suffix.count >= 2 && suffix.allSatisfy(\.isLetter))
            if (!url.path.isEmpty && url.path != "/") || url.query != nil {
                let isIPv4 = labels.count == 4 && labels.allSatisfy { UInt8($0) != nil }
                return isDomain || isIPv4 ? .page(url) : .words(text)
            }
            guard isDomain else { return .words(text) }
            let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            return .site(URL(string: "https://" + bare)!)
        }
        let name = text.lowercased()
        if (2...30).contains(name.count), name.contains(where: \.isLetter), isDNSLabel(name[...]),
           let url = webURL("\(name).com") {
            return .site(url)
        }
        return .words(text)
    }

    private static func isDNSLabel(_ label: Substring) -> Bool {
        (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    private static func webURL(_ text: String) -> URL? {
        // A colon without :// is an unsupported scheme or credential syntax.
        if text.contains(":"), !text.contains("://") { return nil }
        let address = text.contains("://") ? text : "https://" + text
        guard let url = URL(string: address), let canonical = NewsStory.canonicalLink(url) else { return nil }
        return URL(string: canonical)
    }
}

/// A side-effect-free action for the host's link intake workflow.
public enum LinkIntakeDecision: Equatable, Sendable {
    case pasteStory(url: URL, id: String)
    case addSite(URL)
    case openPlayerOnly(URL)
    case reject

    /// An optional source carries the publisher's reuse policy after site discovery.
    public static func decide(_ text: String, source: NewsSource? = nil) -> Self {
        switch NewsQuery.classify(text) {
        case let .site(url):
            return .addSite(url)
        case let .page(url):
            if source?.playerOnly == true || NewsSource.isNPR(url) {
                return .openPlayerOnly(url)
            }
            guard let id = storyID(for: url) else { return .reject }
            return .pasteStory(url: url, id: id)
        case .empty, .words, .invalid:
            return .reject
        }
    }

    /// Matches iOS's privacy-preserving Your Links ID: canonical URL, SHA-256, first 8 bytes.
    public static func storyID(for url: URL) -> String? {
        guard let canonical = NewsStory.canonicalLink(url) else { return nil }
        return NewsSource.linksSourceID + "#" + LinkIDHash.prefix(canonical)
    }
}

public enum NewsSearch {
    public enum Scope: String, CaseIterable, Sendable { case all, stories, sites, heard }

    /// App-independent projection of a made episode, in the host's desired display order.
    public struct EpisodeDoc: Equatable, Sendable {
        public let id: UUID
        public var title: String
        public var outlet: String?
        public var voices: [String]
        public var parts: [String]
        public var domain: String?
        public var topics: [String]

        public init(id: UUID, title: String, outlet: String? = nil, voices: [String] = [],
                    parts: [String] = [], domain: String? = nil, topics: [String] = []) {
            self.id = id
            self.title = title
            self.outlet = outlet
            self.voices = voices
            self.parts = parts
            self.domain = domain
            self.topics = topics
        }
    }

    public struct EpisodeHit: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let partIndex: Int?
        public let line: String?
    }

    public struct SiteHit: Equatable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let host: String
        public var following: Bool
        public var topics: [String]
        public var sections: [String]
    }

    public struct Results: Equatable, Sendable {
        public var link: URL?
        public var lookup: String?
        public var stories: [NewsStory] = []
        public var sites: [SiteHit] = []
        public var episodes: [EpisodeHit] = []
        public var moreStories = false
        public var moreSites = false
        public var moreEpisodes = false
        public var isEmpty: Bool {
            link == nil && lookup == nil && stories.isEmpty && sites.isEmpty && episodes.isEmpty
        }
    }

    public static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
    }

    public static func terms(_ text: String) -> [String] {
        fold(text).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    public static func matches(_ terms: [String], _ fields: [String]) -> Bool {
        guard !terms.isEmpty else { return false }
        let haystack = fold(fields.joined(separator: " \u{1f} "))
        return terms.allSatisfy { haystack.contains($0) }
    }

    /// All sections show at most `perSection`; a dedicated scope returns every match.
    /// Search never contacts a site. The link and lookup fields are host actions to offer.
    public static func query(_ text: String, scope: Scope, snapshot: NewsSnapshot,
                             episodes docs: [EpisodeDoc], perSection: Int = 3) -> Results {
        let terms = terms(text)
        guard !terms.isEmpty else { return Results() }
        var result = Results()
        switch NewsQuery.classify(text) {
        case let .page(url): result.link = url
        case let .site(url): result.lookup = url.host
        case .invalid: return result
        case .empty, .words: break
        }
        let followedIDs = Set(snapshot.topics.filter(\.followed).flatMap(\.sourceIDs))
        var sourceByID: [String: NewsSource] = [:]
        for source in snapshot.sources { sourceByID[source.id] = source }
        func topics(for source: NewsSource) -> [String] {
            snapshot.topics.filter { $0.sourceIDs.contains(source.id) || source.topicID == $0.id }.map(\.name)
        }
        func following(_ source: NewsSource) -> Bool { source.addedByUser || followedIDs.contains(source.id) }
        let siteMatches = snapshot.sources.filter { source in
            !source.isLinks && matches(terms, [source.title, source.site.host ?? "", source.feed.host ?? ""] + topics(for: source))
        }
        // Check all matched sites before applying a scope or section limit.
        if let lookup = result.lookup {
            let name = lookup.split(separator: ".").first.map(String.init) ?? lookup
            if siteMatches.contains(where: { fold($0.site.host ?? "").contains(fold(name)) }) { result.lookup = nil }
        }
        if scope == .all || scope == .stories {
            result.stories = StoryRules.newestFirst(snapshot.stories.filter { story in
                guard snapshot.states[story.id]?.deleted != true else { return false }
                let source = sourceByID[story.sourceID]
                guard story.sourceID == NewsSource.linksSourceID || source.map(following) == true else { return false }
                return matches(terms, [story.title, story.excerpt, story.siteName ?? source?.title ?? "",
                                       story.link?.host ?? source?.site.host ?? ""] + (source.map(topics) ?? []))
            })
        }
        if scope == .all || scope == .sites {
            var seen = Set<String>()
            var groups: [String: Int] = [:]
            for source in siteMatches where seen.insert(source.id).inserted {
                let host = bareHost(source.site)
                let key = "\(fold(source.title).utf8.count):\(fold(source.title)):\(host)"
                if let index = groups[key] {
                    result.sites[index].following = result.sites[index].following || following(source)
                    result.sites[index].sections.append(source.id)
                    for topic in topics(for: source) where !result.sites[index].topics.contains(topic) {
                        result.sites[index].topics.append(topic)
                    }
                } else {
                    groups[key] = result.sites.count
                    result.sites.append(.init(id: source.id, title: source.title, host: host, following: following(source),
                                              topics: topics(for: source), sections: [source.id]))
                }
            }
        }
        if scope == .all || scope == .heard {
            result.episodes = docs.compactMap { doc in
                if matches(terms, [doc.title, doc.outlet ?? "", doc.domain ?? ""] + doc.voices + doc.topics) {
                    return EpisodeHit(id: doc.id, partIndex: nil, line: nil)
                }
                guard let index = doc.parts.firstIndex(where: { matches(terms, [$0]) }) else { return nil }
                return EpisodeHit(id: doc.id, partIndex: index, line: doc.parts[index])
            }
        }
        if scope == .all {
            let count = max(0, perSection)
            result.moreStories = result.stories.count > count
            result.moreSites = result.sites.count > count
            result.moreEpisodes = result.episodes.count > count
            result.stories = Array(result.stories.prefix(count))
            result.sites = Array(result.sites.prefix(count))
            result.episodes = Array(result.episodes.prefix(count))
        }
        return result
    }

    private static func bareHost(_ url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// SHA-256 compatibility hash, implemented locally to keep NewsKit Foundation-only.
private enum LinkIDHash {
    static func prefix(_ text: String) -> String {
        var bytes = Array(text.utf8)
        let length = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        bytes.append(contentsOf: repeatElement(0, count: (56 - bytes.count % 64 + 64) % 64))
        withUnsafeBytes(of: length.bigEndian) { bytes.append(contentsOf: $0) }
        var hash: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                              0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var words = [UInt32](repeating: 0, count: 64)
        for block in stride(from: 0, to: bytes.count, by: 64) {
            for index in 0..<16 {
                let offset = block + index * 4
                words[index] = UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
                    | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
            }
            for index in 16..<64 {
                let a = words[index - 15], b = words[index - 2]
                let s0 = rotate(a, 7) ^ rotate(a, 18) ^ (a >> 3)
                let s1 = rotate(b, 17) ^ rotate(b, 19) ^ (b >> 10)
                words[index] = words[index - 16] &+ s0 &+ words[index - 7] &+ s1
            }
            var a = hash[0], b = hash[1], c = hash[2], d = hash[3]
            var e = hash[4], f = hash[5], g = hash[6], h = hash[7]
            for index in 0..<64 {
                let s1 = rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)
                let choice = (e & f) ^ (~e & g)
                let temp1 = h &+ s1 &+ choice &+ constants[index] &+ words[index]
                let s0 = rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ majority
                h = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            for (index, word) in [a, b, c, d, e, f, g, h].enumerated() { hash[index] &+= word }
        }
        return hash.prefix(2).map { String(format: "%08x", $0) }.joined()
    }

    private static func rotate(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value >> count) | (value << (32 - count))
    }

    private static let constants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]
}
