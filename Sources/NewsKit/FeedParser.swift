import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Resource limits apply separately to each response; rejected feeds do not produce partial stories.
public struct FeedFetchLimits: Hashable, Sendable {
    public let maxResponseBytes: Int
    public let maxXMLDepth: Int
    public let maxItems: Int
    /// Combined budget for character data, attribute values and expanded URLs.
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
        // Mask lexical literals before checking declarations. This runs before
        // XMLParser can expand internal entities; UTF-16/32 NUL bytes are ignored.
        let declarationScan = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: #"(?s)<!--.*?-->|<!\[CDATA\[.*?\]\]>|<\?.*?\?>"#,
                                  with: " ", options: .regularExpression)
        // HTML5 permits omitted html/head start tags. Recognize its simple doctype
        // followed by an HTML root/head/body tag without admitting XML DTD subsets.
        // These pages are discovery input and are never handed to XMLParser.
        if declarationScan.range(of: #"(?is)^\s*(?:<!DOCTYPE\s+html\s*>\s*<(?:html|head|body|title|meta|link|style|script)\b|<html\b)"#,
                                 options: .regularExpression) != nil { throw FeedParseError.notFeed }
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
        let stories = delegate.items.compactMap { raw -> NewsStory? in
            let item = Self.build(raw, feedTitle: title)
            guard StoryRules.readableTitle(item.title) else { return nil }
            return NewsStory(id: NewsStory.makePersistedID(guid: item.guid, link: item.link, title: item.title, sourceID: sourceID),
                             sourceID: sourceID, title: item.title, link: item.link, excerpt: item.excerpt,
                             fullText: item.fullText, published: item.published, fetched: fetchedAt,
                             imageURL: item.imageURL, language: raw.language.flatMap { Self.clean($0) } ?? language)
        }
        return NewsFeed(title: title, siteLink: safeURL(delegate.siteLink), stories: stories,
                        logoURL: Self.image(delegate.logo), summary: delegate.feedSummary.map(FeedText.stripMarkup)
                            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.flatMap { Self.clean($0) },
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
            // Keep short feed paragraphs when necessary, using the same boilerplate removal.
            if words(text).count < fullTextMinWords { text = FeedText.extractReadableText(fromHTML: raw.content, keepingShortParagraphs: true) }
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
            guard reserve(value.utf8.count, parser: parser) else { return }
            text += value
        }
        private func reserve(_ count: Int, parser: XMLParser) -> Bool {
            guard failure == nil else { return false }
            guard count <= limits.maxTextBytes - textBytes else { fail(.textLimit, parser); return false }
            textBytes += count
            return true
        }
        private func resolved(_ value: String, base: URL?, parser: XMLParser) -> URL? {
            guard let url = NewsFeedParser.resolve(value, base: base),
                  reserve(url.absoluteString.utf8.count, parser: parser) else { return nil }
            return url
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
            for value in attributes.values {
                guard reserve(value.utf8.count, parser: parser) else { return }
            }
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
                .flatMap { resolved($0, base: parentBase, parser: parser) } ?? parentBase)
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
                        if current!.atomLink.isEmpty { current!.atomLink = resolved(href, base: base, parser: parser)?.absoluteString ?? href }
                    } else if siteLink == nil { siteLink = resolved(href, base: base, parser: parser) }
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
            guard failure == nil else { return }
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
                case "link" where core:
                    if !text.isEmpty { current!.link = resolved(text.trimmingCharacters(in: .whitespacesAndNewlines), base: base, parser: parser)?.absoluteString ?? "" }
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
                   let u = resolved(text.trimmingCharacters(in: .whitespacesAndNewlines), base: base, parser: parser),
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
    // Pure prose extraction helpers ported from the pinned iOS ArticleFetcher.
    // Input has already passed the feed's response and accumulated-text limits.
    /// Elements whose text is never article prose.
    private static let dropTags = ["script", "style", "nav", "footer", "aside",
                                   "header", "form", "noscript", "svg", "figure",
                                   "figcaption", "picture", "video", "audio", "iframe",
                                   "button", "dialog", "template", "select",
                                   // A table read aloud is cells in a row with no
                                   // grammar; code is not prose either.
                                   "table", "pre"]

    /// Tags that sit inside a line of text without breaking it.
    private static let inlineTags =
        "a|abbr|b|bdi|bdo|cite|code|data|dfn|em|font|i|ins|del|kbd|mark|q|s|samp|small|span|strong|sub|sup|time|u|var"

    /// The inside of a tag, quotes respected. Wikipedia keeps JSON in its
    /// attributes (`data-mw`), with `>` inside it: a plain `[^>]*` ended the
    /// tag there and read the rest of the JSON aloud.
    private static let attrs = "(?:[^>\"']|\"[^\"]*\"|'[^']*')*"

    /// Boxes news sites put INSIDE <article>: matched on their class or id.
    /// Only on elements that never wrap the article itself (a paragraph, a
    /// list), except a few words no article body is ever called -- and even
    /// then not on a box that holds paragraphs of prose (see step 1c).
    private static let boilerplateClass =
        "newsletter|promo|advert|ad-slot|related|signup|sign-up|subscribe|cookie|paywall|share|social|byline|caption|credit|author|"
        // NPR's transcript small print, `<p class="disclaimer">`.
        + "disclaimer"
    /// Captions and credits too (CNN's `image__caption`, NPR's
    /// `credit-caption`): a box, not a paragraph, on most sites now.
    private static let boilerplateWrapperClass = "newsletter|promo|advert|subscribe|cookie|paywall|caption|credit|author"
    /// Headings that start the back of a page, after the article proper.
    private static let backMatter =
        "See also|Notes|References|Citations|Footnotes|Sources|Bibliography|External links|Further reading|"
        // The related-stories rail a CMS puts inside the article.
        + "You may also (like|be interested in)|Related (stories|articles|reading|posts|content|coverage)|"
        + "More stories|Read (more|next)|Recommended( (stories|reading|for you))?|Most (read|popular|viewed)|"
        + "Keep reading|Up next"

    /// A paragraph that is a credit, a promo or small print, whatever its
    /// shape. Anchored at the start, so prose that merely mentions "share" or
    /// "photograph" is kept.
    private static let boilerplateLine = try! NSRegularExpression(pattern:
        "^(advertisement|sponsored|sign up|subscribe|read more|related:|see also:|more on this story|"
        + "photograph:|photo:|image:|illustration:|credit:|copyright|©|all rights reserved|follow us|"
        + "share this|click here|listen to this article|this article (is|was) (more than|originally)|"
        // Mongabay's "Banner image: …"; a press release's contact block.
        + "(banner|top|header|featured|lead|main|hero) (image|photo)( credit)?:|"
        + "e-?mail:|tel(ephone)?:|phone:|(media|press) contacts?:|contact:|"
        // The U.S. government banner on every .gov page.
        + "an official website of the|a ?\\.gov website belongs|a lock \\(|"
        // NPR: a newsletter's own masthead, the edit credit under a story,
        // the transcript small print. BBC: the follow panel's text.
        + "you're reading (a|the) .{0,80}newsletter|you’re reading (a|the) .{0,80}newsletter|"
        + "this (digital |web |audio )?(story|article|piece|report|episode|segment|interview) was (edited|produced)|"
        + "accuracy and availability of .{0,20}transcripts|updates from your .{1,40} topics will appear)",
        options: .caseInsensitive)
    /// A call to subscribe, donate or follow that ends a short paragraph
    /// rather than starting it: "Are you a journalist? Subscribe to the
    /// NOIRLab Media Newsletter." / "… in your inbox - Subscribe here". An
    /// imperative after a sentence break, so "residents who subscribe to
    /// the paper" is prose.
    private static let callToAction = try! NSRegularExpression(pattern:
        "(^|[.?!:]\\s+|[-–—•♦‣]\\s*)(Subscribe|Sign up|Donate|Download (the|our)|Follow us|"
        + "Please consider (making a donation|donating|supporting))\\b|"
        + "(?i:\\bfollow us on\\b|\\bsubscribe to (my|our)\\b|"
        // An affiliate disclosure: "… The Verge may earn a commission."
        + "\\b(earn|receive) (a )?(small )?(commission|share of (the )?sales)\\b|"
        // "…, subscribe to NPR's Health newsletter." / "… and sign up for
        // our newsletter." / "Listen to Life Kit on Apple Podcasts".
        + "\\b(subscribe to|sign up for) [\\w'’ ]{0,40}newsletter\\b|"
        + "\\blisten to [\\w'’ ]{1,40} on (apple podcasts|spotify|npr one)\\b)")
    /// An e-mail address: a contact line or a write-in call, never prose
    /// worth reading aloud letter by letter.
    private static let emailAddress = try! NSRegularExpression(pattern:
        "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}")
    /// Two or more networks named in one short line is a follow-us line.
    private static let socialNetworks = try! NSRegularExpression(pattern:
        "\\b(Facebook|Instagram|YouTube|LinkedIn|TikTok|Bluesky|Mastodon|Twitter)\\b")
    /// "By Jane Doe and Sam Roe, Thu 8 Oct 2026" -- a byline, when short.
    /// "By the time the vote came…" is not: "the" is not a name.
    private static let bylineLine = try! NSRegularExpression(pattern:
        "^By [A-Z][\\w'’.-]+ [A-Z][\\w'’.-]+")

    /// Extract prose from HTML. Pure, so the messy part is testable without a
    /// network. Deliberately conservative — prefer returning nothing over
    /// returning a nav bar, because the failure mode is reading junk aloud.
    static func extractReadableText(fromHTML html: String, keepingShortParagraphs: Bool = false) -> String {
        var s = html

        // 1. Remove whole elements, contents and all.
        //    One pass for all of them, not one per tag: twenty passes over
        //    a 1 MB Wikipedia page took half a second.
        let dropped = dropTags.joined(separator: "|")
        s = s.replacingOccurrences(
            of: "<(\(dropped))\\b\(attrs)>[\\s\\S]*?</\\1\\s*>",
            with: " ", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(
            of: "<(\(dropped))\\b\(attrs)>",
            with: " ", options: [.regularExpression, .caseInsensitive])

        // 1b. Wikipedia-style hatnotes ("This article is about…") and anything
        //     a page marks as a note: not the article, but inside <article>.
        s = s.replacingOccurrences(
            of: "<div\\b[^>]*(role=\"note\"|class=\"[^\"]*hatnote)[^>]*>[\\s\\S]*?</div>",
            with: " ", options: [.regularExpression, .caseInsensitive])

        // 1c. Promo, newsletter and related-links boxes, by class or id.
        //     A box that holds paragraphs of prose is not a promo, whatever
        //     its class says: The Conversation's story body is
        //     `class="… inline-promos"`, and it went, first half and all.
        for (tags, words) in [("p|ul|ol|li|span", boilerplateClass),
                              ("div|section", boilerplateWrapperClass)] {
            s = removing("<(\(tags))\\b[^>]*\\b(class|id)=[\"'][^\"']*(\(words))[^\"']*[\"'][^>]*>[\\s\\S]*?</\\1>",
                         from: s) { proseParagraphs(in: $0) < 2 }
        }

        // 1c'. Boxes that nest <div>s, removed whole, matched open to close:
        //     BBC's "Get in touch" call-out (`data-block="uploaderEmbed"`),
        //     NPR's related-story insets (`bucketwrap internallink`) and the
        //     anti-fraud notice under every NPR story.
        s = removingElements("div", whereOpenTag: "data-block=[\"']uploaderEmbed[\"']|"
                             + "class=[\"'][^\"']*\\b(internallink|anti-fraud-message)\\b", in: s)

        // 1d. Text only a screen reader gets: not on the page, and a
        //     card's hidden headline ahead of its picture hid the card
        //     from 1f (Quanta's related stories).
        s = s.replacingOccurrences(
            of: "<(span|div|p|h[1-6]|label)\\b[^>]*\\bclass=[\"'][^\"']*(sr-only|screen-reader|visually-?hidden|speakable)[^\"']*[\"'][^>]*>[\\s\\S]*?</\\1>",
            with: " ", options: [.regularExpression, .caseInsensitive])

        // 1e. Footnote markers: a superscript that is a reference
        //     (Wikipedia's `[29]` and `: 134` page numbers) or a link (a
        //     blog's "LLMs¹"). A plain <sup>, 10⁶ or 1st, is kept.
        s = s.replacingOccurrences(
            of: "<sup\\b[^>]*\\bclass=[\"'][^\"']*(reference|footnote|cite|noteref)[^\"']*[\"'][^>]*>[\\s\\S]*?</sup>",
            with: " ", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(
            of: "<sup\\b\(attrs)>\\s*(<(?!/?sup\\b)[A-Za-z!]\(attrs)>\\s*)*<a\\b[\\s\\S]*?</sup>",
            with: " ", options: [.regularExpression, .caseInsensitive])

        //     And a bare in-page link that is only a number: Substack's
        //     footnote anchors, `<a href="#footnote-2">2</a>`.
        s = s.replacingOccurrences(
            of: "<a\\b(?=[^>]*\\bhref=[\"']#)[^>]*>\\s*\\[?\\s*(\\d{1,3}|[*†‡])\\s*\\]?\\s*</a>",
            with: " ", options: [.regularExpression, .caseInsensitive])

        // 1f. Story cards: a link wrapped around a headline or a box ("What
        //     is AI, and why are some people worried?"). A link inside a
        //     sentence wraps words, never a block, so it is kept.
        s = s.replacingOccurrences(
            of: "<a\\b\(attrs)>\\s*(<(?!/?a\\b)[A-Za-z/!]\(attrs)>\\s*)*<(div|h[1-6]|p|figure|img)\\b[\\s\\S]*?</a>",
            with: " ", options: [.regularExpression, .caseInsensitive])

        // 1g. A list item that is nothing but a link: a related-stories
        //     list inside the text (BBC's "Where is the Traitors castle,
        //     and can you visit it?"). An item with words outside its link
        //     is kept.
        s = s.replacingOccurrences(
            of: "<li\\b\(attrs)>\\s*(<p\\b\(attrs)>\\s*)?(<a\\b\(attrs)>[^<]*</a>\\s*)+(</p>\\s*)?</li>",
            with: " ", options: [.regularExpression, .caseInsensitive])

        // 2. The <article>, else the <main>, that holds the story.
        s = storyContainer(in: s)

        // 2b. The back matter is not the article: stop at the first
        //     references-style heading (Wikipedia's See also, Notes,
        //     References, External links; a blog's Further reading).
        //     "References & Resources" (NASA) and a trailing colon too.
        if let r = s.range(of: "<h[2-4]\\b\(attrs)>(\\s*<[A-Za-z/!]\(attrs)>)*\\s*(" + backMatter + ")"
                               + "(\\s*(&amp;|&|and)\\s*[A-Za-z ]+)?:?\\s*(<|$)",
                           options: [.regularExpression, .caseInsensitive]) {
            s = String(s[..<r.lowerBound])
        }

        // 2c. The headline is not the first paragraph: it is said as the
        //     title. Only a headline that passes as a sentence gets this far
        //     (NPR's "…patients in LA. Health officials may have a fix").
        let candidates = keepingShortParagraphs
            ? stripMarkup(s).components(separatedBy: "\n\n").map(speakableInline).filter { !$0.isEmpty && !isBoilerplate($0) }
            : paragraphs(in: s)
        var ps = candidates
        if let first = ps.first, headlines(in: html).contains(first) { ps.removeFirst() }
        return ps.joined(separator: "\n\n")
    }

    /// The page's headline as text, every way it states it: `og:title`,
    /// `<title>` and the first `<h1>`.
    static func headlines(in html: String) -> Set<String> {
        var out = Set<String>()
        if let t = title(in: html) { out.insert(t) }
        if let r = html.range(of: "<h1\\b\(attrs)>[\\s\\S]*?</h1>", options: [.regularExpression, .caseInsensitive]) {
            out.formUnion(paragraphs(in: String(html[r])))
        }
        return out
    }

    /// The paragraphs of an HTML fragment worth reading aloud: block tags
    /// made seams, tags stripped, and only lines shaped like sentences kept.
    static func paragraphs(in html: String) -> [String] {
        var s = html
        // 3. Turn block boundaries into newlines BEFORE stripping tags, or
        //    every sentence runs into the next and the chunker has no seam.
        //    A line break in the source is only a space: hand-written blogs
        //    wrap their <p>s at 80 columns, and splitting there cut every
        //    paragraph into fragments the sentence filter then dropped.
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "</?(p|div|h[1-6]|li|br)\\b\(attrs)>",
                                   with: "\n",
                                   options: [.regularExpression, .caseInsensitive])

        // 4. Strip remaining tags, decode entities, normalise whitespace.
        //    An inline tag is no gap on the page, so it is none here: a
        //    drop cap (`<span>B</span>y the middle`) or an ordinal
        //    (`50<sup>th</sup>`) is one word, not "B y" and "50 th".
        //    Except a numeric superscript: 10<sup>6</sup> is "10 6", not 106.
        s = s.replacingOccurrences(of: "<sup\\b\(attrs)>\\s*([0-9][0-9.,]*)\\s*</sup>", with: " $1",
                                   options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "</?(\(inlineTags))\\b\(attrs)>", with: "",
                                   options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[A-Za-z/!]\(attrs)>", with: " ", options: .regularExpression)
        s = decodeEntities(s)

        let terminators = CharacterSet(charactersIn: ".!?")
        var seen = Set<String>()
        return s
            .components(separatedBy: "\n")
            .map(speakableInline)
            // A real sentence has length AND a terminator. This is what keeps
            // "Home About Contact" and "Share on X" out of the read.
            .filter { $0.count > 40 && $0.rangeOfCharacter(from: terminators) != nil }
            .filter { !isBoilerplate($0) }
            // A pull quote repeats a paragraph: read it once.
            .filter { seen.insert($0).inserted }
    }

    /// `s` without the matches of `pattern` that `drop` says to drop.
    static func removing(_ pattern: String, from s: String, where drop: (String) -> Bool) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return s }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let match = ns.substring(with: m.range)
            guard drop(match) else { continue }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + " "
            last = NSMaxRange(m.range)
        }
        return out + ns.substring(from: last)
    }

    /// `s` without each `<tag>` whose opening tag matches `pattern`, along
    /// with everything up to its own closing tag, nesting respected (a lazy
    /// match stops at the first inner `</div>` and leaves the rest).
    static func removingElements(_ tag: String, whereOpenTag pattern: String, in s: String) -> String {
        guard let tags = try? NSRegularExpression(pattern: "<(/?)\(tag)\\b(\(attrs))>", options: .caseInsensitive),
              let wanted = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return s }
        let ns = s as NSString
        // Most pages have none: skip the walk over every tag.
        guard wanted.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) != nil else { return s }
        var out = ""
        var last = 0
        var start: Int?
        var depth = 0
        for m in tags.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let closing = m.range(at: 1).length > 0
            if let from = start {
                depth += closing ? -1 : 1
                if depth == 0 {
                    out += ns.substring(with: NSRange(location: last, length: from - last)) + " "
                    last = NSMaxRange(m.range)
                    start = nil
                }
            } else if !closing, wanted.firstMatch(in: s, range: m.range(at: 2)) != nil {
                start = m.range.location
                depth = 1
            }
        }
        return out + ns.substring(from: last)
    }

    /// How many sentence-length <p>s (over 80 characters of text) `html` holds.
    static func proseParagraphs(in html: String) -> Int {
        guard let re = try? NSRegularExpression(pattern: "<p\\b\(attrs)>([\\s\\S]*?)</p>", options: .caseInsensitive)
        else { return 0 }
        let ns = html as NSString
        return re.matches(in: html, range: NSRange(location: 0, length: ns.length)).filter {
            ns.substring(with: $0.range(at: 1))
                .replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression).count > 80
        }.count
    }

    /// Below this share of the page's prose, the biggest <article> is not
    /// the story but a card, an empty shell or one post of a live blog.
    static let storyShare = 0.4

    /// The part of the page that is the story. The <article> with the most
    /// prose, if it holds a fair share of the page's prose; else the <main>
    /// that does; else the whole page. Measured, not first-come: Global Voices
    /// marks its promo cards <article> and the story nothing; UN News leaves
    /// an empty <article> above the text; a live blog is one <article> per
    /// post inside <main>.
    static func storyContainer(in s: String) -> String {
        // Regex matches arrive in document order. Index their UTF-16 offsets and
        // character-count prefix sums once; each candidate then needs only two
        // binary searches, rather than a scan across every paragraph.
        let ns = s as NSString
        let all = NSRange(location: 0, length: ns.length)
        let pattern = "<p\\b\(attrs)>([\\s\\S]*?)</p>"
        let prose: [(at: Int, chars: Int)] = (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive))?
            .matches(in: s, range: all)
            .compactMap { m in
                let text = ns.substring(with: m.range(at: 1))
                    .replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return text.count > 40 ? (m.range.location, text.count) : nil
            } ?? []
        let offsets = prose.map(\.at)
        var prefixSums = [0]
        prefixSums.reserveCapacity(prose.count + 1)
        for paragraph in prose { prefixSums.append(prefixSums.last! + paragraph.chars) }
        let whole = prefixSums.last!
        func lowerBound(_ offset: Int) -> Int {
            var low = 0
            var high = offsets.count
            while low < high {
                let middle = low + (high - low) / 2
                if offsets[middle] < offset { low = middle + 1 }
                else { high = middle }
            }
            return low
        }
        func characters(in range: NSRange) -> Int {
            prefixSums[lowerBound(NSMaxRange(range))] - prefixSums[lowerBound(range.location)]
        }
        for tag in ["article", "main"] {
            let candidates = elements(named: tag, in: s)
            guard !candidates.isEmpty else { continue }
            // No <p> prose to measure: the first one, as before.
            guard whole > 0 else { return ns.substring(with: candidates.min { $0.location < $1.location }!) }
            let best = candidates
                .map { r in (range: r, chars: characters(in: r)) }
                .max { $0.chars < $1.chars }!
            if Double(best.chars) >= Double(whole) * storyShare { return ns.substring(with: best.range) }
        }
        return s
    }

    /// Every `<tag>…</tag>` in `s`, nesting respected: NPR puts an audio
    /// <article> inside the story's <article>, and a lazy match ended the
    /// story at the inner one's close, after the headline.
    static func elements(named tag: String, in s: String) -> [NSRange] {
        guard let re = try? NSRegularExpression(pattern: "<(/?)\(tag)\\b\(attrs)>",
                                                options: .caseInsensitive) else { return [] }
        var opens: [Int] = []
        var found: [NSRange] = []
        for m in re.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
            if m.range(at: 1).length == 0 {
                opens.append(m.range.location)
            } else if let start = opens.popLast() {
                found.append(NSRange(location: start, length: NSMaxRange(m.range) - start))
            }
        }
        return found
    }

    /// One line with what is not words taken out: footnote markers ("[1]",
    /// "[citation needed]"), bare links, "(opens in new tab)". Spaces settled.
    static func speakableInline(_ line: String) -> String {
        var t = line
        // Wikipedia's markers arrive as "[ 10 ]": the brackets are their own spans.
        for pattern in ["\\[\\s*(\\d+|[a-z]|edit|note \\d+|[a-z]+( [a-z]+)? needed)\\s*\\]",
                        "\\((opens|open) in (a )?new (tab|window)\\)",
                        // A pronunciation, "( / ɒkˈtɒpədə / )": IPA read aloud
                        // is noise, and the voice already says the word.
                        "\\([^()]*[ɒəˈˌɪʊʃʒθðŋæɑɔɛʌː][^()]*\\)",
                        "(https?://|www\\.)[^\\s<>\"]+"] {
            t = t.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        return t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            // "high. The" not "high . The" where a marker sat before the stop.
            .replacingOccurrences(of: " ([.,;:!?])", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One author in a journal's list: a degree after a comma, then its footnote
    /// marks and the list's semicolon ("Winn, DrPH 1;", "Patton, MD 1,2;").
    private static let authorCredit = try! NSRegularExpression(pattern:
        ",\\s*(MD|PhD|DrPH|MPH|MSPH|MSc|MS|DVM|ScD|DO|RN|MBBS|PharmD|MA|BS|BSN|MSN|DNP)\\b[\\s\\d,]*(;|$)")

    /// A credit, promo, byline or line of small print: shaped like a
    /// sentence, never part of the story. Also anything that is mostly not
    /// letters ("© 2026 | Terms | Privacy").
    static func isBoilerplate(_ p: String) -> Bool {
        let range = NSRange(location: 0, length: (p as NSString).length)
        if boilerplateLine.firstMatch(in: p, range: range) != nil { return true }
        let words = p.split(separator: " ").count
        if bylineLine.firstMatch(in: p, range: range) != nil, words <= 14 { return true }
        if callToAction.firstMatch(in: p, range: range) != nil, words <= 35 { return true }
        if words <= 35, socialNetworks.numberOfMatches(in: p, range: range) >= 2 { return true }
        if words <= 60, emailAddress.firstMatch(in: p, range: range) != nil { return true }
        // A journal's author list: "Amber K. Winn, DrPH 1; Onika Anglin, MPH 1; ..."
        if authorCredit.numberOfMatches(in: p, range: range) >= 3 || p.localizedCaseInsensitiveContains("view author affiliations") {
            return true
        }
        // An embed's "Artist · Title" credit, a player's "Listen · 4:28".
        if words <= 12, p.contains(" · ") { return true }
        // A link line to the audio: "Listen to Amit Biligiri's What Happens to Memories?"
        if words <= 10, p.hasPrefix("Listen to ") { return true }
        let visible = p.unicodeScalars.filter { !CharacterSet.whitespaces.contains($0) }
        let letters = visible.filter { CharacterSet.letters.contains($0) }
        return Double(letters.count) < Double(visible.count) * 0.6
    }

    /// Pasted text, made speakable and nothing more: tags gone, entities
    /// decoded, whitespace settled, paragraphs kept. Unlike
    /// `extractReadableText` this drops NOTHING that reads as text — a
    /// pasted paragraph is the article, however short its lines.
    static func stripMarkup(_ text: String) -> String {
        var s = text
        for tag in ["script", "style"] {
            s = s.replacingOccurrences(
                of: "<\(tag)\\b[^>]*>[\\s\\S]*?</\(tag)>",
                with: " ", options: [.regularExpression, .caseInsensitive])
        }
        s = s.replacingOccurrences(of: "</?(p|div|h[1-6]|li|br|tr|blockquote)\\b\(attrs)>",
                                   with: "\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[A-Za-z/!]\(attrs)>", with: " ", options: .regularExpression)
        s = decodeEntities(s)
        return s.components(separatedBy: .newlines)
            .map {
                $0.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
                  .trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    static func decodeEntities(_ s: String) -> String {
        var out = s
        let named: [String: String] = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
            "&#39;": "'", "&apos;": "'", "&nbsp;": " ", "&mdash;": "\u{2014}",
            "&ndash;": "\u{2013}", "&hellip;": "\u{2026}",
            "&rsquo;": "\u{2019}", "&lsquo;": "\u{2018}",
            "&ldquo;": "\u{201C}", "&rdquo;": "\u{201D}",
            "&laquo;": "\u{00AB}", "&raquo;": "\u{00BB}", "&rarr;": "\u{2192}", "&larr;": "\u{2190}",
            "&bull;": "\u{2022}", "&middot;": "\u{00B7}", "&copy;": "\u{00A9}", "&reg;": "\u{00AE}",
            "&trade;": "\u{2122}", "&times;": "\u{00D7}", "&deg;": "\u{00B0}", "&euro;": "\u{20AC}",
            "&pound;": "\u{00A3}", "&eacute;": "\u{00E9}", "&thinsp;": " ", "&ensp;": " ", "&emsp;": " ",
            "&shy;": "", "&zwnj;": "", "&zwj;": "",
            "&ge;": "\u{2265}", "&le;": "\u{2264}", "&plusmn;": "\u{00B1}", "&ne;": "\u{2260}",
        ]
        // `&amp;` last: decoded first, "&amp;quot;" (a literal "&quot;" in
        // the text) would be decoded twice.
        for (k, v) in named where k != "&amp;" { out = out.replacingOccurrences(of: k, with: v) }
        // Numeric references (&#8217; / &#x2019;) — publishers emit these for
        // every curly quote, and "eight two one seven" is what the reader
        // would otherwise say.
        if let re = try? NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|[0-9]+);") {
            let ns = out as NSString
            var result = ""
            var last = 0
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let code = ns.substring(with: m.range(at: 1))
                let value = code.hasPrefix("x") ? UInt32(code.dropFirst(), radix: 16) : UInt32(code)
                if let value, let scalar = Unicode.Scalar(value) {
                    result.unicodeScalars.append(scalar)
                } else {
                    result += ns.substring(with: m.range)
                }
                last = m.range.location + m.range.length
            }
            result += ns.substring(from: last)
            out = result
        }
        return out.replacingOccurrences(of: "&amp;", with: "&")
    }

    /// `og:title` first — it is the headline, where `<title>` is often the
    /// site's name ("Medium") or headline plus site — then `<title>`.
    static func title(in html: String) -> String? {
        let og = "<meta\\b[^>]*property=[\"']og:title[\"'][^>]*content=[\"']([^\"']+)[\"']"
        let ogSwapped = "<meta\\b[^>]*content=[\"']([^\"']+)[\"'][^>]*property=[\"']og:title[\"']"
        for pattern in [og, ogSwapped] {
            if let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
               let m = re.firstMatch(in: html, range: NSRange(location: 0, length: (html as NSString).length)),
               m.numberOfRanges > 1 {
                let t = decodeEntities((html as NSString).substring(with: m.range(at: 1))).trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return html.range(of: "<title[^>]*>[\\s\\S]*?</title>", options: [.regularExpression, .caseInsensitive])
            .map {
                decodeEntities(String(html[$0]))
                    .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    static func inline(_ text: String) -> String { speakableInline(text) }
}
