import ImageIO
import NewsKit
import SwiftUI

extension Font {
    static let newsMasthead = Font.system(.largeTitle, design: .serif, weight: .medium).italic()
    static let newsHeadline = Font.system(.title3, design: .serif, weight: .semibold)
}

/// News shares the iPhone cover assets. Publisher photographs and logos are
/// fetched separately and never delay showing a bundled cover.
struct NewsArtwork: View {
    var photo: URL?
    var logo: URL?
    var cover: String?
    let outlet: String
    let width: CGFloat
    let height: CGFloat
    var remote: Bool = true
    @State private var loaded: LoadedArtwork?

    private struct LoadedArtwork {
        let key: Request
        let image: CGImage
        let isLogo: Bool
    }

    private struct Request: Hashable {
        let photo: URL?
        let logo: URL?
    }

    var body: some View {
        let request = Request(photo: remote ? photo : nil, logo: remote ? logo : nil)
        ZStack {
            Brand.ink2
            if let loaded, loaded.key == request {
                if loaded.isLogo {
                    Image(decorative: loaded.image, scale: 1)
                        .resizable().scaledToFit().padding(min(width, height) * 0.17)
                } else {
                    Image(decorative: loaded.image, scale: 1).resizable().scaledToFill()
                }
            } else if let cover, NSImage(named: cover) != nil {
                Image(cover).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [Brand.violet.opacity(0.52), Brand.ink2], startPoint: .topLeading,
                                   endPoint: .bottomTrailing)
                    Text(outlet.split(whereSeparator: \.isWhitespace).prefix(2)
                        .compactMap(\.first).map(String.init).joined().uppercased())
                        .font(.system(size: min(width, height) * 0.34, weight: .semibold, design: .serif))
                        .foregroundStyle(Brand.fg)
                }
            }
        }
        .frame(width: width, height: height)
        .clipShape(.rect(cornerRadius: min(12, height * 0.15)))
        .accessibilityHidden(true)
        .task(id: request) {
            if let url = request.photo, let image = await NewsArtworkCache.shared.image(url, minimum: 64) {
                if !Task.isCancelled { loaded = .init(key: request, image: image, isLogo: false) }
            } else if !Task.isCancelled, let url = request.logo,
                      let image = await NewsArtworkCache.shared.image(url, minimum: 16) {
                if !Task.isCancelled { loaded = .init(key: request, image: image, isLogo: true) }
            }
        }
    }

    @MainActor
    init(story: NewsStory, news: NewsCoordinator, width: CGFloat, height: CGFloat) {
        let source = news.source(story.sourceID)
        photo = story.imageURL
        logo = story.logoURL ?? source?.logoURL
        cover = source?.topicID.map { "TopicCover/" + $0 }
            ?? (story.sourceID == NewsSource.linksSourceID ? "YourLinksCover" : nil)
        outlet = news.outlet(for: story)
        self.width = width
        self.height = height
        remote = news.fixture == nil
    }

    @MainActor
    init(episode: HeardEpisode, news: NewsCoordinator, size: CGFloat) {
        if episode.kind == .story, let id = episode.sourceStoryIDs.first, let story = news.story(id) {
            self.init(story: story, news: news, width: size, height: size)
        } else {
            let chapter = episode.chapters.first
            let source = chapter?.sourceID.flatMap { news.source($0) }
            let cover = episode.kind == .briefing ? "BriefingCover" : source?.topicID.map { "TopicCover/" + $0 }
            self.init(logo: episode.kind == .story ? source?.logoURL : nil,
                      cover: cover, outlet: chapter?.outlet ?? episode.title,
                      width: size, height: size, remote: news.fixture == nil)
        }
    }

    init(logo: URL? = nil, cover: String?, outlet: String, width: CGFloat, height: CGFloat, remote: Bool = false) {
        self.logo = logo
        self.cover = cover
        self.outlet = outlet
        self.width = width
        self.height = height
        self.remote = remote
    }
}

private actor NewsArtworkCache {
    static let shared = NewsArtworkCache()
    private let client = NewsHTTPClient(allowsURL: { $0.scheme?.lowercased() == "https" })
    private let cache: NSCache<NSURL, CGImage> = {
        let result = NSCache<NSURL, CGImage>()
        result.totalCostLimit = 48 * 1_024 * 1_024
        return result
    }()

    func image(_ url: URL, minimum: Int) async -> CGImage? {
        let key = url as NSURL
        if let image = cache.object(forKey: key) {
            return min(image.width, image.height) >= minimum ? image : nil
        }
        guard let response = try? await client.fetch(.init(url: url, limits: NewsHTTPClient.limits)),
              (200..<300).contains(response.statusCode), !Task.isCancelled,
              let source = CGImageSourceCreateWithData(response.data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 640
              ] as CFDictionary) else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return min(image.width, image.height) >= minimum ? image : nil
    }
}
