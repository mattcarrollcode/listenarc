import Foundation
import SwiftData
import LibraryTransferCore

// Explicit field mappings make additions to durable state reviewable.

extension PortablePodcast {
    @MainActor init(_ model: Podcast) {
        self.init(feedURL: model.feedURL, isFollowed: model.isFollowed, title: model.title, author: model.author, summary: model.summary, addedAt: model.addedAt)
        self.stableID = model.stableID
        self.artworkURL = model.artworkURL
        self.lastRefreshedAt = model.lastRefreshedAt
        self.feedETag = model.feedETag
        self.feedLastModified = model.feedLastModified
        self.playbackRate = model.playbackRate
        self.autoQueueNewEpisodes = model.autoQueueNewEpisodes
        self.autoPrepareEpisodeCount = model.autoPrepareEpisodeCount
        self.transcriptLanguageCode = model.transcriptLanguageCode
        self.skipsAds = model.skipsAds
        self.skipTypesRaw = model.skipTypesRaw
    }
    @MainActor func apply(to model: Podcast) {
        model.feedURL = feedURL
        model.stableID = stableID
        model.isFollowed = isFollowed
        model.title = title
        model.author = author
        model.artworkURL = artworkURL
        model.summary = summary
        model.addedAt = addedAt
        model.lastRefreshedAt = lastRefreshedAt
        model.feedETag = feedETag
        model.feedLastModified = feedLastModified
        model.playbackRate = playbackRate
        model.autoQueueNewEpisodes = autoQueueNewEpisodes
        model.autoPrepareEpisodeCount = autoPrepareEpisodeCount
        model.transcriptLanguageCode = transcriptLanguageCode
        model.skipsAds = skipsAds
        model.skipTypesRaw = skipTypesRaw
    }
}

extension PortableEpisode {
    @MainActor init(_ model: Episode) { self.init(model, includingChildren: true) }

    @MainActor init(_ model: Episode, includingChildren: Bool) {
        self.init(guid: model.guid, title: model.title, subtitle: model.subtitle, pubDate: model.pubDate, duration: model.duration, enclosureURL: model.enclosureURL, playPosition: model.playPosition, isPlayed: model.isPlayed, processingRaw: model.processingRaw)
        self.internalID = model.internalID
        self.publisherIdentity = model.publisherIdentity
        self.enclosureLength = model.enclosureLength
        self.replacementEnclosureURL = model.replacementEnclosureURL
        self.downloadedEnclosureURL = model.downloadedEnclosureURL
        self.assetDurationMeasured = model.assetDurationMeasured
        self.localFileName = model.localFileName
        self.audioSHA256 = model.audioSHA256
        self.playedAt = model.playedAt
        self.addedToQueueAt = model.addedToQueueAt
        self.skipsAds = model.skipsAds
        self.skipTypesRaw = model.skipTypesRaw
        self.lastFailedAt = model.lastFailedAt
        self.preparationFailureCount = model.preparationFailureCount
        self.transcriptCompleteThrough = model.transcriptCompleteThrough
        self.transcriptTimebaseVersion = model.transcriptTimebaseVersion
        self.transcriptCheckpointAsset = model.transcriptCheckpointAsset
        self.transcriptAssetDuration = model.transcriptAssetDuration
        self.chapterAttemptRevision = model.chapterAttemptRevision
        self.chapterOutcome = model.chapterOutcome
        self.chapterRetryAfter = model.chapterRetryAfter
        self.chapterFailureCount = model.chapterFailureCount
        self.analysisDegradation = model.analysisDegradation
        self.analysisRetryAfter = model.analysisRetryAfter
        self.analysisRetryCount = model.analysisRetryCount
        self.preparationRetryNotBefore = model.preparationRetryNotBefore
        self.preparationRequestedAt = model.preparationRequestedAt
        self.explicitPreparationAt = model.explicitPreparationAt
        self.watchRequestedAt = model.watchRequestedAt
        self.preparationGeneration = model.preparationGeneration
        self.transcriptJSON = model.transcriptJSON
        self.transcriptRevision = model.transcriptRevision
        self.analysisRevision = model.analysisRevision
        self.analysisTranscriptRevision = model.analysisTranscriptRevision
        self.analysisPolicyVersion = model.analysisPolicyVersion
        self.analysisModelVersion = model.analysisModelVersion
        self.analysisAssetIdentity = model.analysisAssetIdentity
        self.analysisBuildIdentity = model.analysisBuildIdentity
        self.analysisReleaseIdentity = model.analysisReleaseIdentity
        self.analysisGeneratedAt = model.analysisGeneratedAt
        self.chapterInputRevision = model.chapterInputRevision
        self.chapterLedgerJSON = model.chapterLedgerJSON
        self.structureJSON = model.structureJSON
        self.publisherChaptersURL = model.publisherChaptersURL
        self.publisherChaptersJSON = model.publisherChaptersJSON
        podcastID = model.podcast?.podcastID
        if includingChildren {
            adSegments = model.adSegments.map(PortableAdSegment.init)
            chapters = model.chapters.map(PortableChapter.init)
            annotations = model.annotations.map(PortableAnnotation.init)
        }
    }
    @MainActor func apply(to model: Episode) {
        model.guid = guid
        model.internalID = internalID
        model.publisherIdentity = publisherIdentity
        model.title = title
        model.subtitle = subtitle
        model.pubDate = pubDate
        model.duration = duration
        model.enclosureURL = enclosureURL
        model.enclosureLength = enclosureLength
        model.replacementEnclosureURL = replacementEnclosureURL
        model.downloadedEnclosureURL = downloadedEnclosureURL
        model.assetDurationMeasured = assetDurationMeasured
        model.localFileName = localFileName
        model.audioSHA256 = audioSHA256
        model.playPosition = playPosition
        model.isPlayed = isPlayed
        model.playedAt = playedAt
        model.addedToQueueAt = addedToQueueAt
        model.skipsAds = skipsAds
        model.skipTypesRaw = skipTypesRaw
        model.processingRaw = processingRaw
        model.lastFailedAt = lastFailedAt
        model.preparationFailureCount = preparationFailureCount
        model.transcriptCompleteThrough = transcriptCompleteThrough
        model.transcriptTimebaseVersion = transcriptTimebaseVersion
        model.transcriptCheckpointAsset = transcriptCheckpointAsset
        model.transcriptAssetDuration = transcriptAssetDuration
        model.chapterAttemptRevision = chapterAttemptRevision
        model.chapterOutcome = chapterOutcome
        model.chapterRetryAfter = chapterRetryAfter
        model.chapterFailureCount = chapterFailureCount
        model.analysisDegradation = analysisDegradation
        model.analysisRetryAfter = analysisRetryAfter
        model.analysisRetryCount = analysisRetryCount
        model.preparationRetryNotBefore = preparationRetryNotBefore
        model.preparationRequestedAt = preparationRequestedAt
        model.explicitPreparationAt = explicitPreparationAt
        model.watchRequestedAt = watchRequestedAt
        model.preparationGeneration = preparationGeneration
        model.transcriptJSON = transcriptJSON
        model.transcriptRevision = transcriptRevision
        model.analysisRevision = analysisRevision
        model.analysisTranscriptRevision = analysisTranscriptRevision
        model.analysisPolicyVersion = analysisPolicyVersion
        model.analysisModelVersion = analysisModelVersion
        model.analysisAssetIdentity = analysisAssetIdentity
        model.analysisBuildIdentity = analysisBuildIdentity
        model.analysisReleaseIdentity = analysisReleaseIdentity
        model.analysisGeneratedAt = analysisGeneratedAt
        model.chapterInputRevision = chapterInputRevision
        model.chapterLedgerJSON = chapterLedgerJSON
        model.structureJSON = structureJSON
        model.publisherChaptersURL = publisherChaptersURL
        model.publisherChaptersJSON = publisherChaptersJSON
    }
}

extension PortableAdSegment {
    @MainActor init(_ model: AdSegment) {
        self.init(start: model.start, end: model.end, evidence: model.evidence, sourceRaw: model.sourceRaw, overrideRaw: model.overrideRaw)
        self.transferID = model.transferID
        self.assetIdentity = model.assetIdentity
    }
    @MainActor func apply(to model: AdSegment) {
        model.assetIdentity = assetIdentity
        model.transferID = transferID
        model.start = start
        model.end = end
        model.evidence = evidence
        model.sourceRaw = sourceRaw
        model.overrideRaw = overrideRaw
    }
}

extension PortableChapter {
    @MainActor init(_ model: Chapter) {
        self.init(start: model.start, title: model.title)
        self.transferID = model.transferID
        self.sourceRaw = model.sourceRaw
        self.typeRaw = model.typeRaw
    }
    @MainActor func apply(to model: Chapter) {
        model.transferID = transferID
        model.start = start
        model.title = title
        model.sourceRaw = sourceRaw
        model.typeRaw = typeRaw
    }
}

extension PortableAnnotation {
    @MainActor init(_ model: Annotation) {
        self.init(start: model.start, end: model.end, kind: model.kind, category: model.category, sourceKind: model.sourceKind, needsReview: model.needsReview, createdAt: model.createdAt)
        self.transferID = model.transferID
        self.previousStart = model.previousStart
        self.previousEnd = model.previousEnd
        self.capturedAssetIdentity = model.capturedAssetIdentity
        self.capturedTranscriptRevision = model.capturedTranscriptRevision
        self.capturedReleaseIdentity = model.capturedReleaseIdentity
    }
    @MainActor func apply(to model: Annotation) {
        model.transferID = transferID
        model.start = start
        model.end = end
        model.kind = kind
        model.category = category
        model.sourceKind = sourceKind
        model.needsReview = needsReview
        model.createdAt = createdAt
        model.previousStart = previousStart
        model.previousEnd = previousEnd
        model.capturedAssetIdentity = capturedAssetIdentity
        model.capturedTranscriptRevision = capturedTranscriptRevision
        model.capturedReleaseIdentity = capturedReleaseIdentity
    }
}
