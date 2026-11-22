import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Resource limits apply separately to each response; rejected feeds do not produce partial stories.
public struct FeedFetchLimits: Hashable, Sendable {
    public let maxResponseBytes: Int
    public let maxXMLDepth: Int
    public let maxItems: Int
    public let maxTextBytes: Int
    public init(maxResponseBytes: Int = 8 * 1024 * 1024, maxXMLDepth: Int = 64,
                maxItems: Int = 1_000, maxTextBytes: Int = 8 * 1024 * 1024) {
        self.maxResponseBytes = max(1, maxResponseBytes)
        self.maxXMLDepth = max(1, maxXMLDepth)
        self.maxItems = max(1, maxItems)
        self.maxTextBytes = max(1, maxTextBytes)
    }
}

public struct NewsFeed: Sendable {
    public let title: String?
    public let siteLink: URL?
    public let stories: [NewsStory]
    public let logoURL: URL?
    public let summary: String?
    public let language: String?
}

/// Errors describe the parsing stage only and never contain feed text or parser diagnostics.
public enum FeedParseError: String, Error, Sendable {
    case responseTooLarge, entitiesForbidden, depthLimit, itemLimit, textLimit, malformedXML, notFeed
}

private struct ParsedItem {
    var title: String
    var link: URL?
    var guid: String?
    var published: Date?
    var excerpt: String
    var fullText: String?
    var imageURL: URL?
}

/// Foundation-only RSS 2.0, RSS 1.0/RDF and Atom parsing. No network execution occurs here.
public struct NewsFeedParser: Sendable {
    public static let fullTextMinWords = 120
    public let limits: FeedFetchLimits
    public let feedURL: URL?
    public init(limits: FeedFetchLimits = .init(), feedURL: URL? = nil) {
        self.limits = limits
        self.feedURL = safeURL(feedURL)
    }
    public static func parse(data: Data, sourceID: String, fetchedAt: Date) throws -> NewsFeed {
        try Self().parse(data: data, sourceID: sourceID, fetchedAt: fetchedAt)
    }
    public func parse(data: Data, sourceID: String, fetchedAt: Date) throws -> NewsFeed {
        guard data.count <= limits.maxResponseBytes else { throw FeedParseError.responseTooLarge }
        // Reject DTDs before XMLParser can expand even internal entities. Removing NULs also
        // recognizes the ASCII declaration in UTF-16/32 XML documents.
        let declarationScan = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\0", with: "")
        guard declarationScan.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil,
              declarationScan.range(of: "<!ENTITY", options: .caseInsensitive) == nil else {
            throw FeedParseError.entitiesForbidden
        }
        let delegate = Delegate()
        delegate.feedURL = feedURL
        delegate.limits = limits
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        let success = parser.parse()
        if let failure = delegate.failure { throw failure }
        guard success else { throw FeedParseError.malformedXML }
        guard delegate.isFeed else { throw FeedParseError.notFeed }
        let title = delegate.feedTitle.flatMap { Self.clean($0) }
        let language = delegate.language.flatMap { Self.clean($0) }
        let stories = delegate.items.map { raw in
            let item = Self.build(raw, feedTitle: title)
            return NewsStory(id: NewsStory.makePersistedID(guid: item.guid, link: item.link, title: item.title, sourceID: sourceID),
                             sourceID: sourceID, title: item.title, link: item.link, excerpt: item.excerpt,
                             fullText: item.fullText, published: item.published, fetched: fetchedAt,
                             imageURL: item.imageURL, language: raw.language.flatMap { Self.clean($0) } ?? language)
        }
        return NewsFeed(title: title, siteLink: safeURL(delegate.siteLink), stories: stories,
                        logoURL: Self.image(delegate.logo), summary: delegate.feedSummary.map(FeedText.stripMarkup).flatMap { Self.clean($0) },
                        language: language)
    }

    // MARK: - Building items

    fileprivate struct Raw {
        var title = "", link = "", atomLink = "", guid = "", date = "", summary = "", content = ""
        /// What the item's relative links resolve against: the feed's address or xml:base.
        var base: URL?
        /// Picture candidates, best first: media:thumbnail, media:content image, an image
        /// enclosure; failing those, the first <img> in the body or summary.
        var language: String?
        var thumbnail = "", mediaImage = "", enclosureImage = ""
    }

    /// Only an https picture: a feed's http image would be a mixed-content fetch, and
    /// anything else isn't a picture we should load.
    static func image(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = safeURL(URL(string: FeedText.decodeEntities(raw))),
              url.scheme == "https" else { return nil }
        return url
    }

    private static let imgSrc = try! NSRegularExpression(
        pattern: #"<img\b[^>]*?\bsrc\s*=\s*["']([^"']+)["'][^>]*>"#, options: [.caseInsensitive])
    /// A 1×1 tracking image, not a picture: NPR ends every item's body with
    /// `npr-rss-pixel.png`, and it became the story's artwork.
    private static let trackingPixel = try! NSRegularExpression(
        pattern: #"\b(width|height)\s*=\s*["']?[01]["'\s/>]|pixel\.(gif|png)\b|/tracking/|/beacon\b"#, options: [.caseInsensitive])

    /// The first <img src> in a piece of HTML that is an https picture.
    static func firstImage(inHTML html: String) -> URL? {
        let ns = html as NSString
        for m in imgSrc.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: m.range)
            if trackingPixel.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)) != nil {
                continue
            }
            if let url = image(ns.substring(with: m.range(at: 1))) { return url }
        }
        return nil
    }

    fileprivate static func itemImage(_ raw: Raw) -> URL? {
        for candidate in [raw.thumbnail, raw.mediaImage, raw.enclosureImage] {
            if let url = image(candidate) { return url }
        }
        return firstImage(inHTML: raw.content) ?? firstImage(inHTML: raw.summary)
    }

    private static func clean(_ s: String) -> String? {
        let t = FeedText.decodeEntities(s).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    private static func build(_ raw: Raw, feedTitle: String?) -> ParsedItem {
        var title = FeedText.decodeEntities(raw.title).trimmingCharacters(in: .whitespacesAndNewlines)
        if let ft = feedTitle {
            for sep in [" - ", " | "] where title.hasSuffix(sep + ft) {
                title = String(title.dropLast((sep + ft).count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        let linkText = (raw.atomLink.isEmpty ? raw.link : raw.atomLink).trimmingCharacters(in: .whitespacesAndNewlines)
        let guid = raw.guid.trimmingCharacters(in: .whitespacesAndNewlines)

        // The summary can be empty while the body is full; excerpt from whichever exists.
        let teaser = raw.summary.isEmpty ? raw.content : raw.summary
        let excerpt = words(FeedText.inline(FeedText.stripMarkup(teaser)))
            .prefix(60).joined(separator: " ")

        var fullText: String?
        if !raw.content.isEmpty {
            var text = FeedText.extractReadableText(fromHTML: raw.content)
            // Feed bodies have no <article>, and short paragraphs get dropped; fall back.
            if words(text).count < fullTextMinWords { text = FeedText.stripMarkup(raw.content) }
            if words(text).count >= fullTextMinWords { fullText = text }
        }
        return ParsedItem(title: title, link: resolve(linkText, base: raw.base), guid: guid.isEmpty ? nil : guid,
                          published: date(raw.date), excerpt: excerpt, fullText: fullText,
                          imageURL: itemImage(raw))
    }

    /// A link as written, made absolute against `base` when it is relative.
    static func resolve(_ link: String, base: URL?) -> URL? {
        guard !link.isEmpty else { return nil }
        return safeURL(URL(string: link, relativeTo: base)?.absoluteURL)
    }

    private static func words(_ s: String) -> [Substring] {
        s.split(whereSeparator: { $0.isWhitespace })
    }

    // MARK: - Dates

    private static var formatters: [DateFormatter] { [
        "EEE, dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm:ss zzz",
        "dd MMM yyyy HH:mm:ss Z", "dd MMM yyyy HH:mm:ss zzz",
        "EEE, d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss zzz",
    ].map {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = $0
        return f
    } }

    private static var isoFormatters: [ISO8601DateFormatter] { [
        ISO8601DateFormatter.Options([.withInternetDateTime, .withFractionalSeconds]),
        ISO8601DateFormatter.Options([.withInternetDateTime]),
    ].map { let f = ISO8601DateFormatter(); f.formatOptions = $0; return f } }

    static func date(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        for f in isoFormatters { if let d = f.date(from: s) { return d } }
        for f in formatters { if let d = f.date(from: s) { return d } }
        return nil
    }

    // MARK: - XML

    private final class Delegate: NSObject, XMLParserDelegate {
        static let rssNS = "http://purl.org/rss/1.0/"
        static let atomNS = "http://www.w3.org/2005/Atom"
        static let dcNS = "http://purl.org/dc/elements/1.1/"
        static let contentNS = "http://purl.org/rss/1.0/modules/content/"
        static let mediaNS = "http://search.yahoo.com/mrss/"
        static let itunesNS = "http://www.itunes.com/dtds/podcast-1.0.dtd"
        /// The feed's own logo: RSS <image><url>, Atom <logo>/<icon>, itunes:image.
        var logo: String?
        var isFeed = false
        var language: String?
        var limits = FeedFetchLimits()
        var failure: FeedParseError?
        private var textBytes = 0
        private var itemCount = 0

        private func append(_ value: String, parser: XMLParser) {
            textBytes += value.utf8.count
            guard textBytes <= limits.maxTextBytes else { fail(.textLimit, parser); return }
            text += value
        }
        private func fail(_ error: FeedParseError, _ parser: XMLParser) {
            if failure == nil { failure = error }
            parser.abortParsing()
        }
        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { fail(.entitiesForbidden, parser) }
        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { fail(.entitiesForbidden, parser) }
        var feedTitle: String?
        var feedSummary: String?
        var siteLink: URL?
        var items: [Raw] = []
        var feedURL: URL?

        private var stack: [String] = []
        /// Each open element's base for relative links (xml:base, else its parent's).
        private var bases: [URL?] = []
        private var base: URL? { bases.last ?? feedURL }
        private var current: Raw?
        private var text = ""
        private var feedTitleText = ""
        private var feedLinkText = ""
        /// Depth of an Atom `type="xhtml"` content/summary being read: its body is
        /// child elements, kept as markup in `text` instead of each resetting it.
        private var xhtmlDepth: Int?
        private static let voidTags: Set<String> = ["img", "br", "hr"]

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes: [String: String] = [:]) {
            guard failure == nil else { return }
            guard stack.count < limits.maxXMLDepth else { fail(.depthLimit, parser); return }
            if let depth = xhtmlDepth, stack.count >= depth {
                stack.append(name); bases.append(base)
                var tag = "<" + name
                for key in ["src", "href"] {
                    if let v = attributes[key] { tag += " \(key)=\"\(Self.escaped(v))\"" }
                }
                append(tag + (Self.voidTags.contains(name) ? "/>" : ">"), parser: parser)
                return
            }
            if stack.isEmpty { isFeed = ["rss", "feed", "RDF"].contains(name); language = attributes["xml:lang"] }
            let parentBase = base
            stack.append(name)
            bases.append((attributes["xml:base"] ?? attributes["base"])
                .flatMap { NewsFeedParser.resolve($0, base: parentBase) } ?? parentBase)
            text = ""
            if name == "item" || name == "entry" {
                itemCount += 1
                guard itemCount <= limits.maxItems else { fail(.itemLimit, parser); return }
                current = Raw(); current!.base = base
                current!.language = attributes["xml:lang"]
            }
            if current != nil {
                let ns = namespaceURI ?? ""
                let url = attributes["url"] ?? ""
                let type = attributes["type"]?.lowercased() ?? ""
                if ns == Delegate.mediaNS, name == "thumbnail", current!.thumbnail.isEmpty {
                    current!.thumbnail = url
                } else if ns == Delegate.mediaNS, name == "content", current!.mediaImage.isEmpty,
                          attributes["medium"] == "image" || type.hasPrefix("image/")
                            || (attributes["medium"] == nil && type.isEmpty && Self.looksLikeImage(url)) {
                    current!.mediaImage = url
                } else if name == "enclosure", ns.isEmpty, type.hasPrefix("image/"), current!.enclosureImage.isEmpty {
                    current!.enclosureImage = url
                }
            } else if namespaceURI == Delegate.itunesNS, name == "image", logo == nil, let href = attributes["href"] {
                logo = href
            }
            if current != nil, name == "content" || name == "summary", attributes["type"]?.lowercased() == "xhtml" {
                xhtmlDepth = stack.count
            }
            if name == "link", let href = attributes["href"] {
                let rel = attributes["rel"]
                if rel == nil || rel == "alternate" {
                    if current != nil {
                        if current!.atomLink.isEmpty { current!.atomLink = NewsFeedParser.resolve(href, base: base)?.absoluteString ?? href }
                    } else if siteLink == nil { siteLink = NewsFeedParser.resolve(href, base: base) }
                }
            }
        }

        static func looksLikeImage(_ url: String) -> Bool {
            let path = (URL(string: url)?.path ?? "").lowercased()
            return [".jpg", ".jpeg", ".png", ".webp", ".gif"].contains { path.hasSuffix($0) }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            // Inside rebuilt XHTML markup a literal "<" must stay text.
            append(xhtmlDepth == nil ? string : Self.escaped(string), parser: parser)
        }

        static func escaped(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            append(String(decoding: CDATABlock, as: UTF8.self), parser: parser)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            if let depth = xhtmlDepth {
                if stack.count > depth {
                    if !Self.voidTags.contains(name) { append("</\(name)>", parser: parser) }
                    _ = stack.popLast(); _ = bases.popLast()
                    return
                }
                xhtmlDepth = nil
            }
            defer { _ = stack.popLast(); _ = bases.popLast(); text = "" }
            if name == "item" || name == "entry" {
                if let c = current { items.append(c) }
                current = nil
                return
            }
            if current != nil {
                // Only direct children of the item, so nested elements (e.g. an Atom
                // <author><name>) never overwrite a field.
                guard stack.count >= 2, stack[stack.count - 2] == "item" || stack[stack.count - 2] == "entry" else { return }
                // Other namespaces (media:, itunes:) reuse names like content/description/title,
                // often self-closing; they must never blank or replace the real fields.
                let ns = namespaceURI ?? ""
                let core = ns.isEmpty || ns == Delegate.rssNS || ns == Delegate.atomNS
                func set(_ keyPath: WritableKeyPath<Raw, String>) {
                    if !text.isEmpty { current![keyPath: keyPath] = text }
                }
                switch name {
                case "language" where core: current!.language = text
                case "title" where core: set(\.title)
                case "link" where core: set(\.link)
                case "guid" where core, "id" where core: set(\.guid)
                case "pubDate" where core, "published" where core: set(\.date)
                case "date" where ns == Delegate.dcNS: set(\.date)
                case "updated" where core: if current!.date.isEmpty { set(\.date) }
                case "description" where core, "summary" where core: set(\.summary)
                case "encoded" where ns == Delegate.contentNS: set(\.content)
                case "content" where core: set(\.content)
                default: break
                }
            } else if name == "url", stack.count >= 2, stack[stack.count - 2] == "image", logo == nil,
                      !text.isEmpty {
                // rss > channel > image > url (RDF puts <image> beside the channel).
                logo = text
            } else if stack.count == 3 || (stack.count == 2 && stack[0] == "feed") {
                // Channel/feed-level fields: rss > channel > x is depth 3, RDF's channel
                // likewise, and Atom's feed > x is depth 2.
                if name == "title", feedTitle == nil { feedTitle = text }
                if name == "language", !text.isEmpty { language = text }
                let core = (namespaceURI ?? "").isEmpty || namespaceURI == Delegate.rssNS || namespaceURI == Delegate.atomNS
                if core, name == "description" || name == "subtitle", feedSummary == nil, !text.isEmpty { feedSummary = text }
                if (name == "logo" || name == "icon"), stack[0] == "feed", logo == nil, !text.isEmpty { logo = text }
                if name == "link", siteLink == nil,
                   let u = NewsFeedParser.resolve(text.trimmingCharacters(in: .whitespacesAndNewlines), base: base),
                   u.scheme != nil { siteLink = u }
            }
        }
    }
}

/// Shared URL policy: hostful HTTP(S), with no embedded credentials.
func safeURL(_ url: URL?) -> URL? {
    guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
          let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = parts.host, !host.isEmpty,
          parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil else { return nil }
    return url
}

/// Small, bounded-input HTML helpers; they intentionally do not execute or render markup.
enum FeedText {
    static func decodeEntities(_ text: String) -> String {
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
                     "ndash": "–", "mdash": "—", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "hellip": "…", "copy": "©"]
        let pattern = try! NSRegularExpression(pattern: "&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);")
        let source = text as NSString
        var result = text
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            let key = source.substring(with: match.range(at: 1))
            let value: String?
            if key.hasPrefix("#") {
                let hex = key.lowercased().hasPrefix("#x")
                value = UInt32(key.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10)
                    .flatMap(UnicodeScalar.init).map(String.init)
            } else { value = named[key] }
            if let value, let range = Range(match.range, in: result) { result.replaceSubrange(range, with: value) }
        }
        return result
    }
    static func stripMarkup(_ text: String) -> String {
        let stripped = text
            .replacingOccurrences(of: #"(?is)<(script|style)\b[^>]*>.*?</\1\s*>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(?s)<[^>]+>"#, with: " ", options: .regularExpression)
        return inline(decodeEntities(stripped))
    }
    static func inline(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: #"\s+([.,;:!?])"#, with: "$1", options: .regularExpression)
    }
    static func extractReadableText(fromHTML text: String) -> String { stripMarkup(text) }
}
