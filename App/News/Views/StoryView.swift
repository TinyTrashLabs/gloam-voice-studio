import NewsKit
import SwiftUI

struct StoryView: View {
    let news: NewsCoordinator
    let story: NewsStory
    @State private var length: NewsJob.StoryLength = .whole
    @State private var voiceChoice: String?
    @State private var language = "auto"

    var body: some View {
        let site = news.source(story.sourceID)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 22) {
                NewsArtwork(story: story, news: news, width: 164, height: 142)
                VStack(alignment: .leading, spacing: 8) {
                    Text(news.outlet(for: story))
                        .font(.system(.callout, design: .monospaced, weight: .medium))
                        .foregroundStyle(Brand.accent)
                    Text(story.title)
                        .font(.system(.largeTitle, design: .serif, weight: .semibold))
                        .textSelection(.enabled).accessibilityAddTraits(.isHeader)
                    if let date = story.published {
                        Text(date, format: .dateTime.year().month().day()).foregroundStyle(.secondary)
                    }
                }
            }
            if !story.also.isEmpty {
                Text("Also reported by " + story.also.compactMap { news.source($0)?.title }.joined(separator: ", "))
                    .font(.callout)
            }
            Divider()
            switch news.content(for: story) {
            case .publisherOnly:
                Text("Listen on the publisher’s website.")
            case .feedText(let full):
                Text("From the feed").font(.headline)
                Text(full).textSelection(.enabled)
            case .preview(let excerpt):
                Text("Preview").font(.headline)
                Text(excerpt).textSelection(.enabled)
            case .savedLink:
                Text("Saved link").font(.headline)
                Text("Open the original to read this article.").foregroundStyle(.secondary)
            case .headline:
                Text("Headlines only").font(.headline)
                Text("Open the original to read this article.").foregroundStyle(.secondary)
            }
            if news.content(for: story) == .publisherOnly {
                BrowserButton(title: "Open publisher player", url: story.link ?? site?.site, id: "news-publisher-player")
            } else {
                BrowserButton(title: "Open original", url: story.link, id: "news-open-original")
                HStack {
                    Picker("Length", selection: $length) {
                        Text("Whole story").tag(NewsJob.StoryLength.whole)
                        if news.summariesAvailable, site?.summaries == true || story.sourceID == NewsSource.linksSourceID {
                            Text("1 minute · AI summary").tag(NewsJob.StoryLength.oneMinute)
                            Text("2 minutes · AI summary").tag(NewsJob.StoryLength.twoMinutes)
                            Text("5 minutes · AI summary").tag(NewsJob.StoryLength.fiveMinutes)
                        }
                    }
                    .fixedSize().accessibilityIdentifier("news-story-length")
                    Picker("Voice", selection: $voiceChoice) {
                        Text(news.mainVoice?.name ?? "Default").tag(nil as String?)
                        ForEach(news.voiceChoices, id: \.slug) { voice in Text(voice.name).tag(Optional(voice.slug)) }
                    }
                    .fixedSize().accessibilityIdentifier("news-story-voice")
                    Button("Make episode") {
                        guard let voice = voiceChoice ?? news.mainVoice?.slug else {
                            news.actionError = "Install a compatible voice and speech model to make an episode."
                            return
                        }
                        news.makeStory(story, length: length, voice: voice, language: language)
                    }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("news-make-story")
                }
                .onAppear {
                    let saved = news.store.snapshot.states[story.id]
                    language = saved?.language ?? "auto"
                    if news.voiceChoices.contains(where: { $0.slug == saved?.voice }) { voiceChoice = saved?.voice }
                    if news.summariesAvailable, site?.summaries == true || story.sourceID == NewsSource.linksSourceID {
                        length = saved?.storyLength ?? .whole
                    }
                }
                Picker("Language", selection: $language) {
                    ForEach(["auto", "english", "chinese", "japanese", "korean", "german",
                             "french", "russian", "portuguese", "spanish", "italian"], id: \.self) {
                        Text($0.capitalized).tag($0)
                    }
                }
                .fixedSize().accessibilityIdentifier("news-story-language")
            }
            if story.sourceID == NewsSource.linksSourceID, let url = NewsCoordinator.browserURL(story.link) {
                Button("Follow this site…") { news.sheet = .add(url.absoluteString) }
                    .accessibilityIdentifier("news-follow-site")
            }
            if let terms = site?.terms { Text(terms).font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("news-story-detail")
    }
}
