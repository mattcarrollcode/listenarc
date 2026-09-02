import Foundation
import SwiftData

enum ProcessingState: Int, Codable, Sendable {
    // Raw values are durable SwiftData state. Keep the shipped cases fixed and
    // append paused so an existing library cannot reinterpret `ready` or
    // `failed` after the lightweight migration.
    case none = 0
    case queued = 1
    case downloading = 2
    case transcribing = 3
    case analyzing = 4
    case ready = 5
    case failed = 6
    case paused = 7
}

enum SegmentSource: Int, Codable, Sendable { case detector = 0, user, model = 2 }
enum UserOverride: Int, Codable, Sendable { case none = 0, notAnAd, adjusted }

enum AdModelSettings {
    static let skipModelBlocksKey = "skipModelBlocks"
    private static let skipModelBlocksStore = LockedPreference<Bool>(
        boolKey: skipModelBlocksKey)

    /// Must run before anything reads the key — `LockedPreference` snapshots it
    /// once, and `AppModel` mirrors that snapshot for SwiftUI to observe.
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
    static let transcriptChapterIndexExpandedKey = "transcriptChapterIndexExpanded"
    static let addToQueueTopKey = "addToQueueTop"

    /// Register the product defaults before any model or view reads them.
    ///
    /// Queue preparation defaults on because the queue promises preparation.
    /// The charging requirement defaults *off*: it maps to
    /// `BGProcessingTaskRequest.requiresExternalPower`, and iOS already runs
    /// these tasks only when the device is idle and has power to spare.
    /// Requiring external power on top of that meant a person who never plugs
    /// in overnight got no background preparation at all — the queue simply
    /// never advanced until they opened the app. The setting stays for people
    /// who do want to hold bulk work back to charging time.
    static func register(_ defaults: UserDefaults = .standard) {
        AdModelSettings.registerDefaults(defaults)
        defaults.register(defaults: [
            autoPrepareQueuedEpisodesKey: true,
            prepareOnlyWhileChargingKey: false,
            // Newly queued episodes go to the top. The queue is a "play this
            // next" list far more often than a backlog, and an episode added
            // to the bottom of a long queue is one the person will not reach
            // for days. The setting exists for people who use it the other way.
            addToQueueTopKey: true
        ])
    }
}

/// `activeAdSegments` is read while constructing transcript snapshots and on
/// playback paths. Keep the preference lookup out of those per-segment loops.
final class LockedPreference<Value>: @unchecked Sendable {
    private let key: String
    private let lock = NSLock()
    private let save: @Sendable (Value, UserDefaults, String) -> Void
    private var cachedValue: Value

    init(key: String,
         load: @Sendable (UserDefaults, String) -> Value,
         save: @escaping @Sendable (Value, UserDefaults, String) -> Void) {
        self.key = key
        self.save = save
        cachedValue = load(.standard, key)
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return cachedValue
        }
        set {
            lock.lock()
            cachedValue = newValue
            lock.unlock()
            save(newValue, .standard, key)
        }
    }
}

extension LockedPreference where Value == Bool {
    convenience init(boolKey key: String) {
        self.init(
            key: key,
            load: { $0.bool(forKey: $1) },
            save: { $1.set($0, forKey: $2) })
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
    // Optional so failure bookkeeping stays a lightweight migration. A library
    // created before these existed reads as "never failed", which is the right
    // starting point for an episode automation had already given up on.
    var lastFailedAt: Date?
    var preparationFailureCount: Int?
    // Optional, nil-defaulted checkpoints and intent keep existing libraries
    // lightweight-migratable. A nil checkpoint means transcriptJSON, when
    // present, is complete; a non-nil value makes it explicitly resumable.
    var transcriptCompleteThrough: Double?
    var preparationRequestedAt: Date?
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

    /// The durable download record used by list and status UI. Reconciliation
    /// keeps this field aligned with the audio directory; callers that are
    /// about to open the file use `verifiedLocalURL` for the one necessary
    /// filesystem check.
    var localURL: URL? {
        guard let localFileName else { return nil }
        return URL.documentsDirectory.appending(path: "audio/\(localFileName)")
    }
    var verifiedLocalURL: URL? {
        guard let localURL,
              FileManager.default.fileExists(atPath: localURL.path) else { return nil }
        return localURL
    }
    var isDownloaded: Bool { localFileName != nil }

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
        self.transcriptCompleteThrough = nil
        self.preparationRequestedAt = nil
    }

    /// A durable played flag wins once it has been set. The position fallback
    /// keeps feed ordering correct even before the next checkpoint backfills
    /// older listening history.
    var isCompleted: Bool {
        isPlayed || (duration > 0 && playPosition >= Self.completionFraction * duration)
    }

    static let completionFraction = 0.9
    static let restartFraction = 0.95

    /// Base wait before automation retries a failed preparation, doubling per
    /// consecutive failure up to `maxPreparationRetryDelay`.
    static let preparationRetryDelay: TimeInterval = 30 * 60
    static let maxPreparationRetryDelay: TimeInterval = 12 * 60 * 60
    /// Consecutive failures after which automation stops retrying on its own.
    /// Reaching this means the episode is broken in a way waiting will not fix
    /// — a dead enclosure URL, usually — and the person can still force a run
    /// from the episode screen.
    static let maxPreparationFailures = 8

    /// Whether automated preparation should pick this episode up.
    ///
    /// `.failed` used to be terminal: every automated path excluded it, so one
    /// transient error — a dropped connection, a speech asset still
    /// installing, a background stage that ran out of time — removed the
    /// episode from the queue, the feed rules, and every background pass for
    /// good. Failures now expire.
    func needsPreparation(now: Date = .now) -> Bool {
        guard !enclosureURL.isEmpty, !isCompleted, processing != .ready else {
            return false
        }
        guard processing == .failed else { return true }
        let failures = preparationFailureCount ?? 1
        guard failures < Self.maxPreparationFailures else { return false }
        guard let lastFailedAt else { return true }
        let backoff = min(
            Self.maxPreparationRetryDelay,
            Self.preparationRetryDelay * pow(2, Double(failures - 1)))
        return now.timeIntervalSince(lastFailedAt) >= backoff
    }

    /// Clear failure bookkeeping once a run gets somewhere. Called when a
    /// stage completes, so a long episode that fails late does not carry the
    /// backoff from an unrelated earlier failure.
    func clearPreparationFailures() {
        guard lastFailedAt != nil || preparationFailureCount != nil else { return }
        lastFailedAt = nil
        preparationFailureCount = nil
    }

    func recordPreparationFailure(now: Date = .now) {
        lastFailedAt = now
        preparationFailureCount = (preparationFailureCount ?? 0) + 1
    }
}

@Model final class AdSegment {
    var start: Double
    var end: Double
    var evidence: [String]
    var sourceRaw: Int
    var overrideRaw: Int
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

    init(start: Double, end: Double, evidence: [String] = [],
         source: SegmentSource = .detector) {
        self.start = start
        self.end = end
        self.evidence = evidence
        self.sourceRaw = source.rawValue
        self.overrideRaw = UserOverride.none.rawValue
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
    }
}

/// One line of a transcript. Stored as JSON on the episode rather than as
/// rows: we never query it relationally and it keeps the store small.
struct TranscriptSegment: Codable, Sendable, Hashable {
    var start: Double
    var end: Double
    var text: String

    static func encode(_ segments: [TranscriptSegment]) throws -> Data {
        let encoder = JSONEncoder()
        // Checkpointed and uninterrupted runs must produce identical durable
        // bytes, not merely equivalent decoded values. Stable key ordering
        // makes that guarantee independent of encoder dictionary iteration.
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(segments)
    }
}
