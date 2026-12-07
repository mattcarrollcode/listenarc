import Foundation

// Versioned transport values, deliberately independent of SwiftData and file paths.

public struct PortablePodcast: Codable, Equatable, Sendable {
    public var feedURL: String
    public var stableID: String? = nil
    public var isFollowed: Bool
    public var title: String
    public var author: String
    public var artworkURL: String? = nil
    public var summary: String
    public var addedAt: Date
    public var lastRefreshedAt: Date? = nil
    public var feedETag: String? = nil
    public var feedLastModified: String? = nil
    public var playbackRate: Double? = nil
    public var autoQueueNewEpisodes: Bool? = nil
    public var autoPrepareEpisodeCount: Int? = nil
    public var transcriptLanguageCode: String? = nil
    public var skipsAds: Bool? = nil
    public var skipTypesRaw: Int? = nil
    public init(feedURL: String, isFollowed: Bool, title: String, author: String, summary: String, addedAt: Date) {
        self.feedURL = feedURL
        self.isFollowed = isFollowed
        self.title = title
        self.author = author
        self.summary = summary
        self.addedAt = addedAt
    }
}

public struct PortableEpisode: Codable, Equatable, Sendable {
    public var guid: String
    public var internalID: String? = nil
    public var publisherIdentity: String? = nil
    public var title: String
    public var subtitle: String
    public var pubDate: Date
    public var duration: Double
    public var enclosureURL: String
    public var enclosureLength: Int64? = nil
    public var replacementEnclosureURL: String? = nil
    public var downloadedEnclosureURL: String? = nil
    public var assetDurationMeasured: Bool? = nil
    public var localFileName: String? = nil
    public var audioSHA256: String? = nil
    public var playPosition: Double
    public var isPlayed: Bool
    public var playedAt: Date? = nil
    public var addedToQueueAt: Date? = nil
    public var skipsAds: Bool? = nil
    public var skipTypesRaw: Int? = nil
    public var processingRaw: Int
    public var lastFailedAt: Date? = nil
    public var preparationFailureCount: Int? = nil
    public var transcriptCompleteThrough: Double? = nil
    public var transcriptTimebaseVersion: Int? = nil
    public var transcriptCheckpointAsset: String? = nil
    /// AVAudioFile duration of the asset the complete transcript came from.
    public var transcriptAssetDuration: Double? = nil
    public var chapterAttemptRevision: String? = nil
    public var chapterOutcome: String? = nil
    public var chapterRetryAfter: Date? = nil
    public var chapterFailureCount: Int? = nil
    public var analysisDegradation: String? = nil
    public var analysisRetryAfter: Date? = nil
    public var analysisRetryCount: Int? = nil
    public var preparationRetryNotBefore: Date? = nil
    public var preparationRequestedAt: Date? = nil
    public var explicitPreparationAt: Date? = nil
    public var watchRequestedAt: Date? = nil
    public var preparationGeneration: String? = nil
    public var transcriptJSON: Data? = nil
    public var transcriptRevision: String? = nil
    public var analysisRevision: String? = nil
    public var analysisTranscriptRevision: String? = nil
    public var analysisPolicyVersion: String? = nil
    public var analysisModelVersion: String? = nil
    public var analysisAssetIdentity: String? = nil
    public var analysisBuildIdentity: String? = nil
    public var analysisReleaseIdentity: String? = nil
    public var analysisGeneratedAt: Date? = nil
    public var chapterInputRevision: String? = nil
    public var chapterLedgerJSON: Data? = nil
    public var structureJSON: Data? = nil
    public var publisherChaptersURL: String? = nil
    public var publisherChaptersJSON: Data? = nil
    public var adSegments: [PortableAdSegment] = []
    public var chapters: [PortableChapter] = []
    public var annotations: [PortableAnnotation] = []
    public var podcastID: String? = nil
    public init(guid: String, title: String, subtitle: String, pubDate: Date, duration: Double, enclosureURL: String, playPosition: Double, isPlayed: Bool, processingRaw: Int) {
        self.guid = guid
        self.title = title
        self.subtitle = subtitle
        self.pubDate = pubDate
        self.duration = duration
        self.enclosureURL = enclosureURL
        self.playPosition = playPosition
        self.isPlayed = isPlayed
        self.processingRaw = processingRaw
    }
}

public struct PortableAdSegment: Codable, Equatable, Sendable {
    public var transferID: String? = nil
    public var assetIdentity: String? = nil
    public var start: Double
    public var end: Double
    public var evidence: [String]
    public var sourceRaw: Int
    public var overrideRaw: Int
    public init(start: Double, end: Double, evidence: [String], sourceRaw: Int, overrideRaw: Int) {
        self.start = start
        self.end = end
        self.evidence = evidence
        self.sourceRaw = sourceRaw
        self.overrideRaw = overrideRaw
    }
}

public struct PortableChapter: Codable, Equatable, Sendable {
    public var transferID: String? = nil
    public var start: Double
    public var title: String
    public var sourceRaw: Int? = nil
    public var typeRaw: Int? = nil
    public init(start: Double, title: String) {
        self.start = start
        self.title = title
    }
}

public struct PortableAnnotation: Codable, Equatable, Sendable {
    public var transferID: String? = nil
    public var start: Double
    public var end: Double
    public var kind: String
    public var category: String
    public var sourceKind: String
    public var needsReview: Bool
    public var createdAt: Date
    public var previousStart: Double? = nil
    public var previousEnd: Double? = nil
    public var capturedAssetIdentity: String? = nil
    public var capturedTranscriptRevision: String? = nil
    public var capturedReleaseIdentity: String? = nil
    public init(start: Double, end: Double, kind: String, category: String, sourceKind: String, needsReview: Bool, createdAt: Date) {
        self.start = start
        self.end = end
        self.kind = kind
        self.category = category
        self.sourceKind = sourceKind
        self.needsReview = needsReview
        self.createdAt = createdAt
    }
}
