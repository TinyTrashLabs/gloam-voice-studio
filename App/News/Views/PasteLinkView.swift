import NewsKit
import SwiftUI

struct PasteLinkView: View {
    let news: NewsCoordinator
    @State var text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Paste a link").font(.title.bold())
            TextField("Article address", text: $text).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("news-link-address")
            switch news.linkDecision(text) {
            case .pasteStory(let url, _):
                Text("Save this article from \(url.host ?? "the publisher") under Your links.")
                Button("Save link") { news.saveLink(text) }
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier("news-save-link")
            case .openPlayerOnly(let url):
                Text("This publisher offers listening on its own website.")
                BrowserButton(title: "Open publisher", url: url, id: "news-open-publisher")
            case .addSite(let url):
                Button("Add this site…") { news.sheet = .add(url.absoluteString) }
                    .accessibilityIdentifier("news-link-add-site")
            case .reject:
                Text("Enter an HTTP or HTTPS article address.").foregroundStyle(.secondary)
            }
            if let error = news.store.storageError { Text(error) }
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(24).frame(width: 440)
    }
}
