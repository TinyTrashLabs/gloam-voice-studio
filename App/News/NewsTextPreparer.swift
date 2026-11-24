import Foundation
import NewsKit
import StudioKit

struct NewsTextPreparer {
    struct Prepared {
        enum Audio {
            case speech(String, voice: String)
            case silence(Double)
            case chime(Double)
        }
        let audio: Audio
        var story: NewsStory?
        var outlet: String?
        var label: String?
        var language: String?
    }

    let read: (URL) async throws -> Article
    let summarize: (String, Int) async throws -> String

    @MainActor
    func prepare(_ request: NewsJob.Request, news: NewsCoordinator) async throws -> [Prepared] {
        switch request {
        case let .story(id, length, voice, language):
            guard let story = news.story(id), news.content(for: story) != .publisherOnly else {
                throw NewsMakingError("This story is no longer available for News audio.")
            }
            var result = try await item(story, voice: voice, lead: "", length: length, words: nil, news: news)
            result.language = language
            return [result]
        case let .briefing(_, plan):
            var output: [Prepared] = []
            for segment in plan.segments {
                try Task.checkCancellation()
                switch segment {
                case let .opening(text, voice), let .closing(text, voice), let .handoff(text, voice, _):
                    output.append(.init(audio: .speech(text, voice: voice.slug)))
                case let .silence(seconds):
                    output.append(.init(audio: .silence(seconds)))
                case let .chime(seconds):
                    output.append(.init(audio: .chime(seconds)))
                case let .story(id, mode, voice, lead):
                    guard let story = news.story(id), news.content(for: story) != .publisherOnly else {
                        throw NewsMakingError("A story in this briefing is no longer available. Make a new briefing.")
                    }
                    let words: Int?
                    if case .summary(let count) = mode { words = count } else { words = nil }
                    output.append(try await item(story, voice: voice.slug, lead: lead,
                                                 length: nil, words: words, news: news))
                }
            }
            return output
        }
    }

    @MainActor
    private func item(_ story: NewsStory, voice: String, lead: String,
                      length: NewsJob.StoryLength?, words: Int?, news: NewsCoordinator) async throws -> Prepared {
        let outlet = news.outlet(for: story)
        let source = news.source(story.sourceID)
        let title = BriefingPlanner.cleanTitle(story.title, outlet: outlet)
        let headline = length == nil && words == nil
            ? lead + title
            : lead + BriefingPlanner.titleLine(title, outlet: outlet)
        var fullText: String?
        let permittedSummary = source?.summaries == true || story.sourceID == NewsSource.linksSourceID
        if (length == .whole || words != nil || (length != nil && permittedSummary)),
           let feed = story.fullText, (length == .whole ? source?.fullText == true : permittedSummary),
           feed.split(whereSeparator: \.isWhitespace).count >= 120 {
            fullText = feed
        }
        if fullText == nil, let url = NewsCoordinator.browserURL(story.link),
           !NewsSource.isNPR(url),
           (length == .whole || ((words != nil || length != nil) && permittedSummary
               && (length != nil || source?.addedByUser == true))) {
            do {
                let article = try await read(url)
                if !article.looksTruncated, article.url.map({ !NewsSource.isNPR($0) }) != false {
                    fullText = article.text
                }
            } catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation() }
        }

        var body = ""
        var label: String?
        if length == .whole, let fullText {
            body = fullText
            label = "Whole story"
        } else if permittedSummary, let fullText,
                  let target = words ?? length.flatMap(Self.summaryWords) {
            do {
                let result = try await summarize(String(fullText.prefix(24_000)), target)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !result.isEmpty {
                    body = "AI summary. " + result
                    label = "AI summary"
                }
            } catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation() }
        }
        if label == nil, (length != nil || words != nil), !story.excerpt.isEmpty {
            body = "Preview. " + String(story.excerpt.prefix(700))
            label = "Preview"
        }
        return .init(audio: .speech([headline, body].filter { !$0.isEmpty }.joined(separator: "\n"),
                                    voice: voice), story: story, outlet: outlet, label: label ?? "Headline")
    }

    private static func summaryWords(_ length: NewsJob.StoryLength) -> Int? {
        switch length {
        case .whole: nil
        case .oneMinute: 140
        case .twoMinutes: 280
        case .fiveMinutes: 700
        }
    }
}
