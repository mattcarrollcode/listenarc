import AdDetectionCore
import Foundation
import SwiftData

// Queue timestamps can coincide when devices enqueue while offline. Publisher
// identity provides a stable tie-break even when their local UUIDs differ.
extension Episode {
    static func queuePrecedes(_ lhs: Episode, _ rhs: Episode) -> Bool {
        let a = lhs.addedToQueueAt ?? .distantFuture, b = rhs.addedToQueueAt ?? .distantFuture
        if a != b { return a < b }
        let left = (lhs.podcast?.feedURL ?? "") + "\u{1f}" + lhs.guid
        let right = (rhs.podcast?.feedURL ?? "") + "\u{1f}" + rhs.guid
        return left < right
    }
}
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

@Model final class Podcast {
    #Index<Podcast>([\.stableID])
    @Attribute(.unique) var feedURL: String
    /// Stable across publisher feed-URL changes. Optional for lightweight
    /// migration; `LibraryMigration` backfills old stores before work starts.
    var stableID: String?
    /// False for feeds opened to queue individual episodes without following.
    var isFollowed: Bool = true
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
    // Optional so these preferences remain lightweight migrations for
    // libraries created before per-podcast automation existed. An unused
    // `autoDownload` column was removed; dropping an attribute is also a
    // lightweight migration.
    var autoQueueNewEpisodes: Bool?
    var autoPrepareEpisodeCount: Int?
    /// Per-show ad skipping, before skip types. Nil (every existing show)
    /// means on; false reads as "skip nothing" when `skipTypesRaw` is nil.
    var skipsAds: Bool?
    /// `SkipTypes` for this show. Nil follows the app's choice.
    var skipTypesRaw: Int?
    /// Explicit BCP-47 transcription language. Nil means the device locale
    /// with the existing English fallback.
    var transcriptLanguageCode: String?
    @Relationship(deleteRule: .cascade, inverse: \Episode.podcast)
    var episodes: [Episode] = []

    init(feedURL: String, title: String, author: String = "",
         artworkURL: String? = nil, summary: String = "") {
        self.feedURL = feedURL
        self.stableID = UUID().uuidString
        self.title = title
        self.author = author
        self.artworkURL = artworkURL
        self.summary = summary
        self.addedAt = .now
        self.lastRefreshedAt = nil
        self.feedETag = nil
        self.feedLastModified = nil
        self.autoQueueNewEpisodes = nil
        self.autoPrepareEpisodeCount = nil
        self.transcriptLanguageCode = nil
    }

    var queuesNewEpisodes: Bool { autoQueueNewEpisodes ?? false }
    /// The show's own choice, else the app's.
    var skipTypes: SkipTypes {
        get { ownSkipTypes ?? .app }
        set { setSkipTypes(newValue) }
    }
    /// Nil follows the app's choice.
    var ownSkipTypes: SkipTypes? {
        skipTypesRaw.map(SkipTypes.init(rawValue:)) ?? (skipsAds == false ? [] : nil)
    }
    var hasOwnSkipTypes: Bool { ownSkipTypes != nil }
    /// Sets the show's own choice; nil follows the app again.
    func setSkipTypes(_ types: SkipTypes?) {
        skipTypesRaw = types?.rawValue
        skipsAds = nil
    }
    var skipsAdsEnabled: Bool { skipTypes.contains(.ad) }
    var preparesLatestCount: Int { max(0, autoPrepareEpisodeCount ?? 0) }
    var podcastID: String { stableID ?? feedURL }

    @discardableResult
    func ensureStableID() -> String {
        if let stableID, !stableID.isEmpty { return stableID }
        let value = UUID().uuidString
        stableID = value
        return value
    }
}

@Model final class Episode {
    #Index<Episode>([\.internalID], [\.pubDate], [\.addedToQueueAt], [\.processingRaw, \.pubDate])
    /// Publisher GUID retained verbatim for RSS interoperability. It is only
    /// unique within a podcast, not across the library.
    var guid: String
    /// Internal identity for jobs, queue exclusions, notifications, and new
    /// audio filenames. Optional only to migrate pre-identity stores.
    var internalID: String?
    /// Durable feed-scoped deduplication key (`podcast stable ID + GUID`).
    var publisherIdentity: String?
    var title: String
    var subtitle: String
    var pubDate: Date
    var duration: Double
    var enclosureURL: String
    // Optional so adding this RSS hint remains a lightweight migration for
    // libraries created before the field existed.
    var enclosureLength: Int64?
    /// New publisher enclosure held for an explicit download reprocess while
    /// the current audio/transcript remain internally consistent.
    var replacementEnclosureURL: String?
    /// Enclosure represented by `localFileName`; lets feed refresh adopt a new
    /// remote URL without pairing an old transcript with different audio.
    var downloadedEnclosureURL: String?
    /// True after AVFoundation measured the actual asset duration. Feed hints
    /// must never overwrite it.
    var assetDurationMeasured: Bool?
    var localFileName: String?
    /// Digest of the exact local audio, independent of enclosure URL or filename.
    var audioSHA256: String?
    var playPosition: Double
    var isPlayed: Bool
    var playedAt: Date?
    var addedToQueueAt: Date?
    /// Per-episode ad skipping, before skip types. Nil (every existing
    /// episode) follows the show; false reads as "skip nothing".
    var skipsAds: Bool?
    /// `SkipTypes` for this episode alone. Nil follows the show.
    var skipTypesRaw: Int?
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
    var transcriptTimebaseVersion: Int?
    var transcriptCheckpointAsset: String?
    /// AVAudioFile duration of the exact audio the complete transcript was made
    /// from. Unlike `duration` (also written by feeds, the player and sync),
    /// only transcription writes it; timed ad models read it as an input.
    var transcriptAssetDuration: Double?
    var chapterAttemptRevision: String?
    var chapterOutcome: String?
    var chapterRetryAfter: Date?
    var chapterFailureCount: Int?
    var analysisDegradation: String?
    var analysisRetryAfter: Date?
    var analysisRetryCount: Int?
    var preparationRetryNotBefore: Date?
    var preparationRequestedAt: Date?
    /// Set by Prepare now and reprocessing: `PreparationScheduler` tier 2,
    /// above the queue, and durable so a background relaunch keeps the
    /// order. Cleared when the episode is ready. Optional for lightweight
    /// migration.
    var explicitPreparationAt: Date?
    /// Send to Apple Watch was asked for before the episode was prepared;
    /// `WatchSync` sends it once it is. Optional for lightweight migration.
    /// Durable selection for Apple Watch, retained after delivery.
    var watchRequestedAt: Date?
    /// Rejects callbacks from a superseded preparation run.
    var preparationGeneration: String?
    /// Kept out of the episode row (existing stores migrate; older inline
    /// blobs move out when rewritten), so list fetches don't load transcripts.
    @Attribute(.externalStorage) var transcriptJSON: Data?
    var transcriptRevision: String?
    var analysisRevision: String?
    var analysisTranscriptRevision: String?
    var analysisPolicyVersion: String?
    var analysisModelVersion: String?
    var analysisAssetIdentity: String?
    var analysisBuildIdentity: String?
    /// Content hash of the bound model/config/tokenizer/policy release.
    var analysisReleaseIdentity: String?
    var analysisGeneratedAt: Date?
    var chapterInputRevision: String?
    /// Encoded `ChapterLedger`: the model-free input to the current chapter
    /// list, plus the per-chunk checkpoint of an unfinished generation run.
    /// Optional, like every field added after release, so the store migrates
    /// lightweight.
    var chapterLedgerJSON: Data?
    /// `podcast:chapters` JSON URL from the feed. Fetched lazily, only for
    /// episodes someone opens or prepares.
    var publisherChaptersURL: String?
    /// Inline Podlove Simple Chapters from the feed, as encoded
    /// `[ExternalChapter]`.
    var publisherChaptersJSON: Data?
    /// Encoded `StructureRecord`: the structure model's typed chapters for
    /// the current analysis, which titles, publisher chapter types and
    /// skipping read. Optional for lightweight migration.
    var structureJSON: Data?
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
              DownloadStore.isValidCachedFile(localURL) else { return nil }
        return localURL
    }
    var isDownloaded: Bool { localFileName != nil }

    /// Ad segments the player should actually skip. Model-only rows have
    /// already been admitted or rejected by the engine at detection time;
    /// keeping the live filter to the durable user override means playback,
    /// transcript snapshots, and exports all agree on the same result.
    var activeAdCount: Int {
        // Build the identity string once; list rows read this for every row.
        let current = currentAssetIdentity
        guard analysisAssetIdentity == nil || analysisAssetIdentity == current else { return 0 }
        return adSegments.reduce(into: 0) {
            if $1.override != .notAnAd && ($1.assetIdentity == nil || $1.assetIdentity == current) { $0 += 1 }
        }
    }

    var activeAdSegments: [AdSegment] {
        // A newly downloaded/streamed dynamic enclosure may contain different
        // ad timing. Retain the old results, but never skip using a known
        // mismatched asset. Nil remains the legacy compatibility case.
        let current = currentAssetIdentity
        guard analysisAssetIdentity == nil || analysisAssetIdentity == current else { return [] }
        return adSegments
            .filter { $0.override != .notAnAd && ($0.assetIdentity == nil || $0.assetIdentity == current) }
            .sorted { $0.start < $1.start }
    }

    /// Chapter types may be skipped only in the analyzed recording: a
    /// dynamic enclosure can move every chapter.
    var chapterTypesMatchAudio: Bool {
        analysisAssetIdentity == nil || analysisAssetIdentity == currentAssetIdentity
    }

    init(guid: String, title: String, subtitle: String = "", pubDate: Date,
         duration: Double, enclosureURL: String, enclosureLength: Int64 = 0) {
        self.guid = guid
        self.internalID = nil
        self.publisherIdentity = nil
        self.title = title
        self.subtitle = subtitle
        self.pubDate = pubDate
        self.duration = duration
        self.enclosureURL = enclosureURL
        self.enclosureLength = enclosureLength
        self.replacementEnclosureURL = nil
        self.downloadedEnclosureURL = nil
        self.assetDurationMeasured = nil
        self.playPosition = 0
        self.isPlayed = false
        self.playedAt = nil
        self.processingRaw = ProcessingState.none.rawValue
        self.transcriptCompleteThrough = nil
        self.preparationRequestedAt = nil
        self.preparationGeneration = nil
        self.transcriptRevision = nil
        self.analysisRevision = nil
        self.analysisTranscriptRevision = nil
        self.analysisPolicyVersion = nil
        self.analysisModelVersion = nil
        self.analysisAssetIdentity = nil
        self.analysisBuildIdentity = nil
        self.analysisReleaseIdentity = nil
        self.analysisGeneratedAt = nil
        self.chapterInputRevision = nil
    }

    /// Compatibility fallback keeps un-migrated standalone/test rows usable;
    /// subscribed episodes are assigned a UUID before they are committed.
    var episodeID: String { internalID ?? guid }

    @discardableResult
    func ensureIdentity(podcast: Podcast? = nil) -> String {
        if internalID?.isEmpty != false { internalID = UUID().uuidString }
        if let podcast = podcast ?? self.podcast {
            let publisher = Self.publisherKey(podcastID: podcast.ensureStableID(), guid: guid)
            if publisherIdentity != publisher { publisherIdentity = publisher }
        }
        return internalID ?? guid
    }

    static func publisherKey(podcastID: String, guid: String) -> String {
        "\(podcastID)\u{1f}\(guid)"
    }

    var artifactState: EpisodeArtifactState {
        EpisodeArtifactState(
            hasAudio: localFileName != nil,
            transcriptComplete: hasCompatibleCompleteTranscript,
            transcriptRevision: transcriptRevision,
            analysisRevision: analysisRevision,
            analysisTranscriptRevision: analysisTranscriptRevision,
            analysisAssetIdentity: analysisAssetIdentity,
            currentAssetIdentity: currentAssetIdentity,
            chapterInputRevision: chapterInputRevision,
            preparationRequested: preparationRequestedAt != nil)
    }

    var currentAssetIdentity: String {
        if localFileName != nil, let audioSHA256 { return "sha256:\(audioSHA256)" }
        if let localFileName {
            return "file:\(localFileName):\(downloadedEnclosureURL ?? enclosureURL)"
        }
        return "remote:\(enclosureURL)"
    }

    /// Describes the retained analysis even when its audio is absent locally.
    /// Playback still uses currentAssetIdentity: an enclosure URL may deliver
    /// different bytes, so old skip times never become valid for a new stream.
    var logicalAssetIdentity: String? {
        audioSHA256.map { "sha256:\($0)" } ?? analysisAssetIdentity ?? transcriptCheckpointAsset
    }

    var hasCompatibleCompleteTranscript: Bool {
        guard transcriptJSON?.isEmpty == false, transcriptCompleteThrough == nil else { return false }
        guard let identity = transcriptCheckpointAsset ?? analysisAssetIdentity else { return false }
        return identity == currentAssetIdentity
    }

    /// Duration timed ad models may use: measured from the asset that produced
    /// the current complete transcript, else nil (the model's "timing absent" state).
    /// The current analysis came from the structure model (English or not).
    var hasStructureAnalysis: Bool {
        analysisModelVersion?.hasPrefix(StructureModelVersion.prefix) == true
    }

    /// The structure model read this episode's transcript the way the app
    /// reads it now.
    var hasCurrentStructureAnalysis: Bool {
        hasStructureAnalysis && analysisModelVersion?.hasSuffix("+" + StructureModelVersion.input) == true
    }

    var structureRecord: StructureRecord? { StructureRecord.decode(structureJSON) }

    var transcriptTimingDuration: Double? {
        guard hasCompatibleCompleteTranscript, let seconds = transcriptAssetDuration,
              seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    /// A durable played flag wins once it has been set. The position fallback
    /// keeps feed ordering correct even before the next checkpoint backfills
    /// older listening history.
    /// The episode's own choice, else its show's, else the app's.
    var skipTypes: SkipTypes {
        if let skipTypesRaw { return SkipTypes(rawValue: skipTypesRaw) }
        if skipsAds == false { return [] }
        return podcast?.skipTypes ?? .app
    }

    var hasOwnSkipTypes: Bool { skipTypesRaw != nil || skipsAds == false }

    /// Sets this episode's own choice; nil follows the show again.
    func setSkipTypes(_ types: SkipTypes?) {
        skipTypesRaw = types?.rawValue
        skipsAds = nil
    }

    var skipsAdsEnabled: Bool { skipTypes.contains(.ad) }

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
        if (preparationRetryNotBefore ?? .distantPast) > now { return false }
        if processing == .ready, analysisDegradation == "inference_failed",
           !isCompleted, !enclosureURL.isEmpty,
           (analysisRetryCount ?? 0) < 3 {
            return (analysisRetryAfter ?? .distantFuture) <= now
        }
        // Analyzed before the structure model, or before its current input:
        // unplayed episodes get its chapters and ads; their transcript is
        // reused.
        if processing == .ready, !isCompleted, !enclosureURL.isEmpty,
           analysisModelVersion != nil, !hasCurrentStructureAnalysis {
            return true
        }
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

struct EpisodeArtifactState: Equatable, Sendable {
    let hasAudio: Bool
    let transcriptComplete: Bool
    let transcriptRevision: String?
    let analysisRevision: String?
    let analysisTranscriptRevision: String?
    let analysisAssetIdentity: String?
    let currentAssetIdentity: String
    let chapterInputRevision: String?
    let preparationRequested: Bool

    var analysisIsCurrent: Bool {
        transcriptComplete && analysisRevision != nil
            && analysisTranscriptRevision == transcriptRevision
            && analysisAssetIdentity == currentAssetIdentity
    }

    var chaptersAreCurrent: Bool {
        analysisIsCurrent && chapterInputRevision == analysisRevision
    }
}

@Model final class AdSegment {
    var transferID: String?
    var assetIdentity: String?
    /// Used only after successful persistence; no UUID or diagnostic column
    /// is created for every detection while diagnostic capture is disabled.
    var diagnosticID: String { String(describing: persistentModelID) }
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

/// Where a chapter list came from, in precedence order: a publisher's list is
/// exact, chapters muxed into the audio are next, and generated ones fill in
/// only when neither exists.
enum ChapterSource: Int, Codable, Sendable {
    case generated = 0
    case publisher = 1
    case embedded = 2
}

@Model final class Chapter {
    var transferID: String?
    var start: Double
    var title: String
    /// Optional for lightweight migration. Every chapter written before this
    /// field existed was generated.
    var sourceRaw: Int?
    /// `ChapterKind` raw value. Nil (older chapters, or no model result)
    /// reads as content. Optional for lightweight migration.
    var typeRaw: Int?
    var episode: Episode?

    var source: ChapterSource {
        get { sourceRaw.flatMap(ChapterSource.init(rawValue:)) ?? .generated }
        set { sourceRaw = newValue.rawValue }
    }

    var kind: ChapterKind {
        get { typeRaw.flatMap(ChapterKind.init(rawValue:)) ?? .content }
        set { typeRaw = newValue.rawValue }
    }

    /// A generated chapter's title is written after its type is known;
    /// until then it reads as its type.
    var displayTitle: String { title.isEmpty ? kind.displayName : title }

    init(start: Double, title: String, source: ChapterSource = .generated, kind: ChapterKind? = nil) {
        self.start = start
        self.title = title
        self.sourceRaw = source.rawValue
        self.typeRaw = kind?.rawValue
    }
}

/// User ground truth. Deliberately separate from `AdSegment` so it survives
/// reprocessing when the detector version changes (docs/plans/archive/MVP.md §5).
@Model final class Annotation {
    var transferID: String?
    var diagnosticID: String { String(describing: persistentModelID) }
    var start: Double
    var end: Double
    var kind: String          // missed_ad | not_an_ad | boundary_adjust
    var category: String      // host_read | programmatic | promo | unknown
    var sourceKind: String    // quickMark | transcriptSelection
    var needsReview: Bool
    var createdAt: Date
    // Capture provenance at correction time; later preparation may replace episode metadata.
    var previousStart: Double?
    var previousEnd: Double?
    var capturedAssetIdentity: String?
    var capturedTranscriptRevision: String?
    var capturedReleaseIdentity: String?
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
struct TranscriptWord: Codable, Sendable, Hashable {
    let start: Double
    let end: Double
    let text: String
    let confidence: Double?
    enum CodingKeys: String, CodingKey { case start = "s", end = "e", text = "t", confidence = "c" }
}

struct TranscriptSegment: Codable, Sendable, Hashable {
    var start: Double
    var end: Double
    var text: String
    var words: [TranscriptWord]? = nil

    static func encode(_ segments: [TranscriptSegment]) throws -> Data {
        let encoder = JSONEncoder()
        // Checkpointed and uninterrupted runs must produce identical durable
        // bytes, not merely equivalent decoded values. Stable key ordering
        // makes that guarantee independent of encoder dictionary iteration.
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(segments)
    }
}


@MainActor
struct AdBoundaryCorrection {
    let segment: AdSegment
    let annotation: Annotation
    let previousStart: Double
    let previousEnd: Double
    let previousOverride: UserOverride

    static func valid(start: Double, end: Double, duration: Double) -> Bool {
        start.isFinite && end.isFinite && duration.isFinite && start >= 0 && end > start && end <= duration
    }

    init(segment: AdSegment, episode: Episode, start: Double, end: Double) {
        self.segment = segment
        previousStart = segment.start; previousEnd = segment.end; previousOverride = segment.override
        annotation = Annotation(start: start, end: end, kind: "boundary_adjust",
                                sourceKind: "boundaryEditor", needsReview: true)
        annotation.episode = episode
        annotation.previousStart = segment.start
        annotation.previousEnd = segment.end
        annotation.capturedAssetIdentity = segment.assetIdentity ?? episode.analysisAssetIdentity
        annotation.capturedTranscriptRevision = episode.transcriptRevision
        annotation.capturedReleaseIdentity = episode.analysisReleaseIdentity
    }

    func apply() {
        segment.start = annotation.start; segment.end = annotation.end; segment.override = .adjusted
    }

    func restore() {
        segment.start = previousStart; segment.end = previousEnd; segment.override = previousOverride
    }
}
