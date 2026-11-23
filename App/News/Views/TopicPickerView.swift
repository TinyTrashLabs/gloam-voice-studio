import SwiftUI

struct TopicPickerView: View {
    let news: NewsCoordinator
    @State private var picked: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(news.followedTopics.isEmpty ? "News" : "Topics & sites").font(.largeTitle.bold())
            Text("Pick what you want to hear. Each topic brings in new stories from the sites on its card.")
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 215), alignment: .topLeading)], spacing: 10) {
                ForEach(news.store.snapshot.topics) { topic in
                    Toggle(isOn: Binding(get: { picked.contains(topic.id) }, set: {
                        if $0 { picked.insert(topic.id) } else { picked.remove(topic.id) }
                    })) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(topic.name).font(.headline)
                            Text(topic.sourceIDs.compactMap { news.source($0)?.title }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.checkbox)
                    .padding(12)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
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
