import Foundation

/// A voice as the briefing script sees it: what to call it on air, and whether it's
/// the listener's own clone (which has no stage name worth saying).
public struct BriefingVoice: Codable, Hashable, Sendable {
    public let slug: String
    public let name: String
    public let isOwnClone: Bool

    public init(slug: String, name: String, isOwnClone: Bool = false) {
        self.slug = slug
        self.name = name
        self.isOwnClone = isOwnClone
    }
}

public enum SegmentMode: Codable, Hashable, Sendable {
    case headline
    case summary(words: Int)
}

public enum BriefingSegment: Codable, Hashable, Sendable {
    public enum HandoffDirection: String, Codable, Sendable { case outgoing, incoming }
    case opening(text: String, voice: BriefingVoice)
    case handoff(text: String, voice: BriefingVoice, direction: HandoffDirection)
    /// Speak the lead and cleaned title. A summary adds the outlet, summaryGap, then its body.
    case story(storyID: String, mode: SegmentMode, voice: BriefingVoice, lead: String)
    case silence(seconds: Double)
    /// The chime is mixed into this pause at its start.
    case chime(seconds: Double)
    case closing(text: String, voice: BriefingVoice)
}

public struct BriefingInput: Sendable {
    public struct Item: Sendable {
        public let storyID: String
        public let title: String
        public let outlet: String
        public let topicID: String
        /// Whether the caller has source text eligible for a summary.
        public let hasSourceText: Bool
        public let published: Date

        public init(storyID: String, title: String, outlet: String, topicID: String,
                    hasSourceText: Bool, published: Date) {
            self.storyID = storyID
            self.title = title
            self.outlet = outlet
            self.topicID = topicID
            self.hasSourceText = hasSourceText
            self.published = published
        }
    }

    public struct TopicInfo: Sendable {
        public let id: String
        public let name: String
        public let voice: BriefingVoice

        public init(id: String, name: String, voice: BriefingVoice) {
            self.id = id
            self.name = name
            self.voice = voice
        }
    }

    public let items: [Item]
    public let topics: [TopicInfo]
    public let mainVoice: BriefingVoice
    public let seconds: Int
    public let summariesAvailable: Bool
    public let now: Date
    public let lastBriefing: Date?
    public let wordsPerMinute: [String: Double]
    public let variant: Int
    public let leftoverCount: Int
    public let calendar: Calendar

    public init(items: [Item], topics: [TopicInfo], mainVoice: BriefingVoice,
                seconds: Int, summariesAvailable: Bool, now: Date, lastBriefing: Date? = nil,
                wordsPerMinute: [String: Double] = [:], variant: Int = 0, leftoverCount: Int = 0,
                calendar: Calendar) {
        self.items = items
        self.topics = topics
        self.mainVoice = mainVoice
        self.seconds = seconds
        self.summariesAvailable = summariesAvailable
        self.now = now
        self.lastBriefing = lastBriefing
        self.wordsPerMinute = wordsPerMinute
        self.variant = variant
        self.leftoverCount = leftoverCount
        self.calendar = calendar
    }
}

extension BriefingInput {
    /// Selects eligible stories from followed topics and listener-added sites.
    /// The host supplies installed voices by slug and the listener's current clock.
    public init(snapshot: NewsSnapshot, mainVoice: BriefingVoice, voicesBySlug: [String: BriefingVoice],
                seconds: Int, summariesAvailable: Bool, now: Date, calendar: Calendar,
                wordsPerMinute: [String: Double] = [:]) {
        let followed = snapshot.topics.filter(\.followed)
        var topics = followed.map { topic in
            TopicInfo(id: topic.id, name: topic.name, voice: topic.voiceSlug.flatMap { voicesBySlug[$0] } ?? mainVoice)
        }
        var topicForSource: [String: String] = [:]
        for topic in followed {
            for id in topic.sourceIDs where topicForSource[id] == nil { topicForSource[id] = topic.id }
        }

        let ownSites = snapshot.sources.filter {
            $0.addedByUser && !$0.isLinks && $0.topicID == nil && topicForSource[$0.id] == nil
        }
        if !ownSites.isEmpty {
            var ownID = "your-sites"
            let topicIDs = Set(topics.map(\.id))
            while topicIDs.contains(ownID) { ownID += "-" }
            topics.append(TopicInfo(id: ownID, name: "your sites", voice: mainVoice))
            for site in ownSites { topicForSource[site.id] = ownID }
        }

        let sources = Dictionary(snapshot.sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let fresh = StoryRules.newStories(snapshot.stories, states: snapshot.states,
                                          lastBriefing: snapshot.lastBriefing, now: now)
        let items = fresh.compactMap { story -> Item? in
            guard let topic = topicForSource[story.sourceID], let source = sources[story.sourceID],
                  !source.isLinks, !source.playerOnly, story.link.map(NewsSource.isNPR) != true,
                  snapshot.states[story.id]?.radio != true,
                  StoryRules.readableTitle(story.title) else { return nil }
            let hasText = source.summaries && (source.addedByUser || (story.fullText?.count ?? 0) >= 600)
            return Item(storyID: story.id, title: story.title, outlet: source.title, topicID: topic,
                        hasSourceText: hasText, published: story.published ?? story.fetched)
        }
        self.init(items: items, topics: topics, mainVoice: mainVoice, seconds: seconds,
                  summariesAvailable: summariesAvailable, now: now, lastBriefing: snapshot.lastBriefing,
                  wordsPerMinute: wordsPerMinute, variant: calendar.ordinality(of: .day, in: .year, for: now) ?? 0,
                  calendar: calendar)
    }
}

public struct BriefingPlan: Codable, Equatable, Sendable {
    public let segments: [BriefingSegment]
    public let estimatedSeconds: Double
    public let storyIDs: [String]
}

/// Writes the spoken script of a News briefing: an opening, each topic introduced by a
/// hand-off between voices, its stories as headlines or summaries, and a closing — fitted
/// to the chosen length. Pure, so the whole script can be tested without rendering.
public enum BriefingPlanner {
    static let summaryWords = 45
    static let defaultWordsPerMinute = 150.0
    static let headlinePause = 0.4
    static let summaryPause = 0.8
    static let topicPause = 1.2
    static let closingPause = 0.8
    /// Silence the builder puts between a summary's title line and its body.
    public static let summaryGap = 0.4
    /// Headlines may run this far past the chosen length.
    static let overrun = 1.1
    /// Summaries take at most this share of the chosen length, so a busy day still
    /// hears a spread of headlines rather than three long stories.
    static let summaryShare = 0.6

    private struct Block { let topic: BriefingInput.TopicInfo; let items: [BriefingInput.Item] }

    /// What's been chosen so far: which stories are in, and which of those are summaries.
    private struct Choice {
        var included: Set<String> = []
        var summarized: Set<String> = []
    }

    /// Per-plan lookups, built once so estimating a trial script stays cheap.
    private struct Context {
        let input: BriefingInput
        let blocks: [Block]
        /// Cleaned title and outlet by story id.
        let titles: [String: (title: String, outlet: String)]
        /// Stories in listed topics, before choosing.
        let available: Int
    }

    public static func plan(_ input: BriefingInput) -> BriefingPlan {
        let blocks = orderedBlocks(input)
        guard !blocks.isEmpty else { return BriefingPlan(segments: [], estimatedSeconds: 0, storyIDs: []) }
        var titles: [String: (title: String, outlet: String)] = [:]
        for block in blocks {
            for item in block.items where titles[item.storyID] == nil {
                titles[item.storyID] = (cleanTitle(item.title, outlet: item.outlet), item.outlet)
            }
        }
        let ctx = Context(input: input, blocks: blocks, titles: titles, available: blocks.reduce(0) { $0 + $1.items.count })

        // Newest of each topic first, then round-robin down the topics.
        let depth = blocks.map(\.items.count).max() ?? 0
        let priority: [BriefingInput.Item] = (0..<depth).flatMap { rank in
            blocks.compactMap { rank < $0.items.count ? $0.items[rank] : nil }
        }
        let length = Double(input.seconds)

        // Reserve the newest headline that fits from each topic before allocating summaries.
        var choice = Choice()
        for block in blocks {
            for item in block.items {
                var trial = choice
                trial.included.insert(item.storyID)
                guard estimate(assemble(trial, ctx), ctx) <= length * overrun else { continue }
                choice = trial
                break
            }
        }
        guard !choice.included.isEmpty else {
            return BriefingPlan(segments: [], estimatedSeconds: 0, storyIDs: [])
        }

        // Allocate summaries in priority order. Later stories may have shorter titles
        // or faster voices and still fit within the remaining summary and script budgets.
        if input.summariesAvailable {
            var summaryTime = 0.0
            for item in priority where item.hasSourceText {
                let cost = summaryCost(item, ctx)
                guard summaryTime + cost <= length * summaryShare else { continue }
                var trial = choice
                trial.included.insert(item.storyID)
                trial.summarized.insert(item.storyID)
                guard estimate(assemble(trial, ctx), ctx) <= length else { continue }
                choice = trial
                summaryTime += cost
            }
        }

        // Then headlines, in the same order, while they fit within the overrun.
        for item in priority where !choice.included.contains(item.storyID) {
            var trial = choice
            trial.included.insert(item.storyID)
            guard estimate(assemble(trial, ctx), ctx) <= length * overrun else { continue }
            choice = trial
        }

        let segments = assemble(choice, ctx)
        let ids = blocks.flatMap { $0.items.map(\.storyID).filter(choice.included.contains) }
        return BriefingPlan(segments: segments, estimatedSeconds: estimate(segments, ctx), storyIDs: ids)
    }

    /// "Good morning" before noon, "Good afternoon" before 6 pm, "Good evening" before 11 pm, else "Hello".
    public static func greeting(at date: Date, calendar: Calendar) -> String {
        switch calendar.component(.hour, from: date) {
        case ..<12: "Good morning"
        case ..<18: "Good afternoon"
        case ..<23: "Good evening"
        default: "Hello"
        }
    }

    /// Whether a title is only the outlet's own name -- a pasted homepage ("smitten kitchen"
    /// from smitten kitchen) -- ignoring case, spaces and punctuation.
    static func titleIsOutlet(_ title: String, outlet: String) -> Bool {
        func folded(_ s: String) -> String {
            String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
        }
        let o = folded(outlet)
        return !o.isEmpty && folded(title) == o
    }

    /// A summary's title line, "<title> From <Outlet>.", said once when the title is the
    /// outlet ("smitten kitchen.", never "smitten kitchen. From smitten kitchen.").
    /// `title` is already cleaned (`cleanTitle`).
    public static func titleLine(_ title: String, outlet: String) -> String {
        let source = outlet.trimmingCharacters(in: .whitespaces)
        if source.isEmpty || titleIsOutlet(title, outlet: source) { return title }
        return "\(title) From \(source)."
    }

    /// A headline with its outlet first, "From <Outlet>: <title>", or the title alone when
    /// they are the same name.
    public static func fromLine(_ title: String, outlet: String) -> String {
        let source = outlet.trimmingCharacters(in: .whitespaces)
        if source.isEmpty || titleIsOutlet(title, outlet: source) { return title }
        return "From \(source): \(title)"
    }

    /// A headline as it should be said: without a trailing " - Outlet" (or " | ", " — ", " – "),
    /// without doubled punctuation, ending in exactly one ".", "?" or "!". The tail goes when it
    /// is the outlet, or when it's short (≤ 4 words) and the headline before it isn't (≥ 4 words) —
    /// so "Ukraine - Russia talks resume" stays whole. A mid-title ellipsis becomes a comma.
    public static func cleanTitle(_ title: String, outlet: String) -> String {
        let raw = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var t = raw
        let source = outlet.trimmingCharacters(in: .whitespaces)
        for sep in [" - ", " | ", " — ", " – "] {
            guard let r = t.range(of: sep, options: .backwards) else { continue }
            let head = t[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
            let tail = t[r.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !head.isEmpty else { continue }
            let isOutlet = !source.isEmpty && tail.caseInsensitiveCompare(source) == .orderedSame
            if isOutlet || (wordCount(tail) <= 4 && wordCount(head) >= 4) {
                t = head
                break
            }
        }
        let ns = t as NSString
        t = midEllipsis.stringByReplacingMatches(in: t, range: NSRange(location: 0, length: ns.length), withTemplate: ", ")
        t = t.replacingOccurrences(of: "…", with: ".")
        t = collapsedPunctuation(t).trimmingCharacters(in: .whitespaces)
        while let last = t.last, ",;:-–—".contains(last) {
            t.removeLast()
            t = t.trimmingCharacters(in: .whitespaces)
        }
        guard !t.isEmpty else { return raw }
        if let last = terminalCharacter(t), ".?!".contains(last) { return t }
        return t + "."
    }

    /// "..." or "…" with a word after it.
    private static let midEllipsis = try! NSRegularExpression(pattern: #"\s*(?:\.{2,}|…)\s*(?=\w)"#)

    // MARK: - Ordering

    /// Topics in the order the listener follows them; each topic's items newest first. Items
    /// whose topic isn't listed are left out. Then the briefing is kept from opening on a
    /// sensitive story: the first topic's first gentle story goes first, or, when that topic
    /// has only sensitive stories, the topic moves after the first one that has a gentle story.
    private static func orderedBlocks(_ input: BriefingInput) -> [Block] {
        var seen = Set<String>()
        let topics = input.topics.filter { seen.insert($0.id).inserted }
        var seenStories = Set<String>()
        let blocks: [Block] = topics.compactMap { topic in
            let mine = input.items.enumerated()
                .filter { $0.element.topicID == topic.id }
                .sorted { $0.element.published != $1.element.published ? $0.element.published > $1.element.published : $0.offset < $1.offset }
                .map(\.element)
                .filter { seenStories.insert($0.storyID).inserted }
            return mine.isEmpty ? nil : Block(topic: topic, items: mine)
        }
        return gentleOpening(blocks)
    }

    private static func gentleOpening(_ blocks: [Block]) -> [Block] {
        guard let gentle = blocks.firstIndex(where: { $0.items.contains { !isSensitive($0.title) } })
        else { return blocks }
        var out = blocks
        let lead = out.remove(at: gentle)
        out.insert(lead, at: 0)
        var items = lead.items
        if let first = items.firstIndex(where: { !isSensitive($0.title) }), first > 0 {
            items.insert(items.remove(at: first), at: 0)
        }
        out[0] = Block(topic: lead.topic, items: items)
        return out
    }

    /// Words that make a headline heavy enough not to open on, or to arrive unannounced.
    static let sensitiveWords = ["assault", "abuse", "rape", "suicide", "killed", "kills", "death", "dies", "died",
                                 "dead", "shooting", "shot", "murder", "war", "massacre", "overdose", "cancer"]
    private static let sensitivePattern = try! NSRegularExpression(
        pattern: "\\b(?:" + sensitiveWords.joined(separator: "|") + ")\\b", options: [.caseInsensitive])

    /// A headline with any of `sensitiveWords` as a whole word, ignoring case.
    public static func isSensitive(_ title: String) -> Bool {
        sensitivePattern.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil
    }

    static let heavierLead = "Next, a heavier one. "

    // MARK: - Script

    private static func assemble(_ choice: Choice, _ ctx: Context) -> [BriefingSegment] {
        let input = ctx.input, main = input.mainVoice
        let blocks = ctx.blocks.compactMap { block -> Block? in
            let kept = block.items.filter { choice.included.contains($0.storyID) }
            return kept.isEmpty ? nil : Block(topic: block.topic, items: kept)
        }
        var out: [BriefingSegment] = [.opening(text: opening(blocks.map(\.topic.name), input), voice: main)]
        var speaker = main
        for (b, block) in blocks.enumerated() {
            let voice = block.topic.voice, name = block.topic.name
            out.append(.chime(seconds: topicPause))
            if voice.slug == speaker.slug {
                out.append(.handoff(text: "\(b == 0 ? "First" : "Now"), \(name).", voice: voice, direction: .incoming))
            } else if voice.isOwnClone {
                out.append(.handoff(text: "Over to your own voice for \(name).", voice: speaker, direction: .outgoing))
                out.append(.handoff(text: "And now, in your own voice: \(name).", voice: voice, direction: .incoming))
            } else {
                out.append(.handoff(text: "Over to \(voice.name) for \(name).", voice: speaker, direction: .outgoing))
                let thanks = speaker.isOwnClone ? "Thanks." : "Thanks, \(speaker.name)."
                out.append(.handoff(text: "\(thanks) \(countWord(block.items.count)) new in \(name).", voice: voice, direction: .incoming))
            }
            speaker = voice

            var lastOutlet: String?
            var lastWasGentle = false
            for (i, item) in block.items.enumerated() {
                let outlet = item.outlet
                let summary = choice.summarized.contains(item.storyID)
                let sensitive = isSensitive(item.title)
                // A heavy story straight after a gentle one, in the same voice, is announced.
                let warn = sensitive && lastWasGentle
                if summary {
                    out.append(.story(storyID: item.storyID, mode: .summary(words: summaryWords), voice: voice,
                                      lead: warn ? heavierLead : ""))
                } else {
                    let named = titleIsOutlet(item.title, outlet: outlet)
                    let lead = named ? (warn ? heavierLead : "")
                        : warn ? "\(heavierLead)From \(outlet): "
                        : lastOutlet == nil ? "From \(outlet): " : (lastOutlet == outlet ? "" : "And from \(outlet): ")
                    out.append(.story(storyID: item.storyID, mode: .headline, voice: voice, lead: lead))
                }
                lastOutlet = outlet
                lastWasGentle = !sensitive
                // The next topic's chime (or the closing pause) follows the last story.
                if i < block.items.count - 1 {
                    out.append(.silence(seconds: summary ? summaryPause : headlinePause))
                }
            }
        }
        let omitted = ctx.available - choice.included.count
        let leftover = omitted + min(Int.max - omitted, max(0, input.leftoverCount))
        out.append(.silence(seconds: closingPause))
        out.append(.closing(text: closing(leftover: leftover, variant: input.variant, at: input.now, calendar: input.calendar),
                           voice: main))
        return out
    }

    private static func opening(_ topics: [String], _ input: BriefingInput) -> String {
        let list = joined(topics)
        if let last = input.lastBriefing, input.now.timeIntervalSince(last) > 24 * 3600 {
            return "Welcome back. Here's the latest on \(list)."
        }
        let greeting = greeting(at: input.now, calendar: input.calendar)
        if isOdd(input.variant) {
            let short = greeting.hasPrefix("Good ") ? String(greeting.dropFirst(5)).capitalized : greeting
            return "\(short). Here's what's new in \(list)."
        }
        let minutes = max(1, Int((Double(input.seconds) / 60).rounded()))
        return "\(greeting). \(countWord(minutes)) \(minutes == 1 ? "minute" : "minutes") on \(list)."
    }

    private static func closing(leftover n: Int, variant: Int, at date: Date, calendar: Calendar) -> String {
        if n > 0 { return "That's your briefing. \(countWord(n)) more \(n == 1 ? "is" : "are") waiting in News." }
        return isOdd(variant) ? "That's all for now. See you next time." : "That's the briefing. \(signOff(at: date, calendar: calendar))"
    }

    /// "Have a good morning." before noon, "…afternoon." before 5 pm, "…evening." before 10 pm, else "Sleep well."
    static func signOff(at date: Date, calendar: Calendar) -> String {
        switch calendar.component(.hour, from: date) {
        case ..<12: "Have a good morning."
        case ..<17: "Have a good afternoon."
        case ..<22: "Have a good evening."
        default: "Sleep well."
        }
    }

    // MARK: - Timing

    private static func estimate(_ segments: [BriefingSegment], _ ctx: Context) -> Double {
        segments.reduce(0) { total, segment in
            switch segment {
            case let .silence(seconds), let .chime(seconds):
                return total + seconds
            case let .opening(text, voice), let .closing(text, voice), let .handoff(text, voice, _):
                return total + speakingTime(wordCount(text), voice, ctx.input)
            case let .story(id, mode, voice, lead):
                guard let entry = ctx.titles[id] else { return total }
                switch mode {
                case .headline:
                    return total + speakingTime(wordCount(lead + entry.title), voice, ctx.input)
                case let .summary(words):
                    let titleLine = wordCount(lead + titleLine(entry.title, outlet: entry.outlet))
                    return total + speakingTime(titleLine + words, voice, ctx.input) + summaryGap
                }
            }
        }
    }

    /// A summary's own time: its title line, the gap and the summary, in its topic's voice.
    private static func summaryCost(_ item: BriefingInput.Item, _ ctx: Context) -> Double {
        guard let entry = ctx.titles[item.storyID],
              let voice = ctx.blocks.first(where: { $0.topic.id == item.topicID })?.topic.voice else { return 0 }
        return speakingTime(wordCount(titleLine(entry.title, outlet: entry.outlet)) + summaryWords, voice, ctx.input) + summaryGap
    }

    private static func speakingTime(_ words: Int, _ voice: BriefingVoice, _ input: BriefingInput) -> Double {
        let wpm = input.wordsPerMinute[voice.slug].flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? defaultWordsPerMinute
        return Double(words) / wpm * 60
    }

    // MARK: - Words

    private static func wordCount(_ s: some StringProtocol) -> Int {
        s.split(whereSeparator: \.isWhitespace).count
    }

    private static let countWords = ["One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine", "Ten"]

    /// "One" through "Ten", then digits.
    static func countWord(_ n: Int) -> String {
        (1...10).contains(n) ? countWords[n - 1] : String(n)
    }

    /// "A", "A and B", "A, B and C".
    private static func joined(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    private static func isOdd(_ n: Int) -> Bool { n % 2 != 0 }

    /// Runs like "!!", "?.", ".." or ",," collapse to their first mark.
    private static func collapsedPunctuation(_ s: String) -> String {
        var out = ""
        for ch in s {
            if let prev = out.last, ".?!,;:".contains(prev), ".?!,;:".contains(ch) { continue }
            out.append(ch)
        }
        return out
    }

    /// The last character that isn't a closing quote or bracket.
    private static func terminalCharacter(_ s: String) -> Character? {
        s.last { !"\"'”’)]".contains($0) }
    }
}
