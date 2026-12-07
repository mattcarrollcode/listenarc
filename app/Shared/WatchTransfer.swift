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
        /// `ChapterKind` raw value; optional so older builds decode.
        var type: Int? = nil
    }

    var id: String
    var title: String
    var show: String
    var duration: Double
    var published: Date
    /// What the iPhone would skip in this file: its ads, and chapters of
    /// the types skipped for this episode.
    var ads: [Ad]
    var chapters: [Chapter]
    var position: Double
    var played: Bool
    /// Managed by the Queue, and removed when it leaves the queue.
    var managed: Bool
    var fileName: String
    /// Small artwork thumbnail travels with the audio and remains available offline.
    /// Optional so existing Watch libraries and older companion apps still decode.
    var artworkData: Data? = nil
    var assetIdentity: String? = nil
    var playback: PlaybackHandoff? = nil
    var selection: Double? = nil
    var metadataVersion: WatchFieldVersion? = nil
    var adsVersion: WatchFieldVersion? = nil
    var artworkVersion: WatchFieldVersion? = nil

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
        && !fileName.contains("\0") && (selection == nil || (selection!.isFinite && selection! >= 0))
        && (metadataVersion?.isValid ?? true) && (adsVersion?.isValid ?? true) && (artworkVersion?.isValid ?? true)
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

/// A queued correction can arrive after replacement audio. Bind the message
/// itself to the analyzed recording so delivery order cannot change skip times
/// on another recording of the same episode.
struct WatchAdCorrection: Codable, Equatable, Sendable {
    var episodeID: String
    var assetIdentity: String
    var ads: [WatchEpisode.Ad]
    /// The chapters now, when they changed since the episode was sent (titles
    /// are written after an episode can already be on the watch). Nil from
    /// older builds, and when only the ads changed.
    var chapters: [WatchEpisode.Chapter]? = nil

    func applying(to episode: WatchEpisode) -> WatchEpisode? {
        guard episode.id == episodeID, !assetIdentity.isEmpty,
              episode.assetIdentity == assetIdentity,
              ads.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }),
              (chapters ?? []).allSatisfy({ $0.start.isFinite && $0.start >= 0 }) else { return nil }
        var result = episode
        result.ads = ads
        if let chapters { result.chapters = chapters }
        return result
    }
}

/// Keys for the small messages between the two apps.
enum WatchMessage {
    /// Watch to iPhone, application context: every episode ID on the watch.
    static let libraryKey = "library"
    /// Watch to iPhone, application context: the IDs Queue sync manages.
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
    /// iPhone to Watch: encoded `[WatchAdCorrection]`, bound to exact audio.
    static let boundAdsKey = "adCorrectionsV2"
    /// iPhone to Watch: offline artwork thumbnails for existing downloads.
    static let artworkKey = "artwork"
    /// Watch to iPhone, user info: `[episodeID: ["position": Double, "played": Bool]]`.
    static let playbackKey = "playback"
    /// Watch to iPhone, user info: episode IDs deleted on the watch by hand,
    /// which Queue sync then leaves off it.
    static let deletedKey = "deleted"
}

/// Watch copies are chosen from the Queue, or kept by a playlist.
struct WatchSyncPlan: Equatable, Sendable {
    var send: [String]
    var remove: [String]

    static func make(queue: [(id: String, ready: Bool)], selected: Set<String>,
                     onWatch: Set<String>, sending: Set<String>) -> WatchSyncPlan {
        let queued = Set(queue.map(\.id))
        return WatchSyncPlan(
            send: queue.filter { $0.ready && selected.contains($0.id)
                && !onWatch.contains($0.id) && !sending.contains($0.id) }.map(\.id),
            remove: onWatch.union(sending).subtracting(queued).sorted())
    }
}
