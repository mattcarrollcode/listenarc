import Foundation
import SwiftData

enum ProcessingState: Int, Codable, Sendable {
    case none = 0, queued, downloading, transcribing, analyzing, ready, failed

    var label: String {
        switch self {
        case .none: return ""
        case .queued: return "Queued"
        case .downloading: return "Downloading"
        case .transcribing: return "Transcribing"
        case .analyzing: return "Finding ads"
        case .ready: return "Ready"
        case .failed: return "Failed"
        }
    }
    var isWorking: Bool {
        switch self {
        case .downloading, .transcribing, .analyzing, .queued: return true
        default: return false
        }
    }
}

enum SegmentSource: Int, Codable, Sendable { case detector = 0, user, model = 2 }
enum UserOverride: Int, Codable, Sendable { case none = 0, notAnAd, adjusted }

enum AdModelSettings {
    static let skipModelBlocksKey = "skipModelBlocks"
    private static let skipModelBlocksStore = CachedUserDefaultBool(
        key: skipModelBlocksKey)

    /// Must run before anything reads the key — `CachedUserDefaultBool` snapshots
    /// it once, and `@AppStorage` resolves against the same registration domain.
    static func registerDefaults(_ defaults: UserDefaults = .standard) {
        defaults.register(defaults: [skipModelBlocksKey: true])
    }

    static var skipModelBlocks: Bool {
        get { skipModelBlocksStore.value }
        set { skipModelBlocksStore.value = newValue }
    }
}

enum AppDefaults {
    static let autoPrepareQueuedEpisodesKey = "autoPrepareQueuedEpisodes"
    static let prepareOnlyWhileChargingKey = "prepareOnlyWhileCharging"

    /// Register the product defaults before any model or view reads them.
    /// Queue preparation defaults on because the queue promises preparation;
    /// sustained bulk processing remains battery-conservative by default.
    static func register(_ defaults: UserDefaults = .standard) {
        AdModelSettings.registerDefaults(defaults)
        defaults.register(defaults: [
            autoPrepareQueuedEpisodesKey: true,
            prepareOnlyWhileChargingKey: true
        ])
    }
}

/// `activeAdSegments` is read while constructing transcript snapshots and on
/// playback paths. Keep the preference lookup out of those per-segment loops.
private final class CachedUserDefaultBool: @unchecked Sendable {
    private let key: String
    private let lock = NSLock()
    private var cachedValue: Bool

    init(key: String) {
        self.key = key
        cachedValue = UserDefaults.standard.bool(forKey: key)
    }

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return cachedValue
        }
        set {
            lock.lock()
            cachedValue = newValue
            lock.unlock()
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }
}

@Model final class Podcast {
    @Attribute(.unique) var feedURL: String
    var title: String
    var author: String
    var artworkURL: String?
    var summary: String
    var addedAt: Date
    var lastRefreshedAt: Date?
    // Optional validators keep this a lightweight migration for existing
    // libraries and make routine refreshes a cheap conditional request.
    var feedETag: String?
    var feedLastModified: String?
    var playbackRate: Double?
    var autoDownload: Bool
    // Optional so these preferences remain lightweight migrations for
    // libraries created before per-podcast automation existed.
    var autoQueueNewEpisodes: Bool?
    var autoPrepareEpisodeCount: Int?
    @Relationship(deleteRule: .cascade, inverse: \Episode.podcast)
    var episodes: [Episode] = []

    init(feedURL: String, title: String, author: String = "",
         artworkURL: String? = nil, summary: String = "") {
        self.feedURL = feedURL
        self.title = title
        self.author = author
        self.artworkURL = artworkURL
        self.summary = summary
        self.addedAt = .now
        self.lastRefreshedAt = nil
        self.feedETag = nil
        self.feedLastModified = nil
        self.autoDownload = false
        self.autoQueueNewEpisodes = nil
        self.autoPrepareEpisodeCount = nil
    }

    var queuesNewEpisodes: Bool { autoQueueNewEpisodes ?? false }
    var preparesLatestCount: Int { max(0, autoPrepareEpisodeCount ?? 0) }
}

@Model final class Episode {
    @Attribute(.unique) var guid: String
    var title: String
    var subtitle: String
    var pubDate: Date
    var duration: Double
    var enclosureURL: String
    // Optional so adding this RSS hint remains a lightweight migration for
    // libraries created before the field existed.
    var enclosureLength: Int64?
    var localFileName: String?
    var playPosition: Double
    var isPlayed: Bool
    var playedAt: Date?
    var addedToQueueAt: Date?
    var processingRaw: Int
    var transcriptJSON: Data?
    var podcast: Podcast?

    @Relationship(deleteRule: .cascade, inverse: \AdSegment.episode)
    var adSegments: [AdSegment] = []
    @Relationship(deleteRule: .cascade, inverse: \Chapter.episode)
    var chapters: [Chapter] = []
    @Relationship(deleteRule: .cascade, inverse: \Annotation.episode)
    var annotations: [Annotation] = []

    var processing: ProcessingState {
        get { ProcessingState(rawValue: processingRaw) ?? .none }
        set { processingRaw = newValue.rawValue }
    }

    var localURL: URL? {
        guard let localFileName else { return nil }
        let url = URL.documentsDirectory.appending(path: "audio/\(localFileName)")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    var isDownloaded: Bool { localURL != nil }

    /// Ad segments the player should actually skip. Model-only rows have
    /// already been admitted or rejected by the engine at detection time;
    /// keeping the live filter to the durable user override means playback,
    /// transcript snapshots, and exports all agree on the same result.
    var activeAdSegments: [AdSegment] {
        adSegments
            .filter { $0.override != .notAnAd }
            .sorted { $0.start < $1.start }
    }

    init(guid: String, title: String, subtitle: String = "", pubDate: Date,
         duration: Double, enclosureURL: String, enclosureLength: Int64 = 0) {
        self.guid = guid
        self.title = title
        self.subtitle = subtitle
        self.pubDate = pubDate
        self.duration = duration
        self.enclosureURL = enclosureURL
        self.enclosureLength = enclosureLength
        self.playPosition = 0
        self.isPlayed = false
        self.playedAt = nil
        self.processingRaw = ProcessingState.none.rawValue
    }

    /// A durable played flag wins once it has been set. The position fallback
    /// keeps feed ordering correct even before the next checkpoint backfills
    /// older listening history.
    var isCompleted: Bool {
        isPlayed || (duration > 0 && playPosition >= 0.9 * duration)
    }
}

@Model final class AdSegment {
    var start: Double
    var end: Double
    var confidence: Int
    var evidence: [String]
    var sourceRaw: Int
    var overrideRaw: Int
    var detectorVersion: String
    var episode: Episode?

    var source: SegmentSource {
        get { SegmentSource(rawValue: sourceRaw) ?? .detector }
        set { sourceRaw = newValue.rawValue }
    }
    var override: UserOverride {
        get { UserOverride(rawValue: overrideRaw) ?? .none }
        set { overrideRaw = newValue.rawValue }
    }
    var duration: Double { max(0, end - start) }

    init(start: Double, end: Double, confidence: Int = 100,
         evidence: [String] = [], source: SegmentSource = .detector,
         detectorVersion: String = AdDetector.version) {
        self.start = start
        self.end = end
        self.confidence = confidence
        self.evidence = evidence
        self.sourceRaw = source.rawValue
        self.overrideRaw = UserOverride.none.rawValue
        self.detectorVersion = detectorVersion
    }
}

@Model final class Chapter {
    var start: Double
    var title: String
    var episode: Episode?
    init(start: Double, title: String) {
        self.start = start
        self.title = title
    }
}

/// User ground truth. Deliberately separate from `AdSegment` so it survives
/// reprocessing when the detector version changes (plans/MVP.md §5).
@Model final class Annotation {
    var start: Double
    var end: Double
    var kind: String          // missed_ad | not_an_ad | boundary_adjust
    var category: String      // host_read | programmatic | promo | unknown
    var sourceKind: String    // quickMark | transcriptSelection
    var needsReview: Bool
    var createdAt: Date
    var detectorVersion: String
    var episode: Episode?

    init(start: Double, end: Double, kind: String, category: String = "unknown",
         sourceKind: String = "transcriptSelection", needsReview: Bool = false) {
        self.start = start
        self.end = end
        self.kind = kind
        self.category = category
        self.sourceKind = sourceKind
        self.needsReview = needsReview
        self.createdAt = .now
        self.detectorVersion = AdDetector.version
    }
}

@Model final class Playlist {
    var name: String
    var createdAt: Date
    var episodeGUIDs: [String]
    init(name: String, episodeGUIDs: [String] = []) {
        self.name = name
        self.createdAt = .now
        self.episodeGUIDs = episodeGUIDs
    }
}

/// One line of a transcript. Stored as JSON on the episode rather than as
/// rows: we never query it relationally and it keeps the store small.
struct TranscriptSegment: Codable, Sendable, Hashable {
    var start: Double
    var end: Double
    var text: String
}
