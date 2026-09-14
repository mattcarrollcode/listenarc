import Foundation

struct ParsedFeed: Sendable {
    var title = ""
    var author = ""
    var summary = ""
    var artworkURL: String?
    var items: [ParsedItem] = []
}

struct ParsedItem: Sendable {
    var guid = ""
    var title = ""
    var subtitle = ""
    var pubDate = Date.distantPast
    var duration: Double = 0
    var enclosureURL = ""
    var enclosureLength: Int64 = 0
    var artworkURL: String?
    /// `podcast:chapters` JSON URL (Podcasting 2.0).
    var chaptersURL: String?
    /// Podlove Simple Chapters listed inline in the item.
    var inlineChapters: [ExternalChapter] = []
}

/// Deliberately forgiving. Real podcast RSS is malformed in endless ways and
/// the rule is: never crash, skip what we cannot read.
final class FeedParser: NSObject, XMLParserDelegate {
    private var feed = ParsedFeed()
    private var item: ParsedItem?
    private var textStack: [String] = []
    private var inImage = false
    private var sawFeedContainer = false
    private var baseURL: URL?

    static func parse(_ data: Data, baseURL: URL? = nil) -> ParsedFeed? {
        let diagnosticSpan = DiagnosticSpan.begin("Feeds.RSSFeedParser.parse")
        defer { diagnosticSpan?.end() }
        guard !Task.isCancelled else { return nil }
        let delegate = FeedParser()
        delegate.baseURL = baseURL
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        let completed = parser.parse()
        guard !Task.isCancelled, delegate.sawFeedContainer else { return nil }
        guard completed else {
            return delegate.feed.items.isEmpty ? nil : delegate.feed
        }
        return delegate.feed
    }

    func parser(
        _ parser: XMLParser,
        didStartElement element: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        guard !Task.isCancelled else {
            parser.abortParsing()
            return
        }
        textStack.append("")
        switch element {
        case "rss", "channel", "rdf:RDF":
            sawFeedContainer = true
        case "item":
            item = ParsedItem()
        case "image":
            inImage = true
        case "enclosure":
            if attributes["type"]?.lowercased().hasPrefix("audio") ?? true,
               let rawURL = attributes["url"],
               let url = webURL(rawURL) {
                item?.enclosureURL = url.absoluteString
                item?.enclosureLength = Int64(attributes["length"] ?? "") ?? 0
            }
        case "itunes:image":
            if let rawURL = attributes["href"],
               let url = webURL(rawURL) {
                if item != nil {
                    item?.artworkURL = url.absoluteString
                } else if feed.artworkURL == nil {
                    feed.artworkURL = url.absoluteString
                }
            }
        case "podcast:chapters":
            // The namespace defines only JSON chapters; a missing type is
            // taken at its word, anything explicitly non-JSON is skipped.
            if attributes["type"].map({ $0.lowercased().contains("json") }) ?? true,
               let rawURL = attributes["url"],
               let url = webURL(rawURL) {
                item?.chaptersURL = url.absoluteString
            }
        case "psc:chapter":
            if let start = attributes["start"].flatMap(PublisherChapters.parseTime) {
                item?.inlineChapters.append(
                    ExternalChapter(start: start, title: attributes["title"] ?? ""))
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !textStack.isEmpty else { return }
        textStack[textStack.count - 1] += string
    }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        guard !textStack.isEmpty else { return }
        textStack[textStack.count - 1] += String(data: block, encoding: .utf8) ?? ""
    }

    func parser(
        _ parser: XMLParser,
        didEndElement element: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        let rawText = textStack.popLast() ?? ""
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !textStack.isEmpty { textStack[textStack.count - 1] += rawText }

        if var current = item {
            switch element {
            case "title":
                current.title = text
            case "guid":
                current.guid = text
            case "itunes:subtitle", "description":
                if current.subtitle.isEmpty { current.subtitle = Self.strip(text) }
            case "pubDate":
                current.pubDate = Self.date(text) ?? current.pubDate
            case "itunes:duration":
                current.duration = Self.duration(text)
            case "item":
                if current.guid.isEmpty { current.guid = current.enclosureURL }
                if !current.enclosureURL.isEmpty, !current.guid.isEmpty {
                    if feed.artworkURL == nil { feed.artworkURL = current.artworkURL }
                    feed.items.append(current)
                }
                item = nil
                return
            default:
                break
            }
            item = current
            return
        }

        switch element {
        case "title" where feed.title.isEmpty && !inImage:
            feed.title = text
        case "itunes:author" where feed.author.isEmpty:
            feed.author = text
        case "description" where feed.summary.isEmpty:
            feed.summary = Self.strip(text)
        case "url" where inImage && feed.artworkURL == nil:
            feed.artworkURL = webURL(text)?.absoluteString
        case "image":
            inImage = false
        default:
            break
        }
    }

    private func webURL(_ rawValue: String) -> URL? {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              let url = URL(string: value, relativeTo: baseURL)?.absoluteURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }

    private static func strip(_ string: String) -> String {
        string.replacingOccurrences(
            of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Built once, not per item and format: a large feed parsed thousands of
    // formatters. Feeds parse in concurrent refresh tasks. `DateFormatter` is
    // Sendable; `ISO8601DateFormatter` is not annotated, but it is documented
    // thread-safe and these instances are never mutated after creation.
    nonisolated(unsafe) private static let fractionalISO: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated(unsafe) private static let wholeSecondISO: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let rfcFormatters: [DateFormatter] = [
        "EEE, d MMM yyyy HH:mm:ss Z",
        "EEE, d MMM yyyy HH:mm:ss zzz",
        "EEE, d MMM yyyy HH:mm Z",
        "yyyy-MM-dd'T'HH:mm:ssZ"
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    private static func date(_ string: String) -> Date? {
        if let date = fractionalISO.date(from: string) { return date }
        if let date = wholeSecondISO.date(from: string) { return date }
        for formatter in rfcFormatters {
            if let date = formatter.date(from: string) { return date }
        }
        return nil
    }

    private static func duration(_ string: String) -> Double {
        let value: Double?
        if string.contains(":") {
            let rawParts = string.split(separator: ":", omittingEmptySubsequences: false)
            guard (2...3).contains(rawParts.count) else { return 0 }
            let parts = rawParts.map { Double($0) }
            guard parts.allSatisfy({ $0 != nil }) else { return 0 }
            value = parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
        } else {
            value = Double(string)
        }
        guard let value, value.isFinite, value >= 0 else { return 0 }
        return value
    }
}
