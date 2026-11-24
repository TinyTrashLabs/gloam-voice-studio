import NewsKit
import SwiftUI

struct SiteView: View {
    let news: NewsCoordinator
    let site: NewsSource
    @State private var confirmRemove = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 18) {
                NewsArtwork(logo: site.logoURL, cover: site.topicID.map { "TopicCover/" + $0 },
                            outlet: site.title, width: 92, height: 92, remote: news.fixture == nil)
                VStack(alignment: .leading, spacing: 5) {
                    Text(site.title).font(.newsMasthead).accessibilityAddTraits(.isHeader)
                    if let host = site.site.host { Text(host).foregroundStyle(.secondary) }
                }
            }
            if let summary = site.summary { Text(summary) }
            if site.playerOnly { Text("Listen on the publisher’s website.").font(.callout) }
            if let terms = site.terms { Text(terms).font(.caption).foregroundStyle(.secondary) }
            if let error = site.lastError { Label(error, systemImage: "exclamationmark.circle") }
            HStack {
                if news.sidebarSites.contains(where: { $0.id == site.id }) {
                    Button(site.failures > 0 ? "Retry" : "Refresh") {
                        Task { await news.store.refresh(sourceID: site.id) }
                    }
                    .disabled(news.store.refreshingSourceIDs.contains(site.id))
                    .accessibilityIdentifier("news-site-refresh")
                    Button("Remove site…", role: .destructive) { confirmRemove = true }
                        .accessibilityIdentifier("news-remove-site")
                } else {
                    Button("Follow this site…") { news.sheet = .add(site.feed.absoluteString) }
                        .accessibilityIdentifier("news-follow-site")
                }
                BrowserButton(title: "Visit website", url: site.site, id: "news-open-site")
            }
            Text("Latest").font(.newsHeadline).accessibilityAddTraits(.isHeader)
            let stories = news.stories(for: site.id)
            if stories.isEmpty { Text("No saved stories from this site.").foregroundStyle(.secondary) }
            StoryList(news: news, stories: stories)
        }
        .confirmationDialog("Remove \(site.title) and its saved stories?", isPresented: $confirmRemove) {
            Button("Remove site", role: .destructive) { news.store.removeSource(site.id) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct BrowserButton: View {
    @Environment(\.openURL) private var openURL
    let title: String
    let url: URL?
    let id: String
    var body: some View {
        if let url = NewsCoordinator.browserURL(url) {
            Button { openURL(url) } label: { Label(title, systemImage: "arrow.up.right.square") }
                .accessibilityIdentifier(id)
        }
    }
}
