import Foundation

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
    static func fetch(
        _ urlString: String,
        session: URLSession = .shared,
        timeout: TimeInterval = 10
    ) async throws -> ParsedFeed? {
        switch try await fetch(
            urlString, validators: .init(), session: session, timeout: timeout) {
        case .modified(let feed, _):
            return feed
        case .notModified:
            return nil
        }
    }

    /// Fetches a feed with publisher cache validators. A 304 skips XML parsing
    /// and SwiftData work in the refresh owner.
    static func fetch(
        _ urlString: String,
        validators: FeedValidators,
        session: URLSession = .shared,
        timeout: TimeInterval = 10
    ) async throws -> FeedFetchResult {
        return try await Diagnostics.withAsyncOperation("feed.fetch_operation") {
        Diagnostics.emit("feed.fetch", outcome: "started", fields: ["feed_ref": DiagnosticRecorder.shared.reference(urlString), "timeout_seconds": "\(timeout)"])
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else {
            throw FeedServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = max(1, timeout)
        request.setValue(
            "ListenArc/1.0 (podcast app; https://listenarc.app)",
            forHTTPHeaderField: "User-Agent")
        if let eTag = validators.eTag {
            request.setValue(eTag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = validators.lastModified {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        if validators != FeedValidators() {
            // URLSession can otherwise satisfy this from its cache as a
            // synthetic 200, hiding the publisher's 304 from this boundary.
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }

        let data: Data
        let response: URLResponse
        do {
            try Task.checkCancellation()
            (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            Diagnostics.emit("feed.transport", outcome: "failed", error: error)
            throw FeedServiceError.unavailable
        }
        guard let http = response as? HTTPURLResponse else {
            throw FeedServiceError.unavailable
        }
        let responseValidators = FeedValidators(
            eTag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"))
        Diagnostics.emit("feed.response", fields: ["status": "\(http.statusCode)", "bytes": "\(data.count)"])
        if http.statusCode == 304 {
            return .notModified(FeedValidators(
                eTag: responseValidators.eTag ?? validators.eTag,
                lastModified: responseValidators.lastModified
                    ?? validators.lastModified))
        }
        guard (200..<300).contains(http.statusCode) else {
            throw FeedServiceError.httpStatus(http.statusCode)
        }

        // Relative enclosures, artwork and chapter links belong to the final
        // document location after redirects, not the subscription's old URL.
        let documentURL = http.url ?? url
        let parsed = try await withThrowingTaskGroup(
            of: ParsedFeed?.self, returning: ParsedFeed?.self
        ) { group in
            group.addTask(priority: .utility) {
                try Task.checkCancellation()
                let parsed = FeedParser.parse(data, baseURL: documentURL)
                try Task.checkCancellation()
                return parsed
            }
            return try await group.next() ?? nil
        }
        guard let parsed else {
            Diagnostics.emit("feed.parse", outcome: "failed", fields: ["reason": "invalid_feed"])
            throw FeedServiceError.invalidFeed
        }
        Diagnostics.emit("feed.fetch", outcome: "succeeded", fields: ["items": "\(parsed.items.count)"])
        return .modified(parsed, responseValidators)
        }
    }
}

enum FeedServiceError: LocalizedError, Equatable {
    case invalidURL
    case unavailable
    case httpStatus(Int)
    case invalidFeed

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            "The podcast feed URL is invalid."
        case .unavailable:
            "The podcast feed is unavailable."
        case .httpStatus(let status):
            "The podcast feed returned HTTP \(status)."
        case .invalidFeed:
            "The server response was not a podcast feed."
        }
    }
}
