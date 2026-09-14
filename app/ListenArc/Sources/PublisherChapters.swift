import AVFoundation
import Foundation

/// A chapter that came from outside the model: a publisher's feed or the
/// audio file itself.
struct ExternalChapter: Codable, Equatable, Sendable {
    var start: Double
    var title: String
}

enum PublisherChapterError: LocalizedError, Equatable {
    case invalidURL
    case unavailable
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .invalidURL: "The publisher's chapter URL is invalid."
        case .unavailable: "The publisher's chapters could not be loaded."
        case .tooLarge: "The publisher's chapter file is too large."
        }
    }
}

/// Publisher chapters (`podcast:chapters` JSON and Podlove Simple Chapters)
/// and chapters muxed into the audio. Where they exist they are exact and cost
/// no inference, so they take precedence over generated chapters.
enum PublisherChapters {
    static let maximumBytes = 1_000_000
    static let maximumCount = 500

    /// Podcasting 2.0 JSON chapters. Entries marked `"toc": false` are
    /// deliberately hidden from tables of contents and are skipped.
    static func parseJSON(_ data: Data) -> [ExternalChapter] {
        guard data.count <= maximumBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["chapters"] as? [[String: Any]] else { return [] }
        let chapters = items.compactMap { item -> ExternalChapter? in
            if let toc = item["toc"] as? Bool, !toc { return nil }
            guard let start = seconds(item["startTime"]) else { return nil }
            return ExternalChapter(start: start, title: item["title"] as? String ?? "")
        }
        return normalize(chapters)
    }

    /// Podlove `start` is normal play time: `HH:MM:SS.mmm`, `MM:SS`, or plain
    /// seconds. Only the last component may carry a fraction.
    static func parseTime(_ string: String) -> Double? {
        let parts = string.trimmingCharacters(in: .whitespaces)
            .split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for (index, part) in parts.enumerated() {
            guard let value = Double(part), value.isFinite, value >= 0 else { return nil }
            if index < parts.count - 1, value != value.rounded(.down) { return nil }
            total = total * 60 + value
        }
        return total
    }

    /// Sorted, finite, at least a second apart, capped, and titled.
    static func normalize(_ input: [ExternalChapter]) -> [ExternalChapter] {
        var result: [ExternalChapter] = []
        for chapter in input
            .filter({ $0.start.isFinite && $0.start >= 0 })
            .sorted(by: { $0.start < $1.start }) {
            if let last = result.last, chapter.start - last.start < 1 { continue }
            result.append(chapter)
            if result.count == maximumCount { break }
        }
        return result.enumerated().map { index, chapter in
            let title = chapter.title.split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            return ExternalChapter(
                start: chapter.start,
                title: title.isEmpty ? "Chapter \(index + 1)" : String(title.prefix(120)))
        }
    }

    static func encode(_ chapters: [ExternalChapter]) -> Data? {
        let normalized = normalize(chapters)
        guard !normalized.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(normalized)
    }

    static func decode(_ data: Data?) -> [ExternalChapter] {
        guard let data,
              let chapters = try? JSONDecoder().decode([ExternalChapter].self, from: data)
        else { return [] }
        return normalize(chapters)
    }

    /// Bounded fetch of a JSON chapter file: HTTP(S) only, ten seconds, and
    /// at most `maximumBytes`, stopping as soon as the cap is passed.
    static func fetch(_ url: URL, session: URLSession = .shared) async throws -> [ExternalChapter] {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else {
            throw PublisherChapterError.invalidURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue(
            "ListenArc/1.0 (podcast app; https://listenarc.app)",
            forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw PublisherChapterError.unavailable
        }
        if response.expectedContentLength > Int64(maximumBytes) {
            throw PublisherChapterError.tooLarge
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > maximumBytes { throw PublisherChapterError.tooLarge }
        }
        return parseJSON(data)
    }

    /// Chapters muxed into the downloaded file: MP4/M4A chapter tracks, and
    /// whatever else AVFoundation exposes.
    static func embedded(in url: URL) async -> [ExternalChapter] {
        let asset = AVURLAsset(url: url)
        guard let groups = try? await asset.loadChapterMetadataGroups(
            bestMatchingPreferredLanguages: Locale.preferredLanguages) else { return [] }
        var chapters: [ExternalChapter] = []
        for group in groups {
            var title = ""
            if let item = AVMetadataItem.metadataItems(
                from: group.items, filteredByIdentifier: .commonIdentifierTitle).first,
               let value = try? await item.load(.stringValue) {
                title = value
            }
            chapters.append(ExternalChapter(start: group.timeRange.start.seconds, title: title))
        }
        return normalize(chapters)
    }

    private static func seconds(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            // JSON booleans also arrive as NSNumber; a boolean is not a time.
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return number.doubleValue
        case let string as String:
            return Double(string.trimmingCharacters(in: .whitespaces))
        default:
            return nil
        }
    }
}
