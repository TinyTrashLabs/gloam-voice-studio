import SwiftUI

struct TopicPickerView: View {
    let news: NewsCoordinator
    @State private var picked: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(news.followedTopics.isEmpty ? "News" : "Topics & sites")
                .font(.newsMasthead).accessibilityAddTraits(.isHeader)
            Text("Pick what you want to hear. Each topic brings in new stories from the sites on its card.")
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 265), spacing: 12, alignment: .topLeading)], spacing: 12) {
                ForEach(news.store.snapshot.topics) { topic in
                    Toggle(isOn: Binding(get: { picked.contains(topic.id) }, set: {
                        if $0 { picked.insert(topic.id) } else { picked.remove(topic.id) }
                    })) {
                        HStack(spacing: 10) {
                            NewsArtwork(cover: "TopicCover/" + topic.id, outlet: topic.name, width: 52, height: 52)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(topic.name).font(.newsHeadline)
                                Text(topic.sourceIDs.compactMap { news.source($0)?.title }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(Brand.fgDim).lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.checkbox)
                    .padding(12)
                    .background(Brand.ink2.opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(picked.contains(topic.id) ? Brand.accent.opacity(0.48) : Brand.fg.opacity(0.12))
                            .allowsHitTesting(false)
                    }
                    .accessibilityIdentifier("news-topic-" + topic.id)
                }
            }
            HStack {
                Button("Add a blog, newsletter or site…") { news.sheet = .add("") }
                    .accessibilityIdentifier("news-topic-add-site")
                Button("Paste a link…") { news.sheet = .paste("") }.accessibilityIdentifier("news-paste-link")
            }
            Text("Stories come straight from each site. No account needed.")
                .font(.callout).foregroundStyle(.secondary)
            Button(news.followedTopics.isEmpty ? "Start" : "Save topics") {
                for topic in news.store.snapshot.topics {
                    news.setFollowed(picked.contains(topic.id), topicID: topic.id)
                }
                news.show(.home)
                if news.store.needsRefresh() { Task { await news.store.refreshAll() } }
            }
            .disabled(picked.isEmpty && news.followedTopics.isEmpty)
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("news-start")
        }
        .onAppear {
            picked = Set(news.followedTopics.map(\.id))
            if picked.isEmpty { picked = Set(news.store.snapshot.topics.prefix(3).map(\.id)) }
        }
    }
}
