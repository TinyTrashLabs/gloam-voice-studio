import NewsKit
import SwiftUI

struct AddSiteView: View {
    let news: NewsCoordinator
    @State var text: String
    @State private var request: Task<Void, Never>?
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss

    private var url: URL? {
        switch NewsQuery.classify(text) {
        case .site(let url), .page(let url): return url
        default: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a site").font(.title.bold())
            Text("Enter a blog, newsletter, website or feed address.")
            TextField("Site or feed address", text: $text)
                .textFieldStyle(.roundedBorder).disabled(request != nil)
                .accessibilityIdentifier("news-site-address")
            if let message { Text(message).foregroundStyle(.secondary) }
            HStack {
                if request != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { request?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button("Follow site") { follow() }
                    .keyboardShortcut(.defaultAction).disabled(url == nil || request != nil)
                    .accessibilityIdentifier("news-confirm-add-site")
            }
        }
        .padding(24).frame(width: 440)
        .onDisappear { request?.cancel() }
    }

    private func follow() {
        guard let url, request == nil else { return }
        message = nil
        request = Task {
            defer { request = nil }
            do {
                let source = try await news.store.addSite(url)
                guard !Task.isCancelled else { return }
                news.show(.site(source.id))
                dismiss()
            } catch {
                if !Task.isCancelled { message = "Couldn’t add this site. Check the address or try its RSS feed." }
            }
        }
    }
}
