import AdDetectionCore
import Foundation
import SwiftData
import Observation
import LibraryTransferCore

enum ReprocessStage: Equatable {
    case adDetection
    case transcription
    case download
}

enum PreparationResult: String {
    case readyFull, readyDegraded, paused, failed, noWork
    @MainActor static func current(_ episode: Episode) -> Self {
        switch episode.processing {
        case .ready: return episode.analysisDegradation == nil ? .readyFull : .readyDegraded
        case .failed: return .failed
        case .paused: return .paused
        default: return .noWork
        }
    }
}

/// download → transcribe → find ads, in that order.
///
/// Ads come before chapters because ads gate playback and chapters don't
/// (plans/PLAN.md D4). Processing runs front-to-back so the head of the
/// episode — where pre-rolls live — is covered first. Chapters follow in
/// `ChapterWorker` once an episode is ready.
///
/// Every stage reports a fraction and an ETA. Before a stage starts the ETA is
/// predicted from the episode's duration (see `Estimates`); once it's running
/// the prediction is replaced by a measured rate.
@MainActor
@Observable
final class Pipeline {
    private(set) var lastError: String?
    private(set) var libraryTransferSuspended = false

    /// Quiesce every worker before changing existing episode artifacts. New
    /// admissions remain disabled until the importer has committed or failed.
    func suspendForLibraryTransfer() async {
        libraryTransferSuspended = true
        let running = Array(jobs.values)
        let pendingIDs = admission.running.union(admission.waiting).union(redetecting)
        for job in running { job.cancel() }
        await BackgroundDownloader.shared.cancelForLibraryTransfer()
        await chapterWork.suspendForLibraryTransfer()
        for job in running { await job.value }
        // finish() can promote a queued item while draining; start() deliberately
        // refuses it during import. Rebuild admission from durable intent later.
        admission = PreparationCoordinator()
        for id in pendingIDs {
            episodesByGUID.removeValue(forKey: id)
            for waiter in (completionWaiters.removeValue(forKey: id) ?? [:]).values { waiter.resume() }
            discardSuccessfulProgress(id)
        }
    }

    func resumeAfterLibraryTransfer() {
        libraryTransferSuspended = false
        chapterWork.resume()
        PreparationScheduler.reconcile(context: context, pipeline: self, reason: "library_transfer")
    }
    @ObservationIgnored private let progressPresenter = PipelineProgressPresenter()
    @ObservationIgnored private var admission = PreparationCoordinator()
    @ObservationIgnored private var redetecting: Set<String> = []
    /// Owns every chapter run; see `ChapterWorker`.
    let chapterWork: ChapterWorker
    private let context: ModelContext
    @ObservationIgnored private var episodesByGUID: [String: Episode] = [:]
    @ObservationIgnored private let transcriptionCapacity =
        TranscriptionCapacityCoordinator(capacity: maxConcurrentTranscriptions)
    @ObservationIgnored private var completionWaiters: [String: [String: CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var jobs: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var generations = PreparationGenerationRegistry()
    /// Episodes being deleted. In-flight work for them stops at its next
    /// checkpoint without reading their models again.
    @ObservationIgnored private var forgottenEpisodes: Set<String> = []


    nonisolated static let maxConcurrentJobs = 2
    static let maxConcurrentTranscriptions = 1

    init(
        context: ModelContext,
        chapterGenerator: any ChapterGenerating = FoundationModelsChapterGenerator(),
        chapterAdmitted: @escaping @MainActor (String) -> Bool
            = { BackgroundRuntime.admitsNew(.chapters, episode: $0) }
    ) {
        self.context = context
        chapterWork = ChapterWorker(
            context: context, generator: chapterGenerator, mayStart: chapterAdmitted)
        chapterWork.pipeline = self
    }

    func reportPersistenceFailure(_ message: String) {
        lastError = message
    }

    func clearLastError() {
        lastError = nil
    }

    /// Chapter work for an episode someone is looking at. Never awaited, so
    /// leaving the screen cannot cancel it.
    func requestChapters(_ episode: Episode, retry: Bool = false) {
        chapterWork.request(episode, retry: retry)
    }

    /// Stops every kind of work for episodes that are about to be deleted.
    /// Delayed callbacks for them return without touching their models.
    func forget(_ episodeIDs: Set<String>) {
        forgottenEpisodes.formUnion(episodeIDs)
        chapterWork.forget(episodeIDs)
        for id in episodeIDs where jobs[id] != nil || admission.isPending(id) {
            cancel(id)
        }
    }

    func isForgotten(_ episodeID: String) -> Bool {
        forgottenEpisodes.contains(episodeID)
    }

    /// Taking an episode off the queue withdraws a preparation that has not
    /// started. One already running continues: its checkpoints are durable
    /// and discarding them would only waste the work.
    func withdrawQueuedPreparation(_ episodeID: String) {
        guard admission.waiting.contains(episodeID) else { return }
        cancel(episodeID)
    }

    /// `explicit` marks Prepare now and reprocessing, which the scheduler
    /// ranks above the queue.
    @discardableResult
    func recordPreparationRequest(_ episode: Episode, explicit: Bool = false) -> Bool {
        let prior = episode.preparationRequestedAt
        let priorRetry = episode.preparationRetryNotBefore
        let priorExplicit = episode.explicitPreparationAt
        episode.preparationRequestedAt = .now
        episode.preparationRetryNotBefore = nil
        if explicit { episode.explicitPreparationAt = .now }
        do {
            try Persistence.saveRequired(
                context, operation: "Remember preparation request", pipeline: self)
            return true
        } catch {
            Diagnostics.emit("Pipeline.error", outcome: "failed", error: error)
            episode.preparationRequestedAt = prior
            episode.preparationRetryNotBefore = priorRetry
            episode.explicitPreparationAt = priorExplicit
            return false
        }
    }

    /// The store the scheduler plans against.
    var modelContext: ModelContext { context }

    func progress(for guid: String) -> EpisodeProgress? {
        progressPresenter.progress(for: guid)
    }
    /// List rows don't display an ETA for untouched, queued or failed items.
    /// Avoid reconstructing all four stages just to show a date and duration.
    func rowProgress(for episode: Episode) -> PipelineProgress? {
        switch episode.processing {
        case .none, .queued, .failed:
            if progress(for: episode.episodeID) == nil,
               chapterWork.status(for: episode.episodeID) == nil { return nil }
        default: break
        }
        return preparationProgress(for: episode)
    }

    /// One progress value for all four stages, including the chapter worker.
    func preparationProgress(for episode: Episode) -> PipelineProgress {
        let status = chapterWork.status(for: episode.episodeID)
        var value: PipelineProgress
        if let live = progress(for: episode.episodeID)?.value {
            value = live
            value.chapters = ChapterPreparation.state(for: episode, status: status)
        } else {
            value = PipelineProgressPresenter.forecast(for: episode, chapterStatus: status)
        }
        if status == .paused { value.isPaused = true }
        return value
    }

    func isRunning(_ guid: String) -> Bool {
        admission.isPending(guid) || redetecting.contains(guid)
    }
    func isTranscribing(_ guid: String) -> Bool { transcriptionCapacity.running.contains(guid) }
    /// Download, transcription, or detection is running or waiting.
    var hasActivePreparation: Bool {
        !admission.running.isEmpty || !admission.waiting.isEmpty || !redetecting.isEmpty
    }
    func diagnosticWorkers() -> String {
        episodesByGUID.values.map { episode in
            let ref = DiagnosticRecorder.shared.reference(episode.episodeID)
            let value = progress(for: episode.episodeID)?.value ?? Self.forecast(for: episode)
            return "\(ref):\(episode.processing):speech=\(isTranscribing(episode.episodeID)):checkpoint=\(episode.transcriptCompleteThrough ?? 0):fraction=\(value.transcribe.fraction)"
        }.sorted().joined(separator: ";")
    }

    /// What the whole pipeline will cost, before any of it has started.
    /// Lets the UI show "about 3 min" on an episode nobody has touched yet.
    static func forecast(for episode: Episode) -> PipelineProgress {
        PipelineProgressPresenter.forecast(for: episode)
    }

    /// Same work as `process`, but awaitable so a background task can hold its
    /// time slice until the episode is actually finished.
    @discardableResult
    func processAndWait(_ episode: Episode) async -> PreparationResult {
        process(episode)
        let guid = episode.episodeID
        let waiterID = UUID().uuidString
        await withTaskCancellationHandler {
            if isRunning(guid) {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume()
                    } else if isRunning(guid) {
                        completionWaiters[guid, default: [:]][waiterID] = continuation
                    } else {
                        continuation.resume()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.completionWaiters[guid]?.removeValue(forKey: waiterID)?.resume()
                Diagnostics.emit("preparation.waiter", outcome: "canceled", episode: guid,
                                 fields: ["reason": "observer_detached"])
            }
        }
        if isForgotten(guid) { return .noWork }
        return Task.isCancelled ? .paused : .current(episode)
    }

    /// `priority` orders the waiting line, lower first; see
    /// `PreparationScheduler`.
    func process(_ episode: Episode, priority: Int = .max) {
        guard !libraryTransferSuspended else { return }
        Diagnostics.emit("preparation.request", episode: episode.episodeID,
                         fields: ["state": "\(episode.processing)", "generation": episode.preparationGeneration ?? "none"])
        let guid = episode.episodeID
        // Detection-only reprocessing does not occupy the download/transcribe
        // admission queue, but it still owns this episode until its shared
        // detection task completes.
        guard !redetecting.contains(guid), !isForgotten(guid) else { return }
        episodesByGUID[guid] = episode

        switch admission.admit(guid, capacity: Self.maxConcurrentJobs, priority: priority) {
        case .duplicate:
            Diagnostics.emit("preparation.admission", outcome: "skipped", episode: guid, fields: ["reason": "duplicate"])
            // A more urgent request may have moved it up the line.
            renumberWaiting()
            return
        case .queued(let position):
            Diagnostics.emit("preparation.admission", outcome: "queued", episode: guid, fields: ["position": "\(position)"])
            setProgress(guid, value: Self.forecast(for: episode))
            mutate(guid, immediate: true) {
                $0.queuePosition = position
            }
            episode.processing = .queued
            do {
                try Persistence.saveRequired(
                    context, operation: "Queue pipeline job", pipeline: self)
            } catch {
                Diagnostics.emit("Pipeline.error", outcome: "failed", error: error)
                episode.processing = .none
                _ = admission.cancel(guid, capacity: Self.maxConcurrentJobs)
                episodesByGUID.removeValue(forKey: guid)
                mutate(guid, immediate: true) { $0.failure = error.localizedDescription }
                return
            }
            renumberWaiting()
            return
        case .started:
            start(episode)
        }
    }

    private func start(_ episode: Episode) {
        guard !libraryTransferSuspended else { return }
        let guid = episode.episodeID
        let generation = generations.begin(guid)
        episode.preparationGeneration = generation
        episodesByGUID[guid] = episode
        var value = Self.forecast(for: episode)
        value.queuePosition = nil
        setProgress(guid, value: value)

        let enclosure = episode.enclosureURL
        let audioDuration = episode.duration
        let declaredBytes = episode.enclosureLength ?? 0

        let job = Task { [weak self] in
            guard let self else { return }
            await Diagnostics.$episode.withValue(guid) {
            Diagnostics.emit("preparation.run", outcome: "started", fields: ["generation": generation])
            defer { self.finish(guid, generation: generation) }
            do {
                try Task.checkCancellation()
                // ── 1. Download ────────────────────────────────────────────
                if episode.verifiedLocalURL == nil {
                    if episode.localFileName != nil {
                        // A known-invalid cache may never block a later valid
                        // transfer or remain a durable successful reference.
                        let priorFileName = episode.localFileName
                        let priorEnclosureURL = episode.downloadedEnclosureURL
                        let priorDigest = episode.audioSHA256
                        episode.localFileName = nil
                        episode.audioSHA256 = nil
                        episode.downloadedEnclosureURL = nil
                        do {
                            try Persistence.saveRequired(
                                self.context,
                                operation: "Clear invalid cached audio",
                                pipeline: self)
                        } catch {
                            Diagnostics.emit("Pipeline.error", outcome: "failed", error: error)
                            episode.localFileName = priorFileName
                            episode.audioSHA256 = priorDigest
                            episode.downloadedEnclosureURL = priorEnclosureURL
                            throw error
                        }
                    }
                    self.mutate(guid) { $0.download.phase = .active }
                    episode.processing = .downloading

                    let estimator = RateBox()
                    let fileName = try await withBackgroundStage("download") {
                        try await PreparationStageServices.download(
                            episodeID: guid, legacyID: episode.guid,
                            from: enclosure
                        ) { received, total in
                            let expected = total > 0
                                ? Double(total)
                                : Estimates.downloadBytes(duration: audioDuration,
                                                          declared: declaredBytes)
                            let eta = estimator.tick(
                                Double(received),
                                remaining: max(0, expected - Double(received)))
                            Task { @MainActor in
                                guard self.isCurrentGeneration(
                                    generation, episodeID: guid) else { return }
                                self.mutate(guid) {
                                    $0.download.fraction = expected > 0
                                        ? min(1, Double(received) / expected) : 0
                                    $0.download.eta = eta
                                    $0.download.isEstimate = false
                                }
                            }
                        }
                    }
                    try self.requireCurrentGeneration(generation, episodeID: guid)
                    do {
                        try EpisodeRepository(
                            context: self.context, pipeline: self)
                            .commitDownload(
                                episode, fileName: fileName,
                                enclosureURL: enclosure)
                        BackgroundDownloader.clearInFlight(guid)
                    } catch { throw error }
                }
                self.mutate(guid) {
                    $0.download.phase = .done
                    $0.download.fraction = 1
                    $0.download.eta = nil
                }

                guard let audioURL = episode.verifiedLocalURL else {
                    throw PipelineError.missingAudio
                }
                try Task.checkCancellation()
                if episode.audioSHA256 == nil {
                    let hashing = Task.detached(priority: .utility) { try TransferFiles.digest(file: audioURL) }
                    let digest = try await withTaskCancellationHandler { try await hashing.value } onCancel: { hashing.cancel() }
                    try self.requireCurrentGeneration(generation, episodeID: guid)
                    try EpisodeRepository(context: self.context, pipeline: self).bindAudioDigest(digest, to: episode)
                }

                // ── 2. Transcribe ──────────────────────────────────────────
                let segments: [TranscriptSegment]
                if episode.hasCompatibleCompleteTranscript {
                    // Completion and exact-asset provenance are both required;
                    // eviction can leave a complete transcript of older bytes.
                    segments = try await PreparationStageServices.decodeTranscript(episode.transcriptJSON ?? Data())
                    try self.requireCurrentGeneration(generation, episodeID: guid)
                } else {
                    let acquired = await self.transcriptionCapacity.acquire(guid) {
                        position in
                        self.mutate(guid, immediate: true) {
                            $0.transcribe.phase = .waiting
                            $0.transcribe.eta = Estimates.transcriptionSeconds(
                                audioDuration: self.episodesByGUID[guid]?.duration ?? 0)
                            $0.queuePosition = position
                        }
                    }
                    guard acquired else { throw CancellationError() }
                    try self.requireCurrentGeneration(generation, episodeID: guid)
                    self.mutate(guid, immediate: true) { $0.queuePosition = nil }
                    self.renumberTranscriptionWaiters()
                    let transcription: TranscriptionService.Result
                    let checkpointCompatible = episode.transcriptTimebaseVersion == 2
                        && episode.transcriptCheckpointAsset == episode.currentAssetIdentity
                    let resumeOffset = checkpointCompatible ? (episode.transcriptCompleteThrough ?? 0) : 0
                    Diagnostics.emit("transcript.recovery", episode: guid, fields: [
                        "resume_seconds": "\(resumeOffset)", "compatible": "\(checkpointCompatible)",
                        "timebase": "2", "generation": generation])
                    do {
                        // Inside the `do`, so the slot is released on every exit.
                        // Cancelling between acquiring and here used to leak it,
                        // and with one transcription slot a single leak stops
                        // every later episode from ever transcribing.
                        defer {
                            self.transcriptionCapacity.release(guid)
                            self.renumberTranscriptionWaiters()
                        }
                        try Task.checkCancellation()
                        self.mutate(guid, immediate: true) {
                            $0.transcribe.phase = .active
                            $0.transcribe.fraction = audioDuration > 0
                                ? min(1, max(0, resumeOffset / audioDuration)) : 0
                            $0.isPaused = false
                        }
                        episode.processing = .transcribing

                        // Seed the estimator with the measured device rate so the
                        // very first ETA is sane rather than blank.
                        let estimator = RateBox(seed: Estimates.transcriptionRealtimeFactor)
                        transcription = try await withBackgroundStage("transcribe") {
                            try await PreparationStageServices.transcribe(
                                url: audioURL,
                                resumingFrom: resumeOffset,
                                languageCode: episode.podcast?.transcriptLanguageCode,
                                checkpoint: { batch, completeThrough in
                                    try self.requireCurrentGeneration(
                                        generation, episodeID: guid)
                                    // G1 — runtime loss never destroys work.
                                    // Each batch and its boundary share one save,
                                    // so no launch can observe an offset whose
                                    // transcript prefix was not also committed.
                                    let compatible = episode.transcriptTimebaseVersion == 2
                                        && episode.transcriptCheckpointAsset == episode.currentAssetIdentity
                                    let prior = compatible ? (episode.transcriptCompleteThrough ?? resumeOffset) : 0
                                    var saved = compatible ? transcriptSegments(episode) : []
                                    saved.append(contentsOf: batch.filter {
                                        $0.end > prior
                                    })
                                    let encoded = try TranscriptSegment.encode(saved)
                                    try EpisodeRepository(
                                        context: self.context, pipeline: self)
                                        .commitTranscriptCheckpoint(
                                            episode, data: encoded,
                                            completeThrough: completeThrough)
                                },
                                progress: { fraction in
                                    let handled = fraction * audioDuration
                                    let eta = estimator.tick(
                                        handled,
                                        remaining: max(0, audioDuration - handled))
                                    Task { @MainActor in
                                        guard self.isCurrentGeneration(
                                            generation, episodeID: guid) else { return }
                                        self.mutate(guid) {
                                            $0.transcribe.fraction = fraction
                                            $0.transcribe.eta = eta
                                            $0.transcribe.isEstimate = false
                                        }
                                    }
                                })
                        }
                    }
                    // Checked before the stitch below reads the episode: a
                    // superseded or deleted run must not touch its model.
                    try self.requireCurrentGeneration(generation, episodeID: guid)
                    // Rebuild from the prefix that existed on entry plus this
                    // complete resumed pass. Checkpoint callbacks may already
                    // have appended parts of the pass to the model, so using
                    // the entry boundary is what prevents duplicate seams.
                    segments = TranscriptionService.stitch(
                        completed: transcriptSegments(episode),
                        resumed: transcription.segments,
                        after: resumeOffset)
                    let priorTranscript = episode.transcriptJSON
                    let priorCheckpoint = episode.transcriptCompleteThrough
                    let priorTimebase = episode.transcriptTimebaseVersion
                    let priorCheckpointAsset = episode.transcriptCheckpointAsset
                    let priorRevision = episode.transcriptRevision
                    let priorDuration = episode.duration
                    let priorAnalysisRevision = episode.analysisRevision
                    let priorAnalysisTranscriptRevision = episode.analysisTranscriptRevision
                    let priorChapterInputRevision = episode.chapterInputRevision
                    episode.transcriptJSON = try TranscriptSegment.encode(segments)
                    episode.transcriptCompleteThrough = nil
                    episode.transcriptTimebaseVersion = 2
                    episode.transcriptCheckpointAsset = episode.currentAssetIdentity
                    episode.transcriptRevision = UUID().uuidString
                    episode.analysisRevision = nil
                    episode.analysisTranscriptRevision = nil
                    episode.chapterInputRevision = nil
                    if transcription.duration > 0 {
                        // AVAudioFile is the decoded file's authority. Feed
                        // metadata can omit dynamically inserted audio, so save
                        // this measured value before detection starts.
                        episode.duration = transcription.duration
                    }
                    do {
                        try Persistence.saveRequired(
                            self.context,
                            operation: "Complete episode transcript",
                            pipeline: self)
                        Diagnostics.emit("transcript.complete", outcome: "succeeded", fields: ["revision": episode.transcriptRevision ?? "unknown", "segments": "\(segments.count)"])
                    } catch {
                        Diagnostics.emit("Pipeline.error", outcome: "failed", error: error)
                        episode.transcriptJSON = priorTranscript
                        episode.transcriptCompleteThrough = priorCheckpoint
                        episode.transcriptTimebaseVersion = priorTimebase
                        episode.transcriptCheckpointAsset = priorCheckpointAsset
                        episode.transcriptRevision = priorRevision
                        episode.duration = priorDuration
                        episode.analysisRevision = priorAnalysisRevision
                        episode.analysisTranscriptRevision = priorAnalysisTranscriptRevision
                        episode.chapterInputRevision = priorChapterInputRevision
                        throw error
                    }
                }
                self.mutate(guid, immediate: true) {
                    $0.transcribe.phase = .done
                    $0.transcribe.fraction = 1
                    $0.transcribe.eta = nil
                }

                // ── 3. Find ads ────────────────────────────────────────────
                try Task.checkCancellation()
                self.mutate(guid, immediate: true) {
                    $0.analyze.phase = .active
                    $0.analyze.fraction = 0
                    $0.analyze.eta = Estimates.analysisSeconds(
                        audioDuration: episode.duration)
                }
                episode.processing = .analyzing

                // The engine owns lexical/model fusion and persistence. Keep
                // this call identical to the redetect path so a first pass
                // cannot disagree with a later re-run.
                let analysisEstimator = RateBox()
                try await withBackgroundStage("detect") { [self] in
                    try self.requireCurrentGeneration(generation, episodeID: guid)
                    try await self.detectAndPersist(
                        episode: episode, episodeID: guid, transcript: segments,
                        generation: generation
                    ) { [weak self] fraction in
                        guard let self,
                              self.isCurrentGeneration(
                                generation, episodeID: guid) else { return }
                        self.reportAnalysis(guid, fraction: fraction,
                                            estimator: analysisEstimator)
                    }
                }
                self.mutate(guid, immediate: true) {
                    $0.analyze.phase = .done
                    $0.analyze.fraction = 1
                    $0.analyze.eta = nil
                }
                if !self.isForgotten(guid) {
                    self.chapterWork.detectionDidComplete(episode)
                }
            } catch TranscriptionService.TranscriptionError.waitingForAssets {
                guard !self.isForgotten(guid) else { return }
                if episode.preparationGeneration == generation {
                    episode.preparationRetryNotBefore = Date(timeIntervalSinceNow: 1800)
                    self.pauseAfterCancellation(episode)
                    Diagnostics.emit("preparation.run", outcome: "paused", fields: ["reason": "waiting_for_assets", "generation": generation])
                }
            } catch is CancellationError {
                Diagnostics.emit("preparation.run", outcome: "canceled", fields: ["generation": generation])
                guard !self.isForgotten(guid) else { return }
                if episode.preparationGeneration == generation {
                    self.pauseAfterCancellation(episode)
                }
            } catch {
                Diagnostics.emit("Pipeline.error", outcome: "failed", error: error)
                Diagnostics.emit("preparation.run", outcome: "failed", fields: ["generation": generation], error: error)
                guard !self.isForgotten(guid),
                      episode.preparationGeneration == generation else { return }
                episode.processing = .failed
                // Timestamped, so automation retries this episode after a
                // backoff instead of excluding it permanently.
                episode.recordPreparationFailure()
                _ = Persistence.save(
                    self.context, operation: "Mark pipeline failure", pipeline: self)
                self.lastError = error.localizedDescription
                self.mutate(guid, immediate: true) {
                    $0.failure = error.localizedDescription
                    if $0.download.isActive { $0.download.phase = .failed }
                    if $0.transcribe.isActive { $0.transcribe.phase = .failed }
                    if $0.analyze.isActive { $0.analyze.phase = .failed }
                }
            }
            guard !self.isForgotten(guid) else { return }
            Diagnostics.emit("preparation.run_end", fields: ["state": "\(episode.processing)", "generation": generation])
            }
        }
        jobs[guid] = job
    }

    private func cancel(_ guid: String) {
        Diagnostics.emit("preparation.cancel", outcome: "canceled", episode: guid, fields: ["source": "pipeline_cancel_or_waiter"])
        let job = jobs.removeValue(forKey: guid)
        job?.cancel()
        transcriptionCapacity.cancel(guid)
        renumberTranscriptionWaiters()
        let waiters = completionWaiters.removeValue(forKey: guid) ?? [:]
        for waiter in waiters.values { waiter.resume() }
        let promoted = admission.cancel(guid, capacity: Self.maxConcurrentJobs)
        if !isForgotten(guid), let episode = episodesByGUID[guid], episode.processing == .queued {
            episode.processing = .none
            Persistence.save(context, operation: "Cancel queued pipeline job",
                             pipeline: self)
        }
        episodesByGUID.removeValue(forKey: guid)
        if job == nil {
            // A job cancelled while still waiting for a slot never ran, so no
            // `finish` will arrive to drop its progress bookkeeping. A running
            // job keeps its object until then, so its winding-down progress
            // writes cannot resurrect a stale object. A redetection likewise
            // keeps its `redetecting` marker until its task's defer runs; clearing
            // it here would allow a replacement job to start while the cancelled
            // task can still tear down bookkeeping for the same GUID.
            discardSuccessfulProgress(guid)
        }
        if let promoted, !isForgotten(promoted), let episode = episodesByGUID[promoted] {
            start(episode)
        }
        renumberWaiting()
    }

    /// Re-run detection on a stored transcript. After signal reuse, the
    /// 1,327-line/82-minute audit fixture measures 639 ms in a Debug iPhone 17
    /// Pro simulator run (down from 833 ms), entirely off the main actor. The
    /// v3 Core ML actor pass is measured separately by the release-parity test
    /// (7.21 s for its 783-line fixture under macOS Core ML; the physical-device
    /// release benchmark remains 0.862 s per 60 minutes of audio).
    func redetect(_ episode: Episode) {
        guard !libraryTransferSuspended else { return }
        let diagnosticSpan = DiagnosticSpan.begin("Pipeline.redetect")
        defer { diagnosticSpan?.end() }
        guard let data = episode.transcriptJSON else { return }
        let episodeID = episode.episodeID
        guard !redetecting.contains(episodeID),
              !admission.isPending(episodeID),
              !isForgotten(episodeID) else { return }
        redetecting.insert(episodeID)
        episodesByGUID[episodeID] = episode
        let priorProcessing = episode.processing
        let hadCurrentAnalysis = episode.artifactState.analysisIsCurrent

        // Keep the last durable detector result visible while the replacement
        // is computed. EpisodeRepository swaps derived rows and provenance in
        // one required save, so cancellation or inference/persistence failure
        // cannot turn a previously usable episode into a partial result.
        episode.processing = .analyzing
        var redetectProgress = Self.forecast(for: episode)
        redetectProgress.queuePosition = nil
        redetectProgress.analyze.phase = .active
        redetectProgress.analyze.fraction = 0
        redetectProgress.analyze.eta = Estimates.analysisSeconds(
            audioDuration: episode.duration)
        setProgress(episodeID, value: redetectProgress)
        Persistence.save(context, operation: "Start ad redetection", pipeline: self)
        let guid = episodeID
        let analysisEstimator = RateBox()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.redetecting.remove(guid)
                self.jobs.removeValue(forKey: guid)
                self.episodesByGUID.removeValue(forKey: guid)
                for waiter in (self.completionWaiters.removeValue(forKey: guid) ?? [:]).values {
                    waiter.resume()
                }
            }
            do {
                try Task.checkCancellation()
                let segments = try await PreparationStageServices.decodeTranscript(data)
                try await withBackgroundStage("detect", episodeID: guid) { [self] in
                    try await self.detectAndPersist(
                        episode: episode, episodeID: guid, transcript: segments
                    ) { [weak self] fraction in
                        self?.reportAnalysis(guid, fraction: fraction,
                                             estimator: analysisEstimator)
                    }
                }
                try Task.checkCancellation()
            } catch is CancellationError {
                guard !self.isForgotten(guid) else { return }
                episode.processing = hadCurrentAnalysis ? priorProcessing : .none
                Persistence.save(
                    self.context,
                    operation: "Cancel ad redetection",
                    pipeline: self)
                self.discardSuccessfulProgress(guid)
                return
            } catch {
                Diagnostics.emit("Pipeline.error", outcome: "failed", error: error)
                guard !self.isForgotten(guid) else { return }
                if hadCurrentAnalysis {
                    episode.processing = priorProcessing
                } else {
                    episode.processing = .failed
                    episode.recordPreparationFailure()
                }
                self.lastError = error.localizedDescription
                Persistence.save(
                    self.context,
                    operation: "Fail ad redetection",
                    pipeline: self)
                self.mutate(guid, immediate: true) {
                    $0.failure = error.localizedDescription
                    $0.analyze.phase = .failed
                    $0.analyze.eta = nil
                }
                return
            }
            guard !self.isForgotten(guid) else { return }
            // Candidates depend only on the transcript, so a new ad result
            // re-applies exclusions without another model run.
            self.chapterWork.detectionDidComplete(episode)
            self.discardSuccessfulProgress(episodeID)
        }
        jobs[guid] = task
    }

    /// Re-run a selected stage while keeping user-created ad segments and all
    /// annotations as durable ground truth.
    func reprocess(_ episode: Episode, from stage: ReprocessStage) {
        Diagnostics.emit("user.reprocess", episode: episode.episodeID, fields: ["stage": "\(stage)", "already_running": "\(isRunning(episode.episodeID))"])
        let guid = episode.episodeID
        guard !isRunning(guid) else { return }
        guard recordPreparationRequest(episode, explicit: true) else { return }
        // Silent: if the app leaves before this finishes, processing requests
        // carry the rest (G3, G4).
        defer {
            BackgroundWork.submitProcessingRequests(for: PreparationScheduler.plan(in: context))
        }

        switch stage {
        case .adDetection:
            redetect(episode)

        case .transcription, .download:
            // A chapter run reads the transcript this is about to replace.
            chapterWork.cancel([guid])
            let oldAudioURL: URL?
            do {
                oldAudioURL = try EpisodeRepository(
                    context: context, pipeline: self)
                    .resetForReprocess(episode, from: stage)
            } catch {
                Diagnostics.emit("Pipeline.error", outcome: "failed", error: error)
                lastError = error.localizedDescription
                return
            }
            if let oldAudioURL { try? FileManager.default.removeItem(at: oldAudioURL) }
            NotificationCenter.default.post(
                name: .listenArcEpisodeSegmentsDidChange, object: guid)
            NotificationCenter.default.post(
                name: .listenArcEpisodeChaptersDidChange, object: guid)
            process(episode, priority: PreparationScheduler.priority(of: episode))
        }
    }

    private func setProgress(_ guid: String, value: PipelineProgress) {
        progressPresenter.set(guid, value: value)
    }

    /// Byte and transcription callbacks can arrive much faster than a human
    /// can see. Keep the latest value, but publish it at most four times a
    /// second; stage transitions use `immediate` so terminal values never sit
    /// behind the limiter.
    private func mutate(_ guid: String, immediate: Bool = false,
                        _ body: (inout PipelineProgress) -> Void) {
        progressPresenter.mutate(guid, immediate: immediate, body)
    }

    /// Publishes an ad-stage checkpoint and converts the measured
    /// fraction-per-second into a real ETA, replacing the duration-based
    /// prediction the stage started with. Deliberately monotonic: the stage
    /// reports from two producers (model windows, then fusion) and a bar that
    /// slides backwards reads as a bug even when the number is honest.
    private func reportAnalysis(_ guid: String, fraction: Double,
                                estimator: RateBox) {
        // A window report hops to this actor, so it can land after the pass
        // finished and `discardSuccessfulProgress` dropped the job's progress.
        // `mutate` would recreate the object, resurrecting a ready episode as
        // "analyzing", so only report into one that is still live.
        guard progressPresenter.contains(guid) else { return }
        let clamped = min(max(fraction, 0), 1)
        let eta = estimator.tick(clamped, remaining: 1 - clamped)
        mutate(guid) {
            guard clamped > $0.analyze.fraction else { return }
            $0.analyze.fraction = clamped
            if let eta {
                $0.analyze.eta = eta
                $0.analyze.isEstimate = false
            }
        }
    }

    private func flushProgress(_ guid: String) {
        progressPresenter.flush(guid)
    }

    private func renumberTranscriptionWaiters() {
        for (index, episodeID) in
            transcriptionCapacity.waitingEpisodeIDs.enumerated() {
            mutate(episodeID, immediate: true) {
                $0.queuePosition = index + 1
            }
        }
    }

    private func renumberWaiting() {
        for (index, guid) in admission.waiting.enumerated() {
            mutate(guid, immediate: true) { $0.queuePosition = index + 1 }
        }
    }

    private func finish(_ guid: String, generation: String) {
        guard generations.finish(generation, for: guid) else { return }
        jobs.removeValue(forKey: guid)
        flushProgress(guid)
        let promoted = admission.finish(guid, capacity: Self.maxConcurrentJobs)
        let waiters = completionWaiters.removeValue(forKey: guid) ?? [:]
        for waiter in waiters.values { waiter.resume() }

        if let promoted, !isForgotten(promoted), let episode = episodesByGUID[promoted] {
            start(episode)
        }
        // Drop the finished job's bookkeeping. `episodesByGUID` holds a strong
        // reference to a SwiftData model, so leaving entries here would retain
        // every episode ever prepared for the lifetime of the process.
        episodesByGUID.removeValue(forKey: guid)
        discardSuccessfulProgress(guid)
        renumberWaiting()
        chapterWork.pipelineDidAdvance()
    }

    private func discardSuccessfulProgress(_ guid: String) {
        progressPresenter.discardIfSuccessful(guid)
    }

    /// Where the ad stage's bar stands after each part of the pass finishes.
    /// Weighted by measured cost: the per-window Core ML pass dominates, so it
    /// owns the widest span, and the engine's lexical/fusion pass — which has
    /// no checkpoints of its own — gets the remainder rather than a fabricated
    /// creep. An episode with no calibrated model skips straight from
    /// `analysisModelReady` to `analysisFusionStart`.
    private static let analysisPolicyLoaded: Double = 0.05
    private static let analysisModelReady: Double = 0.20
    private static let analysisFusionStart: Double = 0.80
    private static let analysisFusionDone: Double = 0.97

    /// Runs one complete, policy-driven detection pass and persists only the
    /// engine's final blocks. Model loading and inference are best effort: a
    /// missing/broken release must not prevent lexical detection from
    /// producing a result. The policy itself is required because it defines
    /// the engine's gates and fusion behaviour.
    ///
    /// `episodeID` is captured by the caller before any suspension. After each
    /// one, a deleted episode ends the pass before its model is read again.
    private func detectAndPersist(
        episode: Episode,
        episodeID: String,
        transcript: [TranscriptSegment],
        generation: String? = nil,
        progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }
    ) async throws {
        try Task.checkCancellation()
        let started = ProcessInfo.processInfo.systemUptime
        let release: AdDetectionReleaseSnapshot
        do {
            // This single actor call binds policy, model/tokenizer/config and
            // provenance to one release for the whole run. Activation cannot
            // interleave and produce a mixed-release result.
            release = try await AdModelStore.shared.detectionReleaseSnapshot()
        } catch {
            try ensureLive(episodeID)
            Diagnostics.emit("Pipeline.error", outcome: "failed", error: error)
            Diagnostics.emit("detection.release", outcome: "failed", episode: episodeID, error: error)
            throw PipelineError.missingDetectionPolicy
        }
        try ensureLive(episodeID)
        let policy = release.policy
        Diagnostics.emit("detection.release", outcome: "succeeded", episode: episodeID,
                         fields: ["release": release.identity, "segment_count": "\(transcript.count)"])
        try Task.checkCancellation()
        progress(Self.analysisPolicyLoaded)

        // Do not let model availability determine whether the lexical pass
        // runs. The adapter is an optional enhancement to the same engine
        // invocation, never a second producer of SwiftData segments.
        let adapter = release.adapter
        let modelReleaseIdentity = release.identity
        // Compiling or loading the Core ML release is the one part of this
        // stage the first episode after launch pays for and later ones don't.
        progress(Self.analysisModelReady)

        var modelProbabilities: [Double]?
        var trainedBoundaries = AdDetectionCore.AdSpanDecoder.Scores()
        var verificationContext: AdVerificationContext?
        var degradation: String?
        var modelIsCalibrated = false
        if let adapter {
            modelIsCalibrated = adapter.isCalibrated
            if modelIsCalibrated {
                do {
                    // Inference is the long pole; the detector reports one
                    // step per window and this maps that onto the stage's
                    // share of the bar. The callback arrives on the model
                    // actor, so hop before touching progress state.
                    let span = Self.analysisFusionStart - Self.analysisModelReady
                    let prediction = try await adapter.prediction(
                        for: transcript, episodeDuration: episode.duration > 0 ? episode.duration : nil
                    ) { window in
                        Task { @MainActor in
                            progress(Self.analysisModelReady + window * span)
                        }
                    }
                    modelProbabilities = prediction.probabilities
                    verificationContext = prediction.verificationContext
                    trainedBoundaries = .init(starts: prediction.boundaries.starts, ends: prediction.boundaries.ends,
                        deferVerification: adapter.hasVerifier && prediction.verificationContext != nil)
                    try ensureLive(episodeID)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try ensureLive(episodeID)
                    degradation = "inference_failed"
                    // A malformed output (including a wrong line count) is not a
                    // reason to drop lexical results. Ignore just this model pass.
                    Diagnostics.emit("detection.inference", outcome: "failed", episode: episodeID, error: error)
                    modelProbabilities = nil
                    modelIsCalibrated = false
                }
            } else {
                degradation = "uncalibrated_release"
                // Raw scores from an uncalibrated release are shadow-only. Do
                // not spend a Core ML pass on probabilities that the engine
                // is forbidden to consume.
                modelProbabilities = nil
            }
        } else {
            degradation = "model_unavailable"
            modelProbabilities = nil
        }

        progress(Self.analysisFusionStart)

        let duration = max(episode.duration, transcript.last?.end ?? 0)
        let emitModelOnly = modelIsCalibrated && AdModelSettings.skipModelBlocks
        let showTitle = episode.podcast?.title
        let detection = await Self.runDetection(
            transcript: transcript,
            episodeDuration: duration,
            modelProbabilities: modelProbabilities,
            policy: policy,
            modelIsCalibrated: modelIsCalibrated,
            emitModelOnly: emitModelOnly,
            showTitle: showTitle, trainedBoundaries: trainedBoundaries)
        try ensureLive(episodeID)
        try Task.checkCancellation()
        var result = detection.result
        if let adapter, adapter.hasVerifier {
            do {
                guard let verificationContext else { throw AdModelAdapterError.invalidVerificationContext }
                let scores = try await adapter.verify(result.blocks.map { .init(start: $0.start, end: $0.end) },
                                                      context: verificationContext)
                try ensureLive(episodeID)
                result = try result.applyingVerification(scores, threshold: adapter.verifierThreshold)
            } catch is CancellationError { throw CancellationError() }
            catch {
                try ensureLive(episodeID)
                degradation = "verification_failed"
                result = .init(blocks: [])
                Diagnostics.emit("detection.verification", outcome: "failed", episode: episodeID, error: error)
            }
        }
        Diagnostics.emit("detection.fusion", outcome: "succeeded", episode: episodeID,
                         fields: ["blocks": "\(result.blocks.count)", "calibrated": "\(modelIsCalibrated)", "model_consumed": "\(modelProbabilities != nil)"])
        progress(Self.analysisFusionDone)
        if let generation {
            try requireCurrentGeneration(generation, episodeID: episodeID)
        }

        let mayPersistModelOnly = modelIsCalibrated && emitModelOnly

        var committedSegments: [DetectionSegmentCommit] = []
        for block in result.blocks {
            // Keep this persistence-side guard even though uncalibrated scores
            // are withheld from the engine above. It protects this boundary
            // if a future engine policy exposes a diagnostic model-only block.
            guard block.source != .model || mayPersistModelOnly else { continue }

            committedSegments.append(DetectionSegmentCommit(
                start: block.start, end: block.end,
                evidence: block.evidence, source: block.source))
        }

        try EpisodeRepository(context: context, pipeline: self)
            .replaceDetectionResults(
                episode, segments: committedSegments,
                policyVersion: policy.policyVersion,
                modelVersion: modelProbabilities == nil
                    ? "model-none" : (adapter?.version ?? "model-unknown"),
                buildIdentity: AppVersion.sourceHash,
                releaseIdentity: modelReleaseIdentity, degradation: degradation)
        Estimates.recordAnalysis(
            seconds: ProcessInfo.processInfo.systemUptime - started,
            audioDuration: duration)
        completeDetectionPresentation(episode)
        // A foreground Send request must not wait for the app to background.
        WatchSync.shared.sync()
        Diagnostics.emit("detection.persist", outcome: "succeeded", episode: episodeID,
            fields: ["revision": episode.analysisRevision ?? "unknown", "transcript_revision": episode.analysisTranscriptRevision ?? "unknown", "state": "\(episode.processing)", "blocks": "\(committedSegments.count)"])
    }

    struct DetectionExecution: Sendable {
        let result: AdEngineResult
        let ranOnMainThread: Bool
    }

    nonisolated static func modelProvenanceVersion(
        rawVersion: String?, probabilitiesConsumed: Bool
    ) -> String {
        guard probabilitiesConsumed else { return "model-none" }
        let version = rawVersion?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
        guard !version.isEmpty else { return "model-unknown" }
        return version.hasPrefix("model-") ? version : "model-\(version)"
    }

    /// Pure, Sendable detection boundary used by production and performance
    /// tests. Core ML inference has already run on its actor before this call.
    nonisolated static func runDetection(
        transcript: [TranscriptSegment],
        episodeDuration: Double,
        modelProbabilities: [Double]?,
        policy: AdEnginePolicy,
        modelIsCalibrated: Bool,
        emitModelOnly: Bool,
        showTitle: String?,
        trainedBoundaries: AdDetectionCore.AdSpanDecoder.Scores = .init()
    ) async -> DetectionExecution {
        let output = await PreparationStageServices.detect(DetectionStageInput(
            transcript: transcript,
            episodeDuration: episodeDuration,
            modelProbabilities: modelProbabilities,
            policy: policy,
            modelIsCalibrated: modelIsCalibrated,
            emitModelOnly: emitModelOnly,
            showTitle: showTitle, trainedBoundaries: trainedBoundaries))
        return DetectionExecution(
            result: output.result, ranOnMainThread: output.ranOnMainThread)
    }

    private func completeDetectionPresentation(_ episode: Episode) {
        // Initial processing updates this stage immediately after the shared
        // helper returns; redetection has no outer stage wrapper, so complete
        // the progress object here as well. The assignment is idempotent for
        // the first-run path and keeps both paths observably equivalent.
        mutate(episode.episodeID, immediate: true) {
            $0.analyze.phase = .done
            $0.analyze.fraction = 1
            $0.analyze.eta = nil
        }
        NotificationCenter.default.post(
            name: .listenArcEpisodeSegmentsDidChange, object: episode.episodeID)
    }

    /// Cancellation is ordinary runtime loss, not a failed preparation. It
    /// preserves both the durable transcript prefix and the retry budget so a
    /// background or foreground pass can immediately resume it.
    func pauseAfterCancellation(_ episode: Episode) {
        episode.processing = .paused
        Persistence.save(context, operation: "Pause cancelled pipeline",
                         pipeline: self)
    }

    enum PipelineError: LocalizedError {
        case missingAudio
        case missingDetectionPolicy
        case supersededGeneration
        var errorDescription: String? {
            switch self {
            case .missingAudio: return "The episode audio couldn't be found after downloading."
            case .missingDetectionPolicy:
                return "Ad analysis could not run because no valid engine policy is available."
            case .supersededGeneration:
                return "A newer preparation replaced this work."
            }
        }
    }

    private func requireCurrentGeneration(
        _ generation: String, episodeID: String
    ) throws {
        guard isCurrentGeneration(generation, episodeID: episodeID) else {
            throw PipelineError.supersededGeneration
        }
    }

    private func isCurrentGeneration(
        _ generation: String, episodeID: String
    ) -> Bool {
        !forgottenEpisodes.contains(episodeID)
            && generations.accepts(generation, for: episodeID)
            && episodesByGUID[episodeID]?.preparationGeneration == generation
    }

    /// A deleted episode's pass ends as a cancellation, never a failure.
    private func ensureLive(_ episodeID: String) throws {
        if forgottenEpisodes.contains(episodeID) { throw CancellationError() }
    }
}
