import SwiftUI

struct NewsSidebarView: View {
    let news: NewsCoordinator

    var body: some View {
        List(selection: Binding<NewsRoute?>(get: { news.route }, set: { if let route = $0 { news.show(route) } })) {
            Section("News") {
                row("Home", "house", .home, "home")
                row("Making", "waveform", .making, "making")
                row("Heard", "headphones", .heard, "heard")
            }
            Section("Sites") {
                ForEach(news.sidebarSites) { site in
                    row(site.title, site.failures > 0 ? "exclamationmark.circle" : "globe", .site(site.id), site.id)
                }
                if !news.links.isEmpty { row("Your links", "link", .links, "links") }
                Button { news.sheet = .add("") } label: { Label("Add a site", systemImage: "plus") }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("news-add-site")
            }
        }
        .listStyle(.sidebar)
        .accessibilityIdentifier("news-sidebar")
    }

    private func row(_ title: String, _ symbol: String, _ route: NewsRoute, _ id: String) -> some View {
        Label(title, systemImage: symbol).tag(route)
            .accessibilityIdentifier("news-sidebar-" + id)
    }
}
