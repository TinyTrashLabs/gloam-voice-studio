import NewsKit
import SwiftUI

struct NewsHomeView: View {
    @Bindable var news: NewsCoordinator
    @State private var minutes = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Text("News").font(.newsMasthead).accessibilityAddTraits(.isHeader)
                Text("BETA").font(.caption.weight(.semibold)).foregroundStyle(Brand.accent)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .overlay(Capsule().strokeBorder(Brand.accent.opacity(0.6)))
                    .accessibilityLabel("Beta")
                Spacer()
                Button {
                    news.sheet = .paste("")
                } label: {
                    Label("Paste a link…", systemImage: "link")
                }
                .accessibilityIdentifier("news-paste-link")
            }
            briefing
            if news.maker?.jobs.contains(where: { job in
                switch job.state {
                case .queued, .fetching, .summarizing, .rendering: true
                default: false
                }
            }) == true {
                Button("Making episodes") { news.show(.making) }
            }
            if let episode = news.heard?.episodes.first {
                Button { news.playEpisode(episode) } label: {
                    Label(episode.title, systemImage: "play.circle.fill")
                }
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
                Text("Latest").font(.newsHeadline).accessibilityAddTraits(.isHeader)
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

    private var briefing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Your briefing")
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text("\(news.newCount) new stories")
                .font(.headline).foregroundStyle(Brand.accent)
            if !news.summariesAvailable {
                Text("Headlines only. Summaries need a local chat model.")
                    .font(.callout).foregroundStyle(Brand.fgDim)
            }
            if news.mainVoice == nil {
                NewsNeedsModel()
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { briefingLength; makeBriefing; briefingVoices }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack { briefingLength; makeBriefing }
                        briefingVoices
                    }
                }
            }
        }
        .padding(.vertical, 24)
        .padding(.leading, 24)
        .padding(.trailing, 28)
        .frame(maxWidth: .infinity, minHeight: 204, alignment: .leading)
        .background(alignment: .trailing) {
            GeometryReader { geometry in
                let width = min(geometry.size.width, max(280, geometry.size.width * 0.60))
                Image("BriefingCover").resizable().scaledToFill()
                    .frame(width: width, height: geometry.size.height).clipped()
                    .mask {
                        LinearGradient(stops: [.init(color: .clear, location: 0),
                                               .init(color: .black.opacity(0.16), location: 0.27),
                                               .init(color: .black, location: 0.84)],
                                       startPoint: .leading, endPoint: .trailing)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .accessibilityHidden(true)
        }
        .background(Brand.ink2)
        .clipShape(.rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(Brand.fg.opacity(0.12))
                .allowsHitTesting(false)
        }
    }

    private var briefingLength: some View {
        Picker("Length", selection: $minutes) {
            ForEach([2, 5, 10], id: \.self) { value in Text("\(value) minutes").tag(value) }
        }
        .labelsHidden()
        .fixedSize().accessibilityIdentifier("news-briefing-length")
    }

    private var makeBriefing: some View {
        Button("Make briefing") { news.makeBriefing(seconds: minutes * 60) }
            .buttonStyle(.borderedProminent).accessibilityIdentifier("news-make-briefing")
    }

    private var briefingVoices: some View {
        Button {
            news.show(.voices)
        } label: {
            Label(news.mainVoice?.name ?? "Choose voices", systemImage: "waveform")
        }
        .accessibilityIdentifier("news-briefing-voices")
    }
}

/// Shown while no installed engine can speak any voice. The preset voices are in every library, so
/// one download is all that's missing.
struct NewsNeedsModel: View {
    @AppStorage("settingsTab") private var settingsTab = SettingsTab.backends.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("News needs a speech model to read to you. Kokoro is a small download and comes with voices.")
                .font(.callout).foregroundStyle(Brand.fgDim)
                .fixedSize(horizontal: false, vertical: true)
            SettingsLink { Text("Get a Speech Model…") }
                .buttonStyle(.borderedProminent)
                .simultaneousGesture(TapGesture().onEnded { settingsTab = SettingsTab.backends.rawValue })
                .accessibilityIdentifier("news-get-model")
        }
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
                    HStack(spacing: 16) {
                        NewsArtwork(story: story, news: news, width: 110, height: 78)
                        VStack(alignment: .leading, spacing: 4) {
                            let topic = news.store.snapshot.topics.first { $0.sourceIDs.contains(story.sourceID) }
                            let age = Self.ages.localizedString(for: story.published ?? story.fetched, relativeTo: news.now)
                            Text([news.outlet(for: story), age, topic?.name].compactMap { $0 }.joined(separator: " · "))
                                .font(.system(.caption, design: .monospaced, weight: .medium))
                                .foregroundStyle(Brand.fgDim)
                                .lineLimit(1)
                            Text(story.title).font(.newsHeadline).lineLimit(2)
                            if !story.excerpt.isEmpty {
                                Text(story.excerpt).font(.callout).foregroundStyle(Brand.fgDim).lineLimit(2)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                            .foregroundStyle(Brand.fgDim).accessibilityHidden(true)
                    }
                    .padding(.vertical, 12)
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
