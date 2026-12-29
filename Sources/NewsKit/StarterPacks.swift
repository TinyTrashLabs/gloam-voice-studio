import Foundation

/// Curated starter topics and publisher reuse metadata, bundled independently of any app.
public struct StarterPack: Codable, Sendable {
    public let version: Int
    public let retired: [String]?
    public let topics: [Topic]

    public struct Topic: Codable, Sendable {
        public let id: String
        public let name: String
        public let sources: [Source]
    }

    public struct Source: Codable, Sendable {
        public let id: String
        public let title: String
        public let site: URL
        public let feed: URL
        public let fullText: Bool
        public let summaries: Bool
        public let terms: String?
        public let playerOnly: Bool

        public init(from decoder: Decoder) throws {
            // Reuse the public model's URL validation and publisher player-only policy.
            let source = try NewsSource(from: decoder)
            id = source.id
            title = source.title
            site = source.site
            feed = source.feed
            fullText = source.fullText
            summaries = source.summaries
            terms = source.terms
            playerOnly = source.playerOnly
        }
    }
}

public enum StarterPackCatalog {
    public enum LoadError: Error, Sendable { case missing, invalidCatalog }

    public static func load() throws -> StarterPack {
        guard let url = Bundle.module.url(forResource: "StarterPacks", withExtension: "json") else {
            throw LoadError.missing
        }
        do { return try JSONDecoder().decode(StarterPack.self, from: Data(contentsOf: url)) }
        catch { throw LoadError.invalidCatalog }
    }
}
