import NewsKit
import SwiftUI

struct NewsHomeView: View {
    @Bindable var news: NewsCoordinator
    @State private var minutes = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("News").font(.largeTitle.bold())
                Spacer()
                Button("Paste a link…") { news.sheet = .paste("") }.accessibilityIdentifier("news-paste-link")
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("Your briefing", systemImage: "waveform").font(.headline)
                Text("\(news.newCount) new stories").font(.title2.bold())
                if !news.summariesAvailable {
                    Text("Headlines only. Summaries need a local chat model.").foregroundStyle(.secondary)
                }
                HStack {
                    Picker("Minutes", selection: $minutes) {
                        ForEach([2, 5, 10], id: \.self) { value in Text("\(value) minutes").tag(value) }
                    }
                    .fixedSize().accessibilityIdentifier("news-briefing-length")
                    Button("Make briefing") { news.makeBriefing(seconds: minutes * 60) }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("news-make-briefing")
                    Button(news.mainVoice?.name ?? "Choose voices") { news.show(.voices) }
                        .accessibilityIdentifier("news-briefing-voices")
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Brand.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            if news.maker?.jobs.contains(where: { job in
                switch job.state {
                case .queued, .fetching, .summarizing, .rendering: true
                default: false
                }
            }) == true {
                Button("Making episodes") { news.show(.making) }
            }
            if let episode = news.heard?.episodes.first {
                Button("Ready to play · " + episode.title) { news.playEpisode(episode) }
            }
            if news.sidebarSites.contains(where: { $0.lastError == NewsStore.offlineMessage }) {
                Label(NewsStore.offlineMessage, systemImage: "wifi.slash")
                    .accessibilityIdentifier("news-offline")
            }
            ForEach(news.sidebarSites.filter { $0.failures > 0 && $0.lastError != NewsStore.offlineMessage }) { site in
                HStack {
                    Button(site.title) { news.show(.site(site.id)) }
                    Text(site.lastError ?? "Couldn’t refresh.").foregroundStyle(.secondary)
                    Button("Retry") { Task { await news.store.refresh(sourceID: site.id) } }
                        .accessibilityIdentifier("news-retry-" + site.id)
                }
            }
            HStack {
                Text("Latest").font(.title.bold())
                Spacer()
                Picker("Topic", selection: $news.topicFilter) {
                    Text("All topics").tag(nil as String?)
                    ForEach(news.followedTopics) { topic in Text(topic.name).tag(Optional(topic.id)) }
                }
                .fixedSize().accessibilityIdentifier("news-topic-filter")
            }
            if news.latest.isEmpty {
                Text(news.store.refreshingSourceIDs.isEmpty ? "No stories yet. Refresh to check again." : "Getting the latest stories…")
                    .foregroundStyle(.secondary)
            }
            StoryList(news: news, stories: news.latest)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("news-home")
    }
}

struct StoryList: View {
    let news: NewsCoordinator
    let stories: [NewsStory]
    private static let ages = RelativeDateTimeFormatter()

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(stories) { story in
                Button {
                    news.show(.story(story.id))
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: story.sourceID == NewsSource.linksSourceID ? "link" : "newspaper")
                            .foregroundStyle(Brand.accent).frame(width: 32)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(story.title).font(.headline).lineLimit(2)
                            let topic = news.store.snapshot.topics.first { $0.sourceIDs.contains(story.sourceID) }
                            let age = Self.ages.localizedString(for: story.published ?? story.fetched, relativeTo: news.now)
                            Text([news.outlet(for: story), age, topic?.name].compactMap { $0 }.joined(separator: " · "))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("news-story-" + story.id)
                .accessibilityAction(named: Text("Mark as read")) {
                    news.store.updateStoryState(id: story.id) { $0.heard = true; $0.heardAt = news.now }
                }
                .accessibilityAction(named: Text("Read story details")) { news.show(.story(story.id)) }
                Divider()
            }
        }
    }
}
