import Foundation

struct SearchResult: Identifiable, Sendable, Hashable {
    var id: String { feedURL }
    let title: String
    let author: String
    let feedURL: String
    let artworkURL: String?
}

enum PodcastSearch {
    static func search(
        _ term: String, session: URLSession = .shared
    ) async throws -> [SearchResult] {
        guard var components = URLComponents(
            string: "https://itunes.apple.com/search") else {
            throw PodcastDiscoveryError.invalidRequest
        }
        components.queryItems = [
            .init(name: "term", value: term),
            .init(name: "entity", value: "podcast"),
            .init(name: "limit", value: "40")
        ]
        guard let url = components.url else {
            throw PodcastDiscoveryError.invalidRequest
        }
        return try parse(await request(url, session: session))
    }

    static func top(
        limit: Int = 24, session: URLSession = .shared
    ) async throws -> [SearchResult] {
        guard let components = URLComponents(
            string: "https://itunes.apple.com/us/rss/toppodcasts/limit=\(limit)/json"),
              let url = components.url else {
            throw PodcastDiscoveryError.invalidRequest
        }
        let data = try await request(url, session: session)
        let root = try jsonObject(data)
        guard let feed = root["feed"] as? [String: Any],
              let entries = feed["entry"] as? [[String: Any]] else {
            throw PodcastDiscoveryError.malformedResponse
        }
        // The chart feed gives IDs, not RSS URLs; resolve them in one lookup.
        let ids: [String] = entries.compactMap {
            (($0["id"] as? [String: Any])?["attributes"]
                as? [String: Any])?["im:id"] as? String
        }
        guard !ids.isEmpty else { return [] }
        return try await lookup(ids: ids, session: session)
    }

    static func lookup(
        ids: [String], session: URLSession = .shared
    ) async throws -> [SearchResult] {
        guard var components = URLComponents(
            string: "https://itunes.apple.com/lookup") else {
            throw PodcastDiscoveryError.invalidRequest
        }
        components.queryItems = [
            .init(name: "id", value: ids.joined(separator: ",")),
            .init(name: "entity", value: "podcast")
        ]
        guard let url = components.url else {
            throw PodcastDiscoveryError.invalidRequest
        }
        return try parse(await request(url, session: session))
    }

    static func parse(_ data: Data) throws -> [SearchResult] {
        let root = try jsonObject(data)
        guard let results = root["results"] as? [[String: Any]] else {
            throw PodcastDiscoveryError.malformedResponse
        }
        return results.compactMap { item in
            guard let feedURL = item["feedUrl"] as? String,
                  let title = item["collectionName"] as? String else {
                return nil
            }
            return SearchResult(
                title: title,
                author: item["artistName"] as? String ?? "",
                feedURL: feedURL,
                artworkURL: item["artworkUrl600"] as? String
                    ?? item["artworkUrl100"] as? String)
        }
    }

    private static func request(
        _ url: URL, session: URLSession
    ) async throws -> Data {
        return try await Diagnostics.withAsyncOperation("discovery.operation") {
        Diagnostics.emit("discovery.request", outcome: "started")
        do {
            try Task.checkCancellation()
            let (data, response) = try await session.data(from: url)
            Diagnostics.emit("discovery.response", fields: ["bytes": "\(data.count)", "status": "\((response as? HTTPURLResponse)?.statusCode ?? 0)"])
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else {
                throw PodcastDiscoveryError.unavailable
            }
            guard (200..<300).contains(http.statusCode) else {
                throw PodcastDiscoveryError.httpStatus(http.statusCode)
            }
            return data
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as PodcastDiscoveryError {
            throw error
        } catch {
            Diagnostics.emit("discovery.request", outcome: "failed", error: error)
            throw PodcastDiscoveryError.unavailable
        }
        }
    }

    private static func jsonObject(_ data: Data) throws -> [String: Any] {
        do {
            guard let root = try JSONSerialization.jsonObject(with: data)
                    as? [String: Any] else {
                throw PodcastDiscoveryError.malformedResponse
            }
            return root
        } catch let error as PodcastDiscoveryError {
            throw error
        } catch {
            throw PodcastDiscoveryError.malformedResponse
        }
    }
}

enum PodcastDiscoveryError: LocalizedError, Equatable {
    case invalidRequest
    case unavailable
    case httpStatus(Int)
    case malformedResponse

    var errorDescription: String? {
        switch self {
        case .invalidRequest: "The podcast search request is invalid."
        case .unavailable: "The podcast search service is unavailable."
        case .httpStatus(let status):
            "The podcast search service returned HTTP \(status)."
        case .malformedResponse:
            "The podcast search service returned malformed data."
        }
    }
}
