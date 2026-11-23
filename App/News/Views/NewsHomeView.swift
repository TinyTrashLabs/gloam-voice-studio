import NewsKit
import SwiftUI

struct NewsHomeView: View {
    @Bindable var news: NewsCoordinator
    @Environment(AppModel.self) private var model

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
                if news.fixture != nil || model.downloads.state(for: model.chatLLM) != .ready {
                    Text("Headlines only. Summaries need a local chat model.").foregroundStyle(.secondary)
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Brand.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            if news.fixture == .making {
                Button("Making · Space briefing") { news.show(.making) }
            }
            if !news.heardEpisodes.isEmpty {
                Button("Ready to play · Space briefing") { news.show(.heard) }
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
                Divider()
            }
        }
    }
}
