import NewsKit
import SwiftUI

struct StoryView: View {
    let news: NewsCoordinator
    let story: NewsStory

    var body: some View {
        let site = news.source(story.sourceID)
        VStack(alignment: .leading, spacing: 16) {
            Text(story.title).font(.largeTitle.bold()).textSelection(.enabled)
            Text(news.outlet(for: story)).font(.headline)
            if let date = story.published { Text(date, format: .dateTime.year().month().day()).foregroundStyle(.secondary) }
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
            BrowserButton(title: "Open original", url: story.link, id: "news-open-original")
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
