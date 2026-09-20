import Foundation
import SwiftData

// Frozen on-disk schema shipped with full-library archives. Do not edit these models.
enum LibrarySchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(1, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [Podcast.self, Episode.self, AdSegment.self, Chapter.self, Annotation.self,
         LibraryIdentity.self, LibraryTransferReceipt.self]
    }
    static var schema: Schema { Schema(versionedSchema: Self.self) }

    @Model final class Podcast {
        @Attribute(.unique) var feedURL: String
        var stableID: String?
        var isFollowed: Bool = true
        var title: String
        var author: String
        var artworkURL: String?
        var summary: String
        var addedAt: Date
        var lastRefreshedAt: Date?
        var feedETag: String?
        var feedLastModified: String?
        var playbackRate: Double?
        var autoQueueNewEpisodes: Bool?
        var autoPrepareEpisodeCount: Int?
        var transcriptLanguageCode: String?
        @Relationship(deleteRule: .cascade, inverse: \Episode.podcast)
        var episodes: [Episode] = []
        init() {
            self.feedURL = ""
            self.title = ""
            self.author = ""
            self.summary = ""
            self.addedAt = .now
        }
    }
    @Model final class Episode {
        var guid: String
        var internalID: String?
        var publisherIdentity: String?
        var title: String
        var subtitle: String
        var pubDate: Date
        var duration: Double
        var enclosureURL: String
        var enclosureLength: Int64?
        var replacementEnclosureURL: String?
        var downloadedEnclosureURL: String?
        var assetDurationMeasured: Bool?
        var audioSHA256: String?
        var localFileName: String?
        var playPosition: Double
        var isPlayed: Bool
        var playedAt: Date?
        var addedToQueueAt: Date?
        var processingRaw: Int
        var lastFailedAt: Date?
        var preparationFailureCount: Int?
        var transcriptCompleteThrough: Double?
        var transcriptTimebaseVersion: Int?
        var transcriptCheckpointAsset: String?
        var chapterAttemptRevision: String?
        var chapterOutcome: String?
        var chapterRetryAfter: Date?
        var chapterFailureCount: Int?
        var analysisDegradation: String?
        var analysisRetryAfter: Date?
        var analysisRetryCount: Int?
        var preparationRetryNotBefore: Date?
        var preparationRequestedAt: Date?
        var explicitPreparationAt: Date?
        var watchRequestedAt: Date?
        var preparationGeneration: String?
        var transcriptJSON: Data?
        var transcriptRevision: String?
        var analysisRevision: String?
        var analysisTranscriptRevision: String?
        var analysisPolicyVersion: String?
        var analysisModelVersion: String?
        var analysisAssetIdentity: String?
        var analysisBuildIdentity: String?
        var analysisReleaseIdentity: String?
        var analysisGeneratedAt: Date?
        var chapterInputRevision: String?
        var chapterLedgerJSON: Data?
        var publisherChaptersURL: String?
        var publisherChaptersJSON: Data?
        var podcast: Podcast?
        @Relationship(deleteRule: .cascade, inverse: \AdSegment.episode)
        var adSegments: [AdSegment] = []
        @Relationship(deleteRule: .cascade, inverse: \Chapter.episode)
        var chapters: [Chapter] = []
        @Relationship(deleteRule: .cascade, inverse: \Annotation.episode)
        var annotations: [Annotation] = []
        init() {
            self.guid = ""
            self.title = ""
            self.subtitle = ""
            self.pubDate = .now
            self.duration = 0
            self.enclosureURL = ""
            self.playPosition = 0
            self.isPlayed = false
            self.processingRaw = 0
        }
    }
    @Model final class AdSegment {
        var transferID: String?
        var start: Double
        var end: Double
        var evidence: [String]
        var sourceRaw: Int
        var overrideRaw: Int
        var episode: Episode?
        init() {
            self.start = 0
            self.end = 0
            self.evidence = []
            self.sourceRaw = 0
            self.overrideRaw = 0
        }
    }
    @Model final class Chapter {
        var transferID: String?
        var start: Double
        var title: String
        var sourceRaw: Int?
        var episode: Episode?
        init() {
            self.start = 0
            self.title = ""
        }
    }
    @Model final class Annotation {
        var transferID: String?
        var start: Double
        var end: Double
        var kind: String
        var category: String
        var sourceKind: String
        var needsReview: Bool
        var createdAt: Date
        var previousStart: Double?
        var previousEnd: Double?
        var capturedAssetIdentity: String?
        var capturedTranscriptRevision: String?
        var capturedReleaseIdentity: String?
        var episode: Episode?
        init() {
            self.start = 0
            self.end = 0
            self.kind = ""
            self.category = ""
            self.sourceKind = ""
            self.needsReview = false
            self.createdAt = .now
        }
    }
    @Model final class LibraryIdentity {
        @Attribute(.unique) var key: String
        var libraryID: String
        init() { key = "library"; libraryID = UUID().uuidString }
    }
    @Model final class LibraryTransferReceipt {
        @Attribute(.unique) var snapshotID: String
        var importedAt: Date
        var preferencesJSON: Data?
        var preferencesApplied: Bool
        var manifestSHA256: String?
        init() { snapshotID = ""; importedAt = .now; preferencesApplied = false }
    }
}
