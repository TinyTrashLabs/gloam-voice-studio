import Foundation
import CryptoKit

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

/// A followed site or the local collection of pasted links.
public struct NewsSource: Codable, Hashable, Identifiable, Sendable {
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

    private static func isNPR(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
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
            site: try fields.decode(URL.self, forKey: .site),
            feed: try fields.decode(URL.self, forKey: .feed),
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
            logoURL: try fields.decodeIfPresent(URL.self, forKey: .logoURL),
            logoFromFeed: try fields.decodeIfPresent(Bool.self, forKey: .logoFromFeed),
            logoChecked: try fields.decodeIfPresent(Date.self, forKey: .logoChecked),
            summary: try fields.decodeIfPresent(String.self, forKey: .summary),
            playerOnly: try fields.decodeIfPresent(Bool.self, forKey: .playerOnlyByTerms) ?? false
        )
    }
}

public struct NewsStory: Codable, Hashable, Identifiable, Sendable {
    public let id: String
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
            link: try fields.decodeIfPresent(URL.self, forKey: .link),
            excerpt: try fields.decodeIfPresent(String.self, forKey: .excerpt) ?? "",
            fullText: try fields.decodeIfPresent(String.self, forKey: .fullText),
            published: try fields.decodeIfPresent(Date.self, forKey: .published),
            fetched: try fields.decode(Date.self, forKey: .fetched),
            also: try fields.decodeIfPresent([String].self, forKey: .also) ?? [],
            imageURL: try fields.decodeIfPresent(URL.self, forKey: .imageURL),
            siteName: try fields.decodeIfPresent(String.self, forKey: .siteName),
            logoURL: try fields.decodeIfPresent(URL.self, forKey: .logoURL),
            language: try fields.decodeIfPresent(String.self, forKey: .language),
            feedURL: try fields.decodeIfPresent(URL.self, forKey: .feedURL)
        )
    }

    /// Prefers the feed's GUID, then its canonical link, then the iOS-compatible title/source hash.
    public static func makeID(guid: String?, link: URL?, title: String, sourceID: String) -> String {
        if let guid, !guid.isEmpty { return guid }
        if let link, let canonical = canonicalLink(link) { return canonical }
        // SHA-1 is used only to preserve the existing stable ID format.
        let digest = Insecure.SHA1.hash(data: Data("\(title)|\(sourceID)".utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Canonicalizes an HTTP(S) address by lowercasing its scheme and host and
    /// removing fragments and tracking parameters whose names start with `utm_`.
    public static func canonicalLink(_ url: URL) -> String? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }

        parts.scheme = scheme
        parts.host = host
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
        radioChecked: Bool = false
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
            radioEmbed: try fields.decodeIfPresent(URL.self, forKey: .radioEmbed),
            radioChecked: try fields.decodeIfPresent(Bool.self, forKey: .radioChecked) ?? false
        )
    }
}

public enum NewsModelError: Error, Equatable, Sendable {
    case unsupportedSchema(Int)
}

/// The saved News document. Absent collections decode as empty, and absent
/// briefing and starter-catalog metadata decode as nil.
public struct NewsSnapshot: Codable, Hashable, Identifiable, Sendable {
    public static let currentSchema = 1

    /// The identity of the News document across saved revisions.
    public var id: String { "news" }
    public let schemaVersion: Int
    public var topics: [NewsTopic]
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
    public static func decodeMigrating(_ data: Data) throws -> NewsSnapshot {
        try JSONDecoder().decode(Self.self, from: data)
    }
}
