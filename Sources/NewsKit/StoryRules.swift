import Foundation

/// Pure refresh and presentation rules. IDs are already globally framed by ingestion.
public enum StoryRules {
    public struct Limits: Equatable, Sendable {
        public var keepFor: TimeInterval
        public var maxStoriesPerSource: Int

        public init(keepFor: TimeInterval, maxStoriesPerSource: Int) {
            self.keepFor = keepFor
            self.maxStoriesPerSource = maxStoriesPerSource
        }

        public static let standard = Limits(keepFor: 7 * 86400, maxStoriesPerSource: 200)
    }

    public static let briefingWindow: TimeInterval = 36 * 3600

    /// Refreshes rows by their existing ID, then bounds and merges the visible stories.
    /// Every other snapshot field, including deleted-story tombstones, is preserved.
    /// Your Links needs no source record, does not expire, and never folds into feeds.
    public static func merge(
        existing: NewsSnapshot, incoming: [NewsStory], now: Date, limits: Limits
    ) -> NewsSnapshot {
        var snapshot = existing
        var rows: [String: NewsStory] = [:]
        for story in existing.stories { rows[story.id] = story }
        for story in incoming {
            guard var kept = rows[story.id] else {
                rows[story.id] = story
                continue
            }
            kept.title = story.title
            kept.link = story.link
            kept.excerpt = story.excerpt
            kept.fullText = story.fullText
            kept.published = story.published ?? kept.published
            kept.imageURL = story.imageURL ?? kept.imageURL
            kept.siteName = story.siteName ?? kept.siteName
            kept.logoURL = story.logoURL ?? kept.logoURL
            kept.language = story.language ?? kept.language
            kept.feedURL = story.feedURL ?? kept.feedURL
            kept.also = credits(kept.also + story.also, excluding: kept.sourceID)
            rows[story.id] = kept
        }
        let cutoff = now.addingTimeInterval(-max(0, limits.keepFor))
        var counts: [String: Int] = [:]
        let bounded = newestFirst(Array(rows.values)).filter { story in
            guard story.sourceID == NewsSource.linksSourceID || date(story) >= cutoff else { return false }
            let count = counts[story.sourceID, default: 0]
            guard count < max(0, limits.maxStoriesPerSource) else { return false }
            counts[story.sourceID] = count + 1
            return true
        }
        // A syndicated refresh must keep the ID whose listener state is already visible.
        // Prefer established rows while choosing a representative, then restore date order.
        let establishedIDs = Set(existing.stories.map(\.id))
        let representativesFirst = bounded.filter { establishedIDs.contains($0.id) }
            + bounded.filter { !establishedIDs.contains($0.id) }
        var kept: [(story: NewsStory, tokens: Set<String>, link: String?)] = []
        for story in representativesFirst {
            let tokens = significantTokens(story.title)
            let link = story.link.flatMap(NewsStory.canonicalLink)
            if story.sourceID != NewsSource.linksSourceID,
               let index = kept.firstIndex(where: {
                   $0.story.sourceID != NewsSource.linksSourceID &&
                   ((link != nil && link == $0.link) || similar(tokens, $0.tokens))
               }) {
                kept[index].story.also = credits(
                    kept[index].story.also + [story.sourceID] + story.also,
                    excluding: kept[index].story.sourceID
                )
            } else {
                var row = story
                row.also = credits(row.also, excluding: row.sourceID)
                kept.append((row, tokens, link))
            }
        }
        snapshot.stories = newestFirst(kept.map(\.story).filter { existing.states[$0.id]?.deleted != true })
        return snapshot
    }

    public static func newStories(
        _ stories: [NewsStory], states: [String: NewsStoryState], lastBriefing: Date?, now: Date
    ) -> [NewsStory] {
        let cutoff = max(lastBriefing ?? .distantPast, now.addingTimeInterval(-briefingWindow))
        return newestFirst(stories.filter { story in
            let state = states[story.id]
            return date(story) > cutoff && state?.heard != true && state?.passed != true && state?.deleted != true
        })
    }

    /// Newest publication (else first fetch), with a locale-independent ID tie break.
    public static func newestFirst(_ stories: [NewsStory]) -> [NewsStory] {
        stories.sorted {
            if date($0) != date($1) { return date($0) > date($1) }
            return $0.id.utf8.lexicographicallyPrecedes($1.id.utf8)
        }
    }

    public static func titlesSimilar(_ first: String, _ second: String) -> Bool {
        similar(significantTokens(first), significantTokens(second))
    }

    /// At least 70% of the headline's letters must be Latin; an outlet suffix is ignored.
    public static func readableTitle(_ title: String) -> Bool {
        let stripped = title.replacingOccurrences(of: "\\s+[-\u{2013}]\\s+[^-\u{2013}]{1,40}$", with: "", options: .regularExpression)
        let headline = stripped.isEmpty ? title : stripped
        let letters = headline.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard letters > 0 else { return false }
        let latin = latinLetter.numberOfMatches(in: headline, range: NSRange(headline.startIndex..., in: headline))
        return Double(latin) / Double(letters) >= 0.7
    }

    private static let latinLetter = try! NSRegularExpression(pattern: "[\\p{L}&&\\p{Script=Latin}]")

    private static func date(_ story: NewsStory) -> Date { story.published ?? story.fetched }

    private static func credits(_ sources: [String], excluding primary: String) -> [String] {
        var seen: Set<String> = [primary]
        return sources.filter { seen.insert($0).inserted }
    }

    private static func significantTokens(_ title: String) -> Set<String> {
        Set(title.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")) }
            .filter { $0.count >= 5 }.map(String.init))
    }

    private static func similar(_ first: Set<String>, _ second: Set<String>) -> Bool {
        let count = max(1, min(first.count, second.count))
        return Double(first.intersection(second).count) / Double(count) >= 0.5
    }
}
