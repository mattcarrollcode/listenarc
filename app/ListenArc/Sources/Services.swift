import Foundation

// MARK: - Podcast search (iTunes Search API: free, no auth)

struct SearchResult: Identifiable, Sendable, Hashable {
    var id: String { feedURL }
    let title: String
    let author: String
    let feedURL: String
    let artworkURL: String?
}

enum PodcastSearch {
    static func search(_ term: String) async throws -> [SearchResult] {
        guard var comps = URLComponents(string: "https://itunes.apple.com/search") else { return [] }
        comps.queryItems = [
            .init(name: "term", value: term),
            .init(name: "entity", value: "podcast"),
            .init(name: "limit", value: "40")
        ]
        guard let url = comps.url else { return [] }
        let (data, _) = try await URLSession.shared.data(from: url)
        return parse(data)
    }

    static func top(limit: Int = 24) async throws -> [SearchResult] {
        guard let components = URLComponents(
            string: "https://itunes.apple.com/us/rss/toppodcasts/limit=\(limit)/json"),
              let url = components.url else { return [] }
        let (data, _) = try await URLSession.shared.data(from: url)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feed = root["feed"] as? [String: Any],
              let entries = feed["entry"] as? [[String: Any]] else { return [] }
        // The chart feed gives IDs, not RSS URLs; resolve via lookup.
        let ids: [String] = entries.compactMap {
            (($0["id"] as? [String: Any])?["attributes"] as? [String: Any])?["im:id"] as? String
        }
        guard !ids.isEmpty else { return [] }
        return try await lookup(ids: ids)
    }

    static func lookup(ids: [String]) async throws -> [SearchResult] {
        guard var comps = URLComponents(string: "https://itunes.apple.com/lookup") else { return [] }
        comps.queryItems = [
            .init(name: "id", value: ids.joined(separator: ",")),
            .init(name: "entity", value: "podcast")
        ]
        guard let url = comps.url else { return [] }
        let (data, _) = try await URLSession.shared.data(from: url)
        return parse(data)
    }

    private static func parse(_ data: Data) -> [SearchResult] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { item in
            guard let feed = item["feedUrl"] as? String,
                  let title = item["collectionName"] as? String else { return nil }
            return SearchResult(
                title: title,
                author: item["artistName"] as? String ?? "",
                feedURL: feed,
                artworkURL: item["artworkUrl600"] as? String
                    ?? item["artworkUrl100"] as? String)
        }
    }
}

// MARK: - RSS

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
}

/// Deliberately forgiving. Real podcast RSS is malformed in endless ways and
/// the rule is: never crash, skip what we can't read.
final class FeedParser: NSObject, XMLParserDelegate {
    private var feed = ParsedFeed()
    private var item: ParsedItem?
    private var buffer = ""
    private var inImage = false

    static func parse(_ data: Data) -> ParsedFeed? {
        let p = FeedParser()
        let parser = XMLParser(data: data)
        parser.delegate = p
        parser.shouldProcessNamespaces = false
        guard parser.parse() else { return p.feed.items.isEmpty ? nil : p.feed }
        return p.feed
    }

    func parser(_ parser: XMLParser, didStartElement el: String, namespaceURI: String?,
                qualifiedName: String?, attributes attrs: [String: String] = [:]) {
        buffer = ""
        switch el {
        case "item": item = ParsedItem()
        case "image": inImage = true
        case "enclosure":
            if attrs["type"]?.hasPrefix("audio") ?? true,
               let url = attrs["url"] {
                item?.enclosureURL = url
                item?.enclosureLength = Int64(attrs["length"] ?? "") ?? 0
            }
        case "itunes:image":
            if let href = attrs["href"] {
                if item != nil {
                    item?.artworkURL = href
                } else if feed.artworkURL == nil {
                    feed.artworkURL = href
                }
            }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { buffer += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        buffer += String(data: CDATABlock, encoding: .utf8) ?? ""
    }

    func parser(_ parser: XMLParser, didEndElement el: String, namespaceURI: String?,
                qualifiedName: String?) {
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { buffer = "" }

        if var current = item {
            switch el {
            case "title": current.title = text
            case "guid": current.guid = text
            case "itunes:subtitle", "description":
                if current.subtitle.isEmpty { current.subtitle = Self.strip(text) }
            case "pubDate": current.pubDate = Self.date(text) ?? current.pubDate
            case "itunes:duration": current.duration = Self.duration(text)
            case "item":
                if current.guid.isEmpty { current.guid = current.enclosureURL }
                if !current.enclosureURL.isEmpty, !current.guid.isEmpty {
                    if feed.artworkURL == nil { feed.artworkURL = current.artworkURL }
                    feed.items.append(current)
                }
                item = nil
                return
            default: break
            }
            item = current
            return
        }

        switch el {
        case "title" where feed.title.isEmpty && !inImage: feed.title = text
        case "itunes:author" where feed.author.isEmpty: feed.author = text
        case "description" where feed.summary.isEmpty: feed.summary = Self.strip(text)
        case "url" where inImage && feed.artworkURL == nil: feed.artworkURL = text
        case "image": inImage = false
        default: break
        }
    }

    private static func strip(_ s: String) -> String {
        s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let formatters: [DateFormatter] = {
        ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm:ss zzz",
         "yyyy-MM-dd'T'HH:mm:ssZ", "EEE, dd MMM yyyy HH:mm Z"].map {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = $0
            return f
        }
    }()

    private static func date(_ s: String) -> Date? {
        for f in formatters { if let d = f.date(from: s) { return d } }
        return nil
    }

    private static func duration(_ s: String) -> Double {
        if s.contains(":") {
            let parts = s.split(separator: ":").compactMap { Double($0) }
            return parts.reduce(0) { $0 * 60 + $1 }
        }
        return Double(s) ?? 0
    }
}

struct FeedValidators: Sendable, Equatable {
    var eTag: String?
    var lastModified: String?
}

enum FeedFetchResult: Sendable {
    case modified(ParsedFeed, FeedValidators)
    case notModified(FeedValidators)
}

enum FeedService {
    /// Compatibility entry point for search, OPML import, and explicit pulls.
    static func fetch(_ urlString: String,
                      session: URLSession = .shared,
                      timeout: TimeInterval = 10) async throws -> ParsedFeed? {
        switch try await fetch(urlString, validators: .init(), session: session,
                               timeout: timeout) {
        case .modified(let feed, _): return feed
        case .notModified: return nil
        }
    }

    /// Fetch a feed using the publisher's cache validators. A 304 deliberately
    /// skips XML parsing and all SwiftData writes; this is the main battery and
    /// publisher-bandwidth lever for periodic refreshes.
    static func fetch(_ urlString: String,
                      validators: FeedValidators,
                      session: URLSession = .shared,
                      timeout: TimeInterval = 10) async throws -> FeedFetchResult {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = max(1, timeout)
        request.setValue("ListenArc/1.0 (podcast app; https://listenarc.app)",
                         forHTTPHeaderField: "User-Agent")
        if let eTag = validators.eTag {
            request.setValue(eTag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = validators.lastModified {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        if validators != FeedValidators() {
            // We own revalidation here. Left on the default policy, URLSession
            // answers a matching cache entry itself and hands back a synthetic
            // 200, so the origin's 304 never reaches this code and the battery
            // saving the validators exist for silently never happens.
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        let responseValidators = FeedValidators(
            eTag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"))
        if http.statusCode == 304 {
            return .notModified(FeedValidators(
                eTag: responseValidators.eTag ?? validators.eTag,
                lastModified: responseValidators.lastModified
                    ?? validators.lastModified))
        }
        guard (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let parsed = await Task.detached(priority: .utility) {
            FeedParser.parse(data)
        }.value
        guard let parsed else {
            throw FeedServiceError.invalidFeed
        }
        return .modified(parsed, responseValidators)
    }
}

enum FeedServiceError: LocalizedError {
    case invalidFeed

    var errorDescription: String? { "The server response was not a podcast feed." }
}

// MARK: - Downloads

// Downloads now go through `BackgroundDownloader` (Sources/BackgroundWork.swift)
// so they survive app suspension and termination.
