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
        let url = URL(string: "https://itunes.apple.com/us/rss/toppodcasts/limit=\(limit)/json")!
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
}

/// Deliberately forgiving. Real podcast RSS is malformed in endless ways and
/// the rule is: never crash, skip what we can't read.
final class FeedParser: NSObject, XMLParserDelegate {
    private var feed = ParsedFeed()
    private var item: ParsedItem?
    private var path: [String] = []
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
        path.append(el)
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
                if item != nil { } else if feed.artworkURL == nil { feed.artworkURL = href }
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
        defer { path.removeLast(); buffer = "" }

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

enum FeedService {
    static func fetch(_ urlString: String) async throws -> ParsedFeed? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("ListenArc/1.0 (podcast app; https://listenarc.app)",
                         forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: request)
        return FeedParser.parse(data)
    }
}

// MARK: - Downloads

actor DownloadService {
    static let shared = DownloadService()
    private var active: Set<String> = []

    static var audioDirectory: URL {
        let dir = URL.documentsDirectory.appending(path: "audio")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func isDownloading(_ guid: String) -> Bool { active.contains(guid) }

    /// Returns the local filename on success.
    func download(guid: String, from urlString: String,
                  progress: @Sendable @escaping (Int64, Int64) -> Void) async throws -> String {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        active.insert(guid)
        defer { active.remove(guid) }

        let ext = url.pathExtension.isEmpty ? "mp3" : url.pathExtension
        let name = "\(Self.safeName(guid)).\(ext)"
        let dest = Self.audioDirectory.appending(path: name)
        if FileManager.default.fileExists(atPath: dest.path) {
            let size = (try? FileManager.default
                .attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
            progress(size, size)
            return name
        }

        let (bytes, response) = try await URLSession.shared.bytes(from: url)
        let total = response.expectedContentLength
        var data = Data()
        if total > 0 { data.reserveCapacity(Int(total)) }
        var lastReport = Date.distantPast
        for try await byte in bytes {
            data.append(byte)
            if Date().timeIntervalSince(lastReport) > 0.15 {
                lastReport = Date()
                progress(Int64(data.count), total)
            }
        }
        try data.write(to: dest)
        progress(Int64(data.count), Int64(data.count))
        return name
    }

    static func safeName(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics
        let scalars = s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return String(String(scalars).suffix(80))
    }
}
