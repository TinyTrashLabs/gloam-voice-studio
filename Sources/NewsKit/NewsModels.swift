import Foundation

public struct NewsTopic: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var sourceIDs: [String]
    public var voiceSlug: String?
    public var followed: Bool

    /// Omitted source IDs default to an empty list, and omitted follow state defaults to false.
    public init(
        id: String,
        name: String,
        sourceIDs: [String] = [],
        voiceSlug: String? = nil,
        followed: Bool = false
    ) {
        self.id = id
        self.name = name
        self.sourceIDs = sourceIDs
        self.voiceSlug = voiceSlug
        self.followed = followed
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try fields.decode(String.self, forKey: .id),
            name: try fields.decode(String.self, forKey: .name),
            sourceIDs: try fields.decodeIfPresent([String].self, forKey: .sourceIDs) ?? [],
            voiceSlug: try fields.decodeIfPresent(String.self, forKey: .voiceSlug),
            followed: try fields.decodeIfPresent(Bool.self, forKey: .followed) ?? false
        )
    }
}

/// A followed site and its News refresh and reuse metadata.
public struct NewsSource: Codable, Hashable, Identifiable, Sendable {
    /// Pasted stories use this ID for Your Links, a local collection outside the
    /// snapshot's followed sources. It has no site or feed URL.
    public static let linksSourceID = "user-links"

    public let id: String
    public var title: String
    public var site: URL
    public var feed: URL
    /// The feed carries whole articles, so no page fetch is needed.
    public var fullText: Bool
    /// The site's stated terms allow Gloam to summarize its stories.
    public var summaries: Bool
    public var terms: String?
    public var addedByUser: Bool
    public var topicID: String?
    public var lastFetched: Date?
    public var lastError: String?
    public var failures: Int
    public var etag: String?
    public var lastModified: String?
    public var logoURL: URL?
    /// True for a logo declared by the feed, false for a site icon, nil when unknown.
    public var logoFromFeed: Bool?
    public var logoChecked: Date?
    public var summary: String?
    private let playerOnlyByTerms: Bool

    public var isLinks: Bool { id == Self.linksSourceID }

    /// Such sources can open their own player or website. They cannot generate News audio.
    public var playerOnly: Bool {
        !isLinks && (playerOnlyByTerms || Self.isNPR(site) || Self.isNPR(feed))
    }

    public static func isNPR(_ url: URL) -> Bool {
        guard var host = url.host?.lowercased() else { return false }
        // A terminal dot denotes the DNS root, not a different publisher.
        if host.hasSuffix(".") { host.removeLast() }
        return host == "npr.org" || host.hasSuffix(".npr.org")
    }

    /// Omitted capabilities and user-added state default to false. Unknown metadata is nil,
    /// and sources start with zero consecutive failures.
    public init(
        id: String,
        title: String,
        site: URL,
        feed: URL,
        fullText: Bool = false,
        summaries: Bool = false,
        terms: String? = nil,
        addedByUser: Bool = false,
        topicID: String? = nil,
        lastFetched: Date? = nil,
        lastError: String? = nil,
        failures: Int = 0,
        etag: String? = nil,
        lastModified: String? = nil,
        logoURL: URL? = nil,
        logoFromFeed: Bool? = nil,
        logoChecked: Date? = nil,
        summary: String? = nil,
        playerOnly: Bool = false
    ) {
        self.id = id
        self.title = title
        self.site = site
        self.feed = feed
        self.fullText = fullText
        self.summaries = summaries
        self.terms = terms
        self.addedByUser = addedByUser
        self.topicID = topicID
        self.lastFetched = lastFetched
        self.lastError = lastError
        self.failures = failures
        self.etag = etag
        self.lastModified = lastModified
        self.logoURL = logoURL
        self.logoFromFeed = logoFromFeed
        self.logoChecked = logoChecked
        self.summary = summary
        self.playerOnlyByTerms = playerOnly
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, site, feed, fullText, summaries, terms, addedByUser, topicID
        case lastFetched, lastError, failures, etag, lastModified, logoURL, logoFromFeed
        case logoChecked, summary
        case playerOnlyByTerms = "playerOnly"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try fields.decode(String.self, forKey: .id),
            title: try fields.decode(String.self, forKey: .title),
            site: try fields.decodeWebURL(forKey: .site),
            feed: try fields.decodeWebURL(forKey: .feed),
            fullText: try fields.decodeIfPresent(Bool.self, forKey: .fullText) ?? false,
            summaries: try fields.decodeIfPresent(Bool.self, forKey: .summaries) ?? false,
            terms: try fields.decodeIfPresent(String.self, forKey: .terms),
            addedByUser: try fields.decodeIfPresent(Bool.self, forKey: .addedByUser) ?? false,
            topicID: try fields.decodeIfPresent(String.self, forKey: .topicID),
            lastFetched: try fields.decodeIfPresent(Date.self, forKey: .lastFetched),
            lastError: try fields.decodeIfPresent(String.self, forKey: .lastError),
            failures: try fields.decodeIfPresent(Int.self, forKey: .failures) ?? 0,
            etag: try fields.decodeIfPresent(String.self, forKey: .etag),
            lastModified: try fields.decodeIfPresent(String.self, forKey: .lastModified),
            logoURL: try fields.decodeWebURLIfPresent(forKey: .logoURL),
            logoFromFeed: try fields.decodeIfPresent(Bool.self, forKey: .logoFromFeed),
            logoChecked: try fields.decodeIfPresent(Date.self, forKey: .logoChecked),
            summary: try fields.decodeIfPresent(String.self, forKey: .summary),
            playerOnly: try fields.decodeIfPresent(Bool.self, forKey: .playerOnlyByTerms) ?? false
        )
    }
}

public struct NewsStory: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    /// Pasted stories use `NewsSource.linksSourceID`, which has no followed source.
    public let sourceID: String
    public var title: String
    public var link: URL?
    public var excerpt: String
    public var fullText: String?
    public var published: Date?
    public var fetched: Date
    /// Other sources that carried the same story.
    public var also: [String]
    public var imageURL: URL?
    /// A pasted link's outlet, logo, language and discoverable feed.
    public var siteName: String?
    public var logoURL: URL?
    public var language: String?
    public var feedURL: URL?

    /// Unknown metadata is nil, and an omitted excerpt or list of other sources is empty.
    public init(
        id: String,
        sourceID: String,
        title: String,
        link: URL? = nil,
        excerpt: String = "",
        fullText: String? = nil,
        published: Date? = nil,
        fetched: Date,
        also: [String] = [],
        imageURL: URL? = nil,
        siteName: String? = nil,
        logoURL: URL? = nil,
        language: String? = nil,
        feedURL: URL? = nil
    ) {
        self.id = id
        self.sourceID = sourceID
        self.title = title
        self.link = link
        self.excerpt = excerpt
        self.fullText = fullText
        self.published = published
        self.fetched = fetched
        self.also = also
        self.imageURL = imageURL
        self.siteName = siteName
        self.logoURL = logoURL
        self.language = language
        self.feedURL = feedURL
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try fields.decode(String.self, forKey: .id),
            sourceID: try fields.decode(String.self, forKey: .sourceID),
            title: try fields.decode(String.self, forKey: .title),
            link: try fields.decodeWebURLIfPresent(forKey: .link),
            excerpt: try fields.decodeIfPresent(String.self, forKey: .excerpt) ?? "",
            fullText: try fields.decodeIfPresent(String.self, forKey: .fullText),
            published: try fields.decodeIfPresent(Date.self, forKey: .published),
            fetched: try fields.decode(Date.self, forKey: .fetched),
            also: try fields.decodeIfPresent([String].self, forKey: .also) ?? [],
            imageURL: try fields.decodeWebURLIfPresent(forKey: .imageURL),
            siteName: try fields.decodeIfPresent(String.self, forKey: .siteName),
            logoURL: try fields.decodeWebURLIfPresent(forKey: .logoURL),
            language: try fields.decodeIfPresent(String.self, forKey: .language),
            feedURL: try fields.decodeWebURLIfPresent(forKey: .feedURL)
        )
    }

    /// The iOS-compatible feed-local token. Prefers the GUID, then the canonical
    /// link, then the stable title/source hash. Use `makePersistedID` to key saved stories.
    public static func makeID(guid: String?, link: URL?, title: String, sourceID: String) -> String {
        feedToken(guid: guid, link: link, title: title, sourceID: sourceID).value
    }

    /// The source-scoped ID used for feed stories and their saved listener state.
    /// Its format is `v1:<source byte count>:<source base64>:<kind>:<token byte count>:<token base64>`.
    /// Kind is `guid`, `url`, or `fallback`. Lengths count the original UTF-8 bytes,
    /// which the Base64 fields preserve in Swift string keys.
    public static func makePersistedID(guid: String?, link: URL?, title: String, sourceID: String) -> String {
        let token = feedToken(guid: guid, link: link, title: title, sourceID: sourceID)
        return "v1:\(frame(sourceID)):\(token.kind.rawValue):\(frame(token.value))"
    }

    private enum FeedTokenKind: String {
        case guid, url, fallback
    }

    private static func feedToken(
        guid: String?, link: URL?, title: String, sourceID: String
    ) -> (kind: FeedTokenKind, value: String) {
        if let guid, !guid.isEmpty { return (.guid, guid) }
        if let link, let canonical = canonicalLink(link) { return (.url, canonical) }
        return (.fallback, LegacyStoryID.prefix(for: "\(title)|\(sourceID)"))
    }

    private static func frame(_ value: String) -> String {
        let bytes = Data(value.utf8)
        return "\(bytes.count):\(bytes.base64EncodedString())"
    }

    /// Canonicalizes an HTTP(S) address by lowercasing its scheme and host and
    /// removing fragments and tracking parameters whose names start with `utm_`.
    public static func canonicalLink(_ url: URL) -> String? {
        guard var parts = webURLComponents(url) else { return nil }

        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        parts.fragment = nil
        let kept = parts.percentEncodedQueryItems?.filter { item in
            let name = item.name.removingPercentEncoding ?? item.name
            return !name.lowercased().hasPrefix("utm_")
        }
        parts.percentEncodedQueryItems = kept?.isEmpty == false ? kept : nil
        return parts.string
    }
}

/// The listener's state for a single story, keyed by the same stable ID as the story.
public struct NewsStoryState: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var heard: Bool
    public var passed: Bool
    public var heardAt: Date?
    /// The label used when it was heard, such as "WHOLE STORY".
    public var heardAs: String?
    public var deleted: Bool
    public var voice: String?
    public var language: String?
    public var storyLength: NewsJob.StoryLength?
    /// A story that plays in its original publisher's player.
    public var radio: Bool
    public var radioDuration: String?
    public var radioEmbed: URL?
    public var radioChecked: Bool

    /// Flags default to false, and unknown choices and player metadata to nil.
    public init(
        id: String,
        heard: Bool = false,
        passed: Bool = false,
        heardAt: Date? = nil,
        heardAs: String? = nil,
        deleted: Bool = false,
        voice: String? = nil,
        language: String? = nil,
        radio: Bool = false,
        radioDuration: String? = nil,
        radioEmbed: URL? = nil,
        radioChecked: Bool = false,
        storyLength: NewsJob.StoryLength? = nil
    ) {
        self.id = id
        self.heard = heard
        self.passed = passed
        self.heardAt = heardAt
        self.heardAs = heardAs
        self.deleted = deleted
        self.voice = voice
        self.language = language
        self.radio = radio
        self.radioDuration = radioDuration
        self.radioEmbed = radioEmbed
        self.radioChecked = radioChecked
        self.storyLength = storyLength
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try fields.decode(String.self, forKey: .id),
            heard: try fields.decodeIfPresent(Bool.self, forKey: .heard) ?? false,
            passed: try fields.decodeIfPresent(Bool.self, forKey: .passed) ?? false,
            heardAt: try fields.decodeIfPresent(Date.self, forKey: .heardAt),
            heardAs: try fields.decodeIfPresent(String.self, forKey: .heardAs),
            deleted: try fields.decodeIfPresent(Bool.self, forKey: .deleted) ?? false,
            voice: try fields.decodeIfPresent(String.self, forKey: .voice),
            language: try fields.decodeIfPresent(String.self, forKey: .language),
            radio: try fields.decodeIfPresent(Bool.self, forKey: .radio) ?? false,
            radioDuration: try fields.decodeIfPresent(String.self, forKey: .radioDuration),
            radioEmbed: try fields.decodeWebURLIfPresent(forKey: .radioEmbed),
            radioChecked: try fields.decodeIfPresent(Bool.self, forKey: .radioChecked) ?? false,
            storyLength: try fields.decodeIfPresent(NewsJob.StoryLength.self, forKey: .storyLength)
        )
    }
}

public enum NewsModelError: Error, Equatable, Sendable {
    case unsupportedSchema(Int)
    /// Names the invalid URL field without disclosing its value.
    case invalidURL(field: String)
}

private func webURLComponents(_ url: URL) -> URLComponents? {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
          let scheme = parts.scheme?.lowercased(),
          scheme == "https" || scheme == "http",
          let host = parts.host, !host.isEmpty,
          parts.percentEncodedUser == nil,
          parts.percentEncodedPassword == nil else { return nil }
    return parts
}

private extension KeyedDecodingContainer {
    func decodeWebURL(forKey key: Key) throws -> URL {
        let invalidURL = NewsModelError.invalidURL(field: key.stringValue)
        do {
            let url = try decode(URL.self, forKey: key)
            guard webURLComponents(url) != nil else { throw invalidURL }
            return url
        } catch DecodingError.dataCorrupted {
            throw invalidURL
        }
    }

    func decodeWebURLIfPresent(forKey key: Key) throws -> URL? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeWebURL(forKey: key)
    }
}

/// The saved News document. Absent collections decode as empty, and absent
/// briefing and starter-catalog metadata decode as nil.
public struct NewsSnapshot: Codable, Hashable, Identifiable, Sendable {
    public static let currentSchema = 1

    /// The identity of the News document across saved revisions.
    public var id: String { "news" }
    public let schemaVersion: Int
    public var topics: [NewsTopic]
    /// Followed sites only. Pasted stories use `NewsSource.linksSourceID` without a source entry.
    public var sources: [NewsSource]
    public var stories: [NewsStory]
    public var states: [String: NewsStoryState]
    public var lastBriefing: Date?
    public var starterVersion: Int?
    public var removedSourceIDs: [String]

    public init(
        topics: [NewsTopic] = [],
        sources: [NewsSource] = [],
        stories: [NewsStory] = [],
        states: [String: NewsStoryState] = [:],
        lastBriefing: Date? = nil,
        starterVersion: Int? = nil,
        removedSourceIDs: [String] = []
    ) {
        self.schemaVersion = Self.currentSchema
        self.topics = topics
        self.sources = sources
        self.stories = stories
        self.states = states
        self.lastBriefing = lastBriefing
        self.starterVersion = starterVersion
        self.removedSourceIDs = removedSourceIDs
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let version = try fields.decode(Int.self, forKey: .schemaVersion)
        guard version == 1 else { throw NewsModelError.unsupportedSchema(version) }
        self.init(
            topics: try fields.decodeIfPresent([NewsTopic].self, forKey: .topics) ?? [],
            sources: try fields.decodeIfPresent([NewsSource].self, forKey: .sources) ?? [],
            stories: try fields.decodeIfPresent([NewsStory].self, forKey: .stories) ?? [],
            states: try fields.decodeIfPresent([String: NewsStoryState].self, forKey: .states) ?? [:],
            lastBriefing: try fields.decodeIfPresent(Date.self, forKey: .lastBriefing),
            starterVersion: try fields.decodeIfPresent(Int.self, forKey: .starterVersion),
            removedSourceIDs: try fields.decodeIfPresent([String].self, forKey: .removedSourceIDs) ?? []
        )
    }

    /// Decodes supported versions using the default Foundation JSON date format.
    /// Persisted URLs must have a host and use HTTP(S) without credentials.
    public static func decodeMigrating(_ data: Data) throws -> NewsSnapshot {
        try JSONDecoder().decode(Self.self, from: data)
    }
}

/// The first 64 bits of SHA-1, used exclusively for compatibility with iOS story IDs.
private enum LegacyStoryID {
    static func prefix(for input: String) -> String {
        var bytes = Array(input.utf8)
        let bitCount = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        let padding = (56 - bytes.count % 64 + 64) % 64
        bytes.append(contentsOf: repeatElement(0, count: padding))
        withUnsafeBytes(of: bitCount.bigEndian) { bytes.append(contentsOf: $0) }

        var hash: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        var words = [UInt32](repeating: 0, count: 80)
        for block in stride(from: 0, to: bytes.count, by: 64) {
            for index in 0..<16 {
                let offset = block + index * 4
                words[index] = UInt32(bytes[offset]) << 24
                    | UInt32(bytes[offset + 1]) << 16
                    | UInt32(bytes[offset + 2]) << 8
                    | UInt32(bytes[offset + 3])
            }
            for index in 16..<80 {
                words[index] = rotateLeft(
                    words[index - 3] ^ words[index - 8] ^ words[index - 14] ^ words[index - 16],
                    by: 1
                )
            }

            var (a, b, c, d, e) = (hash[0], hash[1], hash[2], hash[3], hash[4])
            for (index, word) in words.enumerated() {
                let mix: UInt32
                let constant: UInt32
                switch index {
                case 0..<20:
                    mix = (b & c) | (~b & d)
                    constant = 0x5A827999
                case 20..<40:
                    mix = b ^ c ^ d
                    constant = 0x6ED9EBA1
                case 40..<60:
                    mix = (b & c) | (b & d) | (c & d)
                    constant = 0x8F1BBCDC
                default:
                    mix = b ^ c ^ d
                    constant = 0xCA62C1D6
                }
                let next = rotateLeft(a, by: 5) &+ mix &+ e &+ constant &+ word
                e = d
                d = c
                c = rotateLeft(b, by: 30)
                b = a
                a = next
            }
            hash[0] &+= a
            hash[1] &+= b
            hash[2] &+= c
            hash[3] &+= d
            hash[4] &+= e
        }
        return String(format: "%08x%08x", hash[0], hash[1])
    }

    private static func rotateLeft(_ value: UInt32, by count: Int) -> UInt32 {
        (value << count) | (value >> (32 - count))
    }
}
