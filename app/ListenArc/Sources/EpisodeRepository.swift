import Foundation
import SwiftData

struct DetectionSegmentCommit: Sendable {
    let start: Double
    let end: Double
    let evidence: [String]
    let source: SegmentSource
}

private struct ChapterCommit {
    let start: Double
    let title: String
    let source: ChapterSource

    init(_ chapter: Chapter) {
        start = chapter.start
        title = chapter.title
        source = chapter.source
    }
}

enum ChapterCommitError: LocalizedError {
    case exactChaptersPresent

    var errorDescription: String? {
        "Publisher or embedded chapters are never replaced by lower-precedence ones."
    }
}

/// The durable boundary for episode identity and result commits. SwiftData
/// objects remain on the main actor; service tasks hand immutable values back
/// here and only a successful save publishes completion.
@MainActor
struct EpisodeRepository {
    let context: ModelContext
    var pipeline: Pipeline?

    func saveRequired(_ operation: String) throws {
        try Persistence.saveRequired(context, operation: operation,
                                     pipeline: pipeline)
    }

    func commitDownload(
        _ episode: Episode, fileName: String, enclosureURL: String
    ) throws {
        let priorName = episode.localFileName
        let priorEnclosure = episode.downloadedEnclosureURL
        let priorProcessing = episode.processing
        episode.localFileName = fileName
        episode.downloadedEnclosureURL = enclosureURL
        if episode.processing == .downloading { episode.processing = .queued }
        do {
            try saveRequired("Save downloaded episode")
            Diagnostics.emit("download.attach", outcome: "succeeded", episode: episode.episodeID)
        }
        catch {
            episode.localFileName = priorName
            episode.downloadedEnclosureURL = priorEnclosure
            episode.processing = priorProcessing
            throw error
        }
    }

    func commitTranscriptCheckpoint(
        _ episode: Episode, data: Data, completeThrough: Double
    ) throws {
        let priorData = episode.transcriptJSON
        let priorCheckpoint = episode.transcriptCompleteThrough
        let priorVersion = episode.transcriptTimebaseVersion
        let priorAsset = episode.transcriptCheckpointAsset
        episode.transcriptJSON = data
        episode.transcriptCompleteThrough = completeThrough
        episode.transcriptTimebaseVersion = 2
        episode.transcriptCheckpointAsset = episode.currentAssetIdentity
        do {
            try saveRequired("Checkpoint episode transcript")
            Diagnostics.emit("transcript.checkpoint_commit", outcome: "succeeded", episode: episode.episodeID,
                             fields: ["complete_through": "\(completeThrough)", "bytes": "\(data.count)"])
        }
        catch {
            episode.transcriptJSON = priorData
            episode.transcriptCompleteThrough = priorCheckpoint
            episode.transcriptTimebaseVersion = priorVersion
            episode.transcriptCheckpointAsset = priorAsset
            throw error
        }
    }

    func commitDetectionCompletion(
        _ episode: Episode,
        policyVersion: String,
        modelVersion: String,
        buildIdentity: String,
        releaseIdentity: String? = nil,
        degradation: String? = nil
    ) throws {
        let diagnosticSpan = DiagnosticSpan.begin("EpisodeRepository.commitDetectionCompletion")
        defer { diagnosticSpan?.end() }
        let priorProcessing = episode.processing
        let priorRequest = episode.preparationRequestedAt
        let priorFailureDate = episode.lastFailedAt
        let priorFailureCount = episode.preparationFailureCount
        let priorAnalysisRevision = episode.analysisRevision
        let priorAnalysisTranscriptRevision = episode.analysisTranscriptRevision
        let priorPolicyVersion = episode.analysisPolicyVersion
        let priorModelVersion = episode.analysisModelVersion
        let priorAssetIdentity = episode.analysisAssetIdentity
        let priorBuildIdentity = episode.analysisBuildIdentity
        let priorReleaseIdentity = episode.analysisReleaseIdentity
        let priorGeneratedAt = episode.analysisGeneratedAt
        let priorDegradation = episode.analysisDegradation
        let priorRetry = episode.analysisRetryAfter
        let priorRetryCount = episode.analysisRetryCount
        let priorExplicit = episode.explicitPreparationAt
        episode.analysisDegradation = degradation
        episode.analysisRetryCount = degradation == "inference_failed" ? (priorRetryCount ?? 0) + 1 : 0
        episode.analysisRetryAfter = degradation == "inference_failed" ? Date(timeIntervalSinceNow: 1800 * Double(episode.analysisRetryCount ?? 1)) : nil
        episode.processing = .ready
        episode.preparationRequestedAt = degradation == "inference_failed" ? (priorRequest ?? .now) : nil
        if degradation != "inference_failed" { episode.explicitPreparationAt = nil }
        episode.clearPreparationFailures()
        episode.analysisRevision = UUID().uuidString
        episode.analysisTranscriptRevision = episode.transcriptRevision
        episode.analysisPolicyVersion = policyVersion
        episode.analysisModelVersion = modelVersion
        episode.analysisAssetIdentity = episode.currentAssetIdentity
        episode.analysisBuildIdentity = buildIdentity
        episode.analysisReleaseIdentity = releaseIdentity
        episode.analysisGeneratedAt = .now
        do { try saveRequired("Save detected ad segments") }
        catch {
            episode.processing = priorProcessing
            episode.preparationRequestedAt = priorRequest ?? .now
            episode.lastFailedAt = priorFailureDate
            episode.preparationFailureCount = priorFailureCount
            episode.analysisRevision = priorAnalysisRevision
            episode.analysisTranscriptRevision = priorAnalysisTranscriptRevision
            episode.analysisPolicyVersion = priorPolicyVersion
            episode.analysisModelVersion = priorModelVersion
            episode.analysisAssetIdentity = priorAssetIdentity
            episode.analysisBuildIdentity = priorBuildIdentity
            episode.analysisReleaseIdentity = priorReleaseIdentity
            episode.analysisGeneratedAt = priorGeneratedAt
            episode.analysisDegradation = priorDegradation
            episode.analysisRetryAfter = priorRetry
            episode.analysisRetryCount = priorRetryCount
            episode.explicitPreparationAt = priorExplicit
            throw error
        }
    }

    /// Atomically replaces only untouched automated predictions. Explicit
    /// user overrides and user-created segments remain durable ground truth.
    /// If the store rejects the commit, the prior predictions and provenance
    /// are rebuilt without rolling back unrelated edits in the shared context.
    func replaceDetectionResults(
        _ episode: Episode,
        segments: [DetectionSegmentCommit],
        policyVersion: String,
        modelVersion: String,
        buildIdentity: String,
        releaseIdentity: String? = nil,
        degradation: String? = nil
    ) throws {
        let diagnosticSpan = DiagnosticSpan.begin("EpisodeRepository.replaceDetectionResults")
        defer { diagnosticSpan?.end() }
        let priorTranscriptRevision = episode.transcriptRevision
        let prior = episode.adSegments.compactMap { segment -> DetectionSegmentCommit? in
            guard (segment.source == .detector || segment.source == .model),
                  segment.override == .none else { return nil }
            return DetectionSegmentCommit(
                start: segment.start, end: segment.end,
                evidence: segment.evidence, source: segment.source)
        }
        for segment in Array(episode.adSegments)
        where (segment.source == .detector || segment.source == .model)
            && segment.override == .none {
            context.delete(segment)
        }
        // A regenerated span must not undo a listener's shorter/longer edges.
        // Include the original span, since it may no longer overlap the edited one.
        let protectedRanges = episode.adSegments.filter { $0.override != .none }
            .map { ($0.start, $0.end) }
            + episode.annotations.filter { $0.kind == "boundary_adjust" }.map {
                (min($0.start, $0.previousStart ?? $0.start), max($0.end, $0.previousEnd ?? $0.end))
            }
        var inserted: [AdSegment] = []
        for value in segments where !protectedRanges.contains(where: {
            value.start < $0.1 && value.end > $0.0
        }) {
            let segment = AdSegment(
                start: value.start, end: value.end,
                evidence: value.evidence, source: value.source)
            segment.episode = episode
            context.insert(segment)
            inserted.append(segment)
        }
        if episode.transcriptRevision == nil {
            episode.transcriptRevision = UUID().uuidString
        }
        do {
            try commitDetectionCompletion(
                episode, policyVersion: policyVersion,
                modelVersion: modelVersion, buildIdentity: buildIdentity,
                releaseIdentity: releaseIdentity, degradation: degradation)
        } catch {
            Diagnostics.emit("EpisodeRepository.error", outcome: "failed", error: error)
            for segment in inserted { context.delete(segment) }
            for value in prior {
                let segment = AdSegment(
                    start: value.start, end: value.end,
                    evidence: value.evidence, source: value.source)
                segment.episode = episode
                context.insert(segment)
            }
            episode.transcriptRevision = priorTranscriptRevision
            throw error
        }
    }

    /// Replaces the chapters of one source in a single required save. A
    /// publisher list replaces everything, embedded chapters replace generated
    /// ones, and generated chapters never replace either.
    func replaceChapters(
        _ episode: Episode,
        with chapters: [ChapterCandidate],
        source: ChapterSource,
        ledger: ChapterLedger,
        outcome: ChapterOutcome,
        attemptRevision: String?
    ) throws {
        let existing = Array(episode.chapters)
        switch source {
        case .generated where existing.contains(where: { $0.source != .generated }),
             .embedded where existing.contains(where: { $0.source == .publisher }):
            throw ChapterCommitError.exactChaptersPresent
        default:
            break
        }
        let replaced = existing.filter { chapter in
            switch source {
            case .publisher: true
            case .embedded: chapter.source != .publisher
            case .generated: chapter.source == .generated
            }
        }
        let prior = replaced.map(ChapterCommit.init)
        let priorLedger = episode.chapterLedgerJSON
        let priorOutcome = episode.chapterOutcome
        let priorAttempt = episode.chapterAttemptRevision
        let priorInput = episode.chapterInputRevision
        let priorFailures = episode.chapterFailureCount
        let priorRetry = episode.chapterRetryAfter

        for chapter in replaced { context.delete(chapter) }
        var inserted: [Chapter] = []
        for candidate in chapters {
            let chapter = Chapter(start: candidate.start, title: candidate.title, source: source)
            chapter.episode = episode
            context.insert(chapter)
            inserted.append(chapter)
        }
        episode.chapterLedgerJSON = ledger.encoded()
        episode.chapterOutcome = outcome.rawValue
        episode.chapterAttemptRevision = attemptRevision
        episode.chapterInputRevision = episode.analysisRevision
        episode.chapterFailureCount = nil
        episode.chapterRetryAfter = nil
        do {
            try saveRequired("Save chapters")
        } catch {
            for chapter in inserted { context.delete(chapter) }
            restore(prior, to: episode)
            episode.chapterLedgerJSON = priorLedger
            episode.chapterOutcome = priorOutcome
            episode.chapterAttemptRevision = priorAttempt
            episode.chapterInputRevision = priorInput
            episode.chapterFailureCount = priorFailures
            episode.chapterRetryAfter = priorRetry
            throw error
        }
    }

    /// Durably invalidates one stage before a replacement run. The previous
    /// derived rows and every readiness/provenance field are rebuilt if the
    /// required save fails, so a later autosave cannot turn an unsuccessful
    /// reprocess request into a partially reset episode.
    ///
    /// Generated chapters go with the transcript; embedded ones go with the
    /// audio on a re-download. Publisher chapters describe the episode itself
    /// and survive both.
    func resetForReprocess(
        _ episode: Episode, from stage: ReprocessStage
    ) throws -> URL? {
        let diagnosticSpan = DiagnosticSpan.begin("EpisodeRepository.resetForReprocess")
        defer { diagnosticSpan?.end() }
        precondition(stage != .adDetection)
        let oldAudioURL = episode.localURL
        let oldSegments = episode.adSegments.compactMap { segment -> DetectionSegmentCommit? in
            guard (segment.source == .detector || segment.source == .model),
                  segment.override == .none else { return nil }
            return DetectionSegmentCommit(
                start: segment.start, end: segment.end,
                evidence: segment.evidence, source: segment.source)
        }
        let invalidated: (ChapterSource) -> Bool = {
            $0 == .generated || (stage == .download && $0 == .embedded)
        }
        let removedChapters = episode.chapters.filter { invalidated($0.source) }
        let oldChapters = removedChapters.map(ChapterCommit.init)
        let oldLedger = episode.chapterLedgerJSON
        let oldChapterOutcome = episode.chapterOutcome
        let oldChapterAttempt = episode.chapterAttemptRevision
        let oldChapterFailures = episode.chapterFailureCount
        let oldChapterRetry = episode.chapterRetryAfter
        let oldTranscript = episode.transcriptJSON
        let oldCheckpoint = episode.transcriptCompleteThrough
        let oldTranscriptRevision = episode.transcriptRevision
        let oldAnalysisRevision = episode.analysisRevision
        let oldAnalysisTranscriptRevision = episode.analysisTranscriptRevision
        let oldAnalysisPolicy = episode.analysisPolicyVersion
        let oldAnalysisModel = episode.analysisModelVersion
        let oldAnalysisAsset = episode.analysisAssetIdentity
        let oldAnalysisBuild = episode.analysisBuildIdentity
        let oldAnalysisRelease = episode.analysisReleaseIdentity
        let oldAnalysisGeneratedAt = episode.analysisGeneratedAt
        let oldChapterRevision = episode.chapterInputRevision
        let oldProcessing = episode.processing
        let oldLocalName = episode.localFileName
        let oldDownloadedEnclosure = episode.downloadedEnclosureURL
        let oldEnclosure = episode.enclosureURL
        let oldReplacement = episode.replacementEnclosureURL
        let oldMeasured = episode.assetDurationMeasured

        for segment in Array(episode.adSegments)
        where (segment.source == .detector || segment.source == .model)
            && segment.override == .none {
            context.delete(segment)
        }
        for chapter in removedChapters { context.delete(chapter) }
        if let origin = episode.chapterLedger?.origin, invalidated(origin.source) {
            episode.chapterLedgerJSON = nil
        }
        episode.chapterOutcome = nil
        episode.chapterAttemptRevision = nil
        episode.chapterFailureCount = nil
        episode.chapterRetryAfter = nil
        episode.transcriptJSON = nil
        episode.transcriptCompleteThrough = nil
        episode.transcriptRevision = nil
        episode.analysisRevision = nil
        episode.analysisTranscriptRevision = nil
        episode.analysisPolicyVersion = nil
        episode.analysisModelVersion = nil
        episode.analysisAssetIdentity = nil
        episode.analysisBuildIdentity = nil
        episode.analysisReleaseIdentity = nil
        episode.analysisGeneratedAt = nil
        episode.chapterInputRevision = nil
        episode.processing = .none

        if stage == .download {
            episode.localFileName = nil
            episode.downloadedEnclosureURL = nil
            episode.assetDurationMeasured = false
            if let replacement = episode.replacementEnclosureURL {
                episode.enclosureURL = replacement
                episode.replacementEnclosureURL = nil
            }
        }

        do {
            try saveRequired("Reset episode processing")
            return stage == .download ? oldAudioURL : nil
        } catch {
            Diagnostics.emit("EpisodeRepository.error", outcome: "failed", error: error)
            for value in oldSegments {
                let segment = AdSegment(
                    start: value.start, end: value.end,
                    evidence: value.evidence, source: value.source)
                segment.episode = episode
                context.insert(segment)
            }
            restore(oldChapters, to: episode)
            episode.chapterLedgerJSON = oldLedger
            episode.chapterOutcome = oldChapterOutcome
            episode.chapterAttemptRevision = oldChapterAttempt
            episode.chapterFailureCount = oldChapterFailures
            episode.chapterRetryAfter = oldChapterRetry
            episode.transcriptJSON = oldTranscript
            episode.transcriptCompleteThrough = oldCheckpoint
            episode.transcriptRevision = oldTranscriptRevision
            episode.analysisRevision = oldAnalysisRevision
            episode.analysisTranscriptRevision = oldAnalysisTranscriptRevision
            episode.analysisPolicyVersion = oldAnalysisPolicy
            episode.analysisModelVersion = oldAnalysisModel
            episode.analysisAssetIdentity = oldAnalysisAsset
            episode.analysisBuildIdentity = oldAnalysisBuild
            episode.analysisReleaseIdentity = oldAnalysisRelease
            episode.analysisGeneratedAt = oldAnalysisGeneratedAt
            episode.chapterInputRevision = oldChapterRevision
            episode.processing = oldProcessing
            episode.localFileName = oldLocalName
            episode.downloadedEnclosureURL = oldDownloadedEnclosure
            episode.enclosureURL = oldEnclosure
            episode.replacementEnclosureURL = oldReplacement
            episode.assetDurationMeasured = oldMeasured
            throw error
        }
    }

    /// Frees a played episode's audio and transcript and returns the audio
    /// file to delete once the change is saved. User-created segments and
    /// explicit overrides are ground truth and stay, so corrections survive a
    /// later re-preparation. Detector output and generated chapters go with
    /// the transcript they came from; publisher and embedded chapters describe
    /// the episode itself and stay.
    func releaseLocalArtifacts(_ episode: Episode) -> URL? {
        let audio = episode.localURL
        for segment in Array(episode.adSegments)
        where (segment.source == .detector || segment.source == .model)
            && segment.override == .none {
            context.delete(segment)
        }
        for chapter in Array(episode.chapters) where chapter.source == .generated {
            context.delete(chapter)
        }
        if episode.chapterLedger?.origin == .generated { episode.chapterLedgerJSON = nil }
        episode.localFileName = nil
        episode.downloadedEnclosureURL = nil
        episode.transcriptJSON = nil
        episode.transcriptCompleteThrough = nil
        episode.transcriptTimebaseVersion = nil
        episode.transcriptCheckpointAsset = nil
        episode.transcriptRevision = nil
        episode.analysisRevision = nil
        episode.analysisTranscriptRevision = nil
        episode.analysisPolicyVersion = nil
        episode.analysisModelVersion = nil
        episode.analysisAssetIdentity = nil
        episode.analysisBuildIdentity = nil
        episode.analysisReleaseIdentity = nil
        episode.analysisGeneratedAt = nil
        episode.analysisDegradation = nil
        episode.analysisRetryAfter = nil
        episode.analysisRetryCount = nil
        episode.chapterInputRevision = nil
        episode.chapterAttemptRevision = nil
        episode.chapterOutcome = nil
        episode.chapterFailureCount = nil
        episode.chapterRetryAfter = nil
        episode.processing = .none
        episode.addedToQueueAt = nil
        episode.preparationRequestedAt = nil
        episode.explicitPreparationAt = nil
        return audio
    }

    /// Deletes a show and everything derived from it. Work for its episodes
    /// stops first, so no delayed callback reads a deleted model, and audio is
    /// removed only once the deletion is durable. A failed save leaves the
    /// files for the launch-time orphan sweep rather than deleting audio for a
    /// show that still exists.
    func unsubscribe(_ podcast: Podcast, player: PlayerService?) throws {
        let episodes = Array(podcast.episodes)
        let ids = Set(episodes.map(\.episodeID))
        let audio = episodes.compactMap(\.localURL)
        Diagnostics.emit("library.delete_show", fields: [
            "episodes": "\(episodes.count)", "downloaded": "\(audio.count)"])
        if let current = player?.current, ids.contains(current.episodeID) {
            player?.stop()
        }
        pipeline?.forget(ids)
        BackgroundDownloader.shared.cancelTransfers(for: ids.union(episodes.map(\.guid)))
        for id in ids { DiagnosticRecorder.shared.eraseTraining(episode: id) }
        context.delete(podcast)
        try saveRequired("Unsubscribe podcast")
        for url in audio { try? FileManager.default.removeItem(at: url) }
    }

    private func restore(_ chapters: [ChapterCommit], to episode: Episode) {
        for value in chapters {
            let chapter = Chapter(start: value.start, title: value.title, source: value.source)
            chapter.episode = episode
            context.insert(chapter)
        }
    }

    /// Additive migration for stores created before feed-scoped identity.
    /// Existing relationships and raw GUIDs are untouched.
    @discardableResult
    func migrateIdentities() throws -> Int {
        let diagnosticSpan = DiagnosticSpan.begin("EpisodeRepository.migrateIdentities")
        defer { diagnosticSpan?.end() }
        // Query only rows that still need additive backfill. This is robust to
        // restoring an older store after a newer one was already migrated and
        // avoids faulting every episode relationship on routine launches.
        let missingPodcasts = try context.fetch(FetchDescriptor<Podcast>(
            predicate: #Predicate { $0.stableID == nil }))
        let identityEpisodes = try context.fetch(FetchDescriptor<Episode>(
            predicate: #Predicate {
                $0.internalID == nil || $0.publisherIdentity == nil
            }))
        let ready = ProcessingState.ready.rawValue
        let provenanceEpisodes = try context.fetch(FetchDescriptor<Episode>(
            predicate: #Predicate { $0.analysisRevision == nil && $0.processingRaw == ready }))
        var seen = Set<PersistentIdentifier>()
        let missingEpisodes = (identityEpisodes + provenanceEpisodes).filter {
            seen.insert($0.persistentModelID).inserted
        }
        var changed = 0
        let outstandingTransfers = Set(BackgroundDownloader.inFlightGUIDs)
        for podcast in missingPodcasts {
            if podcast.stableID?.isEmpty != false {
                _ = podcast.ensureStableID()
                changed += 1
            }
        }
        for episode in missingEpisodes {
            let oldID = episode.internalID
            let oldPublisher = episode.publisherIdentity
            _ = episode.ensureIdentity(podcast: episode.podcast)
            if episode.internalID != oldID || episode.publisherIdentity != oldPublisher {
                changed += 1
            }
            // Pre-identity builds keyed URLSession tasks by raw GUID. Capture
            // their unambiguous owner while the old store still cannot contain
            // cross-feed GUID collisions. This bridge outlives later imports.
            // Preserve shipped readiness for pre-provenance libraries.
            // "legacy" is truthful provenance: it says the exact model
            // descriptor was not recorded, without regressing the UI.
            if episode.processing == ProcessingState.ready,
               episode.analysisRevision == nil {
                let revision = episode.transcriptRevision ?? UUID().uuidString
                episode.transcriptRevision = revision
                episode.analysisRevision = "legacy"
                episode.analysisTranscriptRevision = revision
                episode.analysisPolicyVersion = "legacy-unrecorded"
                episode.analysisModelVersion = "legacy-unrecorded"
                episode.analysisAssetIdentity = episode.currentAssetIdentity
                episode.analysisBuildIdentity = "legacy-unrecorded"
                episode.analysisReleaseIdentity = "legacy-unrecorded"
                changed += 1
            }
        }
        if changed > 0 { try saveRequired("Migrate library identities") }

        // Publish cross-store transfer mappings only after the new identity is
        // durable. Repeating this small outstanding-transfer scan also closes
        // the crash window between the store save and UserDefaults write.
        let alreadyBound = BackgroundDownloader.resolvedEpisodeMappings
        for transferID in outstandingTransfers where alreadyBound[transferID] == nil {
            var descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.guid == transferID })
            descriptor.fetchLimit = 2
            let matches = try context.fetch(descriptor)
            if matches.count == 1, matches[0].internalID != nil {
                BackgroundDownloader.bindTransfer(
                    transferID, toEpisodeID: matches[0].episodeID)
            }
        }
        return changed
    }
}
