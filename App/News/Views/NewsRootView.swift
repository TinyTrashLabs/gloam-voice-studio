import NewsKit
import SwiftUI

struct NewsRootView: View {
    @Bindable var news: NewsCoordinator
    let compact: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if news.canGoBack {
                    Button { news.goBack() } label: { Label("Back", systemImage: "chevron.left") }
                        .accessibilityIdentifier("news-back")
                }
                if compact {
                    Menu("Browse News") {
                        Button("Home") { news.show(.home) }
                        Button("Making") { news.show(.making) }
                        Button("Heard") { news.show(.heard) }
                        Divider()
                        ForEach(news.sidebarSites) { site in Button(site.title) { news.show(.site(site.id)) } }
                        if !news.links.isEmpty { Button("Your links") { news.show(.links) } }
                        Button("Add a site…") { news.sheet = .add("") }
                    }
                    .fixedSize()
                    .accessibilityIdentifier("news-browse")
                }
                Spacer()
                Button { Task { await news.store.refreshAll() } } label: {
                    Label(news.store.refreshingSourceIDs.isEmpty ? "Refresh" : "Refreshing…", systemImage: "arrow.clockwise")
                }
                .disabled(news.sidebarSites.isEmpty || !news.store.refreshingSourceIDs.isEmpty)
                .accessibilityIdentifier("news-refresh")
                Button { news.show(.search) } label: { Label("Search", systemImage: "magnifyingglass") }
                    .accessibilityIdentifier("news-search")
                Button { news.show(.more) } label: { Label("More", systemImage: "ellipsis.circle") }
                    .accessibilityIdentifier("news-more")
            }
            .buttonStyle(.borderless)
            .padding()
            Divider()
            if let error = news.store.storageError { Text(error).foregroundStyle(.orange).padding(.top, 8) }
            ScrollView {
                destination
                    .frame(maxWidth: 900, alignment: .leading)
                    .padding(24)
                    .frame(maxWidth: .infinity)
            }
            .id(news.route)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $news.sheet) { sheet in
            switch sheet {
            case .add(let text): AddSiteView(news: news, text: text)
            case .paste(let text): PasteLinkView(news: news, text: text)
            }
        }
        .transformEnvironment(\.openURL) { action in
            if news.fixture != nil { action = OpenURLAction { _ in .discarded } }
        }
    }

    @ViewBuilder private var destination: some View {
        switch news.route {
        case .home: NewsHomeView(news: news)
        case .topics: TopicPickerView(news: news)
        case .site(let id):
            if let site = news.source(id) { SiteView(news: news, site: site) }
        case .story(let id):
            if let story = news.story(id) { StoryView(news: news, story: story) }
        case .links:
            VStack(alignment: .leading, spacing: 16) {
                Text("Your links").font(.largeTitle.bold())
                Button("Paste a link…") { news.sheet = .paste("") }.accessibilityIdentifier("news-paste-link")
                StoryList(news: news, stories: news.links)
            }
        case .more:
            VStack(alignment: .leading, spacing: 16) {
                Text("More").font(.largeTitle.bold())
                Button("Topics & sites") { news.show(.topics) }.accessibilityIdentifier("news-topics")
                Button("Add a site…") { news.sheet = .add("") }.accessibilityIdentifier("news-more-add-site")
                Button("Paste a link…") { news.sheet = .paste("") }.accessibilityIdentifier("news-paste-link")
            }
        case .search: search
        case .making:
            VStack(alignment: .leading, spacing: 12) {
                Text("Making").font(.largeTitle.bold())
                if news.fixture == .making {
                    Label("Space briefing · Queued", systemImage: "clock")
                } else { Text("No episodes in the queue.").foregroundStyle(.secondary) }
            }
            .accessibilityIdentifier("news-making")
        case .heard:
            VStack(alignment: .leading, spacing: 12) {
                Text("Heard").font(.largeTitle.bold())
                if news.heardEpisodes.isEmpty { Text("No finished episodes yet.").foregroundStyle(.secondary) }
                ForEach(news.heardEpisodes, id: \.id) { episode in
                    Label(episode.title, systemImage: "headphones")
                    if let outlet = episode.outlet { Text(outlet).foregroundStyle(.secondary) }
                }
            }
            .accessibilityIdentifier("news-heard")
        }
    }

    private var search: some View {
        let results = news.results
        return VStack(alignment: .leading, spacing: 12) {
            Text("Search News").font(.largeTitle.bold())
            TextField("Search stories, sites and Heard", text: $news.query)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("news-search-field")
            Picker("Search scope", selection: $news.scope) {
                ForEach(NewsSearch.Scope.allCases, id: \.self) { scope in Text(scope.rawValue.capitalized).tag(scope) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("news-search-scope")
            if let link = results.link {
                Button("Paste a link…") { news.sheet = .paste(link.absoluteString) }
                    .accessibilityIdentifier("news-search-paste")
                Button("Add site…") { news.sheet = .add(link.absoluteString) }
                    .accessibilityIdentifier("news-search-add-site")
            } else if let lookup = results.lookup {
                Button("Look up " + lookup) { news.sheet = .add(lookup) }
                    .accessibilityIdentifier("news-search-lookup")
            }
            if !results.stories.isEmpty {
                Text("Stories").font(.headline)
                StoryList(news: news, stories: results.stories)
                if results.moreStories { Button("All matching stories") { news.scope = .stories } }
            }
            if !results.sites.isEmpty {
                Text("Sites").font(.headline)
                ForEach(results.sites) { hit in
                    ForEach(hit.sections, id: \.self) { id in
                        if let site = news.source(id) {
                            Button {
                                news.show(.site(id))
                            } label: {
                                let topic = news.store.snapshot.topics.first { $0.id == site.topicID }?.name
                                Text([site.title, topic, site.site.host].compactMap { $0 }.joined(separator: " · "))
                            }
                            .accessibilityIdentifier("news-search-site-" + id)
                        }
                    }
                }
                if results.moreSites { Button("All matching sites") { news.scope = .sites } }
            }
            ForEach(results.episodes) { hit in
                if let episode = news.heardEpisodes.first(where: { $0.id == hit.id }) {
                    Button(episode.title) { news.show(.heard) }.accessibilityIdentifier("news-search-heard")
                }
            }
            if !news.query.isEmpty && results.isEmpty { Text("No matches.").foregroundStyle(.secondary) }
        }
    }
}
