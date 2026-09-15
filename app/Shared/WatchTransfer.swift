import Foundation
import CryptoKit

/// An episode on Apple Watch. It travels as the metadata of its audio file's
/// transfer, and the watch keeps it in its library.
///
/// The watch plays the exact file the iPhone analyzed. With dynamic ad
/// insertion, a fresh download of the same episode can carry different ads at
/// different times, so the ad times below only hold for this file.
struct WatchEpisode: Codable, Equatable, Identifiable, Sendable {
    struct Ad: Codable, Equatable, Sendable {
        var start: Double
        var end: Double
    }

    struct Chapter: Codable, Equatable, Sendable {
        var start: Double
        var title: String
    }

    var id: String
    var title: String
    var show: String
    var duration: Double
    var published: Date
    /// The ads the iPhone would skip in this file.
    var ads: [Ad]
    var chapters: [Chapter]
    var position: Double
    var played: Bool
    /// Sent by Keep Up Next on Apple Watch, and removed when it leaves Up Next.
    var managed: Bool
    var fileName: String

    var adSeconds: Double { ads.reduce(0) { $0 + max(0, $1.end - $1.start) } }

    /// Ads as start, end pairs: the form a correction travels in.
    static func flatten(_ ads: [Ad]) -> [Double] {
        ads.flatMap { [$0.start, $0.end] }
    }

    static func ads(flattened values: [Double]) -> [Ad] {
        stride(from: 0, to: values.count - values.count % 2, by: 2).compactMap {
            let start = values[$0], end = values[$0 + 1]
            guard start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
            return Ad(start: start, end: end)
        }
    }

    static let metadataKey = "episode"

    /// Property-list metadata for `WCSession.transferFile(_:metadata:)`.
    func metadata() -> [String: Any] {
        guard let data = try? PropertyListEncoder().encode(self) else { return [:] }
        return [Self.metadataKey: data]
    }

    /// Publisher GUIDs can share a long prefix or differ only in punctuation.
    /// Hash the entire identity so separate episodes never overwrite each other.
    static func fileName(for id: String, extension pathExtension: String) -> String {
        let digest = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        let suffix = pathExtension.lowercased()
        let safe = !suffix.isEmpty && suffix.count <= 10 && suffix.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0)
        }
        return "\(digest).\(safe ? suffix : "mp3")"
    }

    var isValid: Bool {
        !id.isEmpty && duration.isFinite && duration >= 0 && position.isFinite && position >= 0
        && published.timeIntervalSince1970.isFinite
        && !fileName.isEmpty && fileName != "." && fileName != ".."
        && !fileName.contains("/") && !fileName.contains("\\")
        && ads.allSatisfy { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }
        && chapters.allSatisfy { $0.start.isFinite && $0.start >= 0 }
    }
}

extension WatchEpisode {
    init?(metadata: [String: Any]?) {
        guard let data = metadata?[Self.metadataKey] as? Data,
              let episode = try? PropertyListDecoder().decode(WatchEpisode.self, from: data), episode.isValid
        else { return nil }
        self = episode
    }
}

/// Keys for the small messages between the two apps.
enum WatchMessage {
    /// Watch to iPhone, application context: every episode ID on the watch.
    static let libraryKey = "library"
    /// Watch to iPhone, application context: the IDs Up Next sync manages.
    static let managedKey = "managed"
    /// Watch to iPhone, application context: when it was published. An
    /// identical context isn't delivered, so without it the iPhone wouldn't
    /// hear that a reinstalled watch app is empty again.
    static let publishedKey = "published"
    /// iPhone to watch, user info: episode IDs to delete.
    static let removeKey = "remove"
    /// iPhone to watch, user info: `[episodeID: [start, end, …]]`, the ads
    /// after a correction made since the episode was sent.
    static let adsKey = "ads"
    /// Watch to iPhone, user info: `[episodeID: ["position": Double, "played": Bool]]`.
    static let playbackKey = "playback"
    /// Watch to iPhone, user info: episode IDs deleted on the watch by hand,
    /// which Up Next sync then leaves off it.
    static let deletedKey = "deleted"
}

/// Which episodes Keep Up Next on Apple Watch sends and removes.
struct WatchSyncPlan: Equatable, Sendable {
    var send: [String]
    var remove: [String]

    /// The first `limit` ready episodes in Up Next belong on the watch.
    /// Anything the sync put there that is no longer among them comes off;
    /// episodes sent by hand stay until they are removed by hand.
    static func make(queue: [(id: String, ready: Bool)], onWatch: Set<String>,
                     managed: Set<String>, sending: Set<String>, limit: Int) -> WatchSyncPlan {
        let target = queue.filter(\.ready).prefix(max(0, limit)).map(\.id)
        let wanted = Set(target)
        return WatchSyncPlan(
            send: target.filter { !onWatch.contains($0) && !sending.contains($0) },
            remove: managed.intersection(onWatch).subtracting(wanted).sorted())
    }
}
