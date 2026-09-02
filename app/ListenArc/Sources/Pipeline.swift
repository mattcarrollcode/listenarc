import Foundation
import SwiftData
import Observation
import os

enum ReprocessStage: Equatable {
    case adDetection
    case transcription
    case download
}

@MainActor
@Observable
final class EpisodeProgress {
    var value: PipelineProgress

    init(value: PipelineProgress = PipelineProgress()) {
        self.value = value
    }
}

/// Admission is deliberately a value type so ordering and promotion can be
/// tested without SwiftData, tasks, or a simulator.
struct PipelineAdmission: Sendable, Equatable {
    enum Decision: Equatable {
        case duplicate
        case started
        case queued(position: Int)
    }

    private(set) var running: Set<String> = []
    private(set) var waiting: [String] = []

    mutating func admit(_ guid: String, capacity: Int) -> Decision {
        guard !running.contains(guid), !waiting.contains(guid) else { return .duplicate }
        if running.count < max(1, capacity) {
            running.insert(guid)
            return .started
        }
        waiting.append(guid)
        return .queued(position: waiting.count)
    }

    mutating func finish(_ guid: String, capacity: Int) -> String? {
        guard running.remove(guid) != nil else { return nil }
        guard running.count < max(1, capacity), !waiting.isEmpty else { return nil }
        let promoted = waiting.removeFirst()
        running.insert(promoted)
        return promoted
    }

    mutating func cancel(_ guid: String, capacity: Int) -> String? {
        if let index = waiting.firstIndex(of: guid) {
            waiting.remove(at: index)
            return nil
        }
        guard running.remove(guid) != nil else { return nil }
        guard running.count < max(1, capacity), !waiting.isEmpty else { return nil }
        let promoted = waiting.removeFirst()
        running.insert(promoted)
        return promoted
    }

    func isPending(_ guid: String) -> Bool {
        running.contains(guid) || waiting.contains(guid)
    }

    func position(of guid: String) -> Int? {
        guard let index = waiting.firstIndex(of: guid) else { return nil }
        return index + 1
    }
}

/// download → transcribe → find ads, in that order.
///
/// Ads come before chapters because ads gate playback and chapters don't
/// (plans/PLAN.md D4). Processing runs front-to-back so the head of the
/// episode — where pre-rolls live — is covered first.
///
/// Every stage reports a fraction and an ETA. Before a stage starts the ETA is
/// predicted from the episode's duration (see `Estimates`); once it's running
/// the prediction is replaced by a measured rate.
@MainActor
@Observable
final class Pipeline {
    private(set) var lastError: String?
    @ObservationIgnored private var progressObjects: [String: EpisodeProgress] = [:]
    @ObservationIgnored private var admission = PipelineAdmission()
    @ObservationIgnored private var redetecting: Set<String> = []
    @ObservationIgnored private var generatingChapters: Set<String> = []
    private let context: ModelContext
    @ObservationIgnored private var episodesByGUID: [String: Episode] = [:]
    @ObservationIgnored private var transcribing = 0
    @ObservationIgnored private var transcriptionWaiters: [(guid: String,
                                                               continuation: CheckedContinuation<Void, Never>?)] = []
    @ObservationIgnored private var completionWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var jobs: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingProgress: [String: PipelineProgress] = [:]
    @ObservationIgnored private var progressFlushTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastProgressWrite: [String: Date] = [:]
    private static let progressWriteInterval: TimeInterval = 0.25
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "ListenArc",
        category: "Pipeline")

    nonisolated static let maxConcurrentJobs = 2
    static let maxConcurrentTranscriptions = 1

    init(context: ModelContext) { self.context = context }

    func reportPersistenceFailure(_ message: String) {
        lastError = message
    }

    func clearLastError() {
        lastError = nil
    }

    func recordPreparationRequest(_ episode: Episode) {
        episode.preparationRequestedAt = .now
        Persistence.save(context, operation: "Remember preparation request",
                         pipeline: self)
    }

    func progress(for guid: String) -> EpisodeProgress? { progressObjects[guid] }
    func isRunning(_ guid: String) -> Bool {
        admission.isPending(guid) || redetecting.contains(guid)
    }

    /// What the whole pipeline will cost, before any of it has started.
    /// Lets the UI show "about 3 min" on an episode nobody has touched yet.
    static func forecast(for episode: Episode) -> PipelineProgress {
        var p = PipelineProgress()
        let bytes = Estimates.downloadBytes(duration: episode.duration,
                                            declared: episode.enclosureLength ?? 0)
        let hasTranscript = episode.transcriptJSON?.isEmpty == false
        let hasAnalysis = episode.processing == .ready

        if episode.isDownloaded {
            p.download.phase = .done
            p.download.fraction = 1
            p.download.eta = nil
        } else {
            // No measured network rate yet, so assume a modest 2 MB/s. This is
            // the weakest of the three estimates and is replaced within a
            // second of the download actually starting.
            p.download.eta = bytes > 0 ? bytes / 2_000_000 : nil
        }
        if hasTranscript && episode.transcriptCompleteThrough == nil {
            p.transcribe.phase = .done
            p.transcribe.fraction = 1
            p.transcribe.eta = nil
        } else {
            if episode.duration > 0,
               let checkpoint = episode.transcriptCompleteThrough {
                p.transcribe.fraction = min(1, max(0, checkpoint / episode.duration))
            }
            p.transcribe.eta = Estimates.transcriptionSeconds(
                audioDuration: max(
                    0, episode.duration - (episode.transcriptCompleteThrough ?? 0)))
        }
        if hasAnalysis {
            p.analyze.phase = .done
            p.analyze.fraction = 1
            p.analyze.eta = nil
        } else {
            p.analyze.eta = Estimates.analysisSeconds(
                audioDuration: episode.duration)
        }

        if episode.processing == .failed {
            if p.download.phase != .done {
                p.download.phase = .failed
                p.download.eta = nil
            } else if p.transcribe.phase != .done {
                p.transcribe.phase = .failed
                p.transcribe.eta = nil
            } else if p.analyze.phase != .done {
                p.analyze.phase = .failed
                p.analyze.eta = nil
            }
        }
        p.isPaused = episode.processing == .paused
        return p
    }

    /// Same work as `process`, but awaitable so a background task can hold its
    /// time slice until the episode is actually finished.
    func processAndWait(_ episode: Episode) async {
        process(episode)
        let guid = episode.guid
        await withTaskCancellationHandler {
            if isRunning(guid) {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume()
                    } else if isRunning(guid) {
                        completionWaiters[guid, default: []].append(continuation)
                    } else {
                        continuation.resume()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(guid) }
        }
        guard !Task.isCancelled else { return }
        await generateChaptersIfNeeded(episode)
    }

    func process(_ episode: Episode) {
        let guid = episode.guid
        // Detection-only reprocessing does not occupy the download/transcribe
        // admission queue, but it still owns this episode until its shared
        // detection task completes.
        guard !redetecting.contains(guid) else { return }
        episodesByGUID[guid] = episode

        switch admission.admit(guid, capacity: Self.maxConcurrentJobs) {
        case .duplicate:
            return
        case .queued(let position):
            setProgress(guid, value: Self.forecast(for: episode))
            mutate(guid, immediate: true) {
                $0.queuePosition = position
            }
            episode.processing = .queued
            Persistence.save(context, operation: "Queue pipeline job", pipeline: self)
            renumberWaiting()
            return
        case .started:
            start(episode)
        }
    }

    private func start(_ episode: Episode) {
        let guid = episode.guid
        episodesByGUID[guid] = episode
        var value = Self.forecast(for: episode)
        value.queuePosition = nil
        setProgress(guid, value: value)

        let enclosure = episode.enclosureURL
        let audioDuration = episode.duration
        let declaredBytes = episode.enclosureLength ?? 0

        let job = Task { [weak self] in
            guard let self else { return }
            defer { self.finish(guid) }
            do {
                try Task.checkCancellation()
                // ── 1. Download ────────────────────────────────────────────
                if episode.verifiedLocalURL == nil {
                    self.mutate(guid) { $0.download.phase = .active }
                    episode.processing = .downloading

                    let estimator = RateBox()
                    let fileName = try await withBackgroundStage("download") {
                        try await BackgroundDownloader.shared.download(
                            guid: guid, from: enclosure
                        ) { received, total in
                            let expected = total > 0
                                ? Double(total)
                                : Estimates.downloadBytes(duration: audioDuration,
                                                          declared: declaredBytes)
                            let eta = estimator.tick(
                                Double(received),
                                remaining: max(0, expected - Double(received)))
                            Task { @MainActor in
                                self.mutate(guid) {
                                    $0.download.fraction = expected > 0
                                        ? min(1, Double(received) / expected) : 0
                                    $0.download.eta = eta
                                    $0.download.isEstimate = false
                                }
                            }
                        }
                    }
                    episode.localFileName = fileName
                    Persistence.save(self.context, operation: "Save downloaded episode", pipeline: self)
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

                // ── 2. Transcribe ──────────────────────────────────────────
                let segments: [TranscriptSegment]
                if episode.transcriptJSON?.isEmpty == false,
                   episode.transcriptCompleteThrough == nil {
                    // A nil checkpoint is the compatibility contract for
                    // transcripts written before resumability existed: those
                    // blobs are complete and must not be analyzed a second time.
                    segments = transcriptSegments(episode)
                } else {
                    await self.acquireTranscriptionSlot(guid)
                    let transcription: TranscriptionService.Result
                    let resumeOffset = episode.transcriptCompleteThrough ?? 0
                    do {
                        // Inside the `do`, so the slot is released on every exit.
                        // Cancelling between acquiring and here used to leak it,
                        // and with one transcription slot a single leak stops
                        // every later episode from ever transcribing.
                        defer { self.releaseTranscriptionSlot(guid) }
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
                            try await TranscriptionService.transcribe(
                                url: audioURL,
                                resumingFrom: resumeOffset,
                                checkpoint: { batch, completeThrough in
                                    // G1 — runtime loss never destroys work.
                                    // Each batch and its boundary share one save,
                                    // so no launch can observe an offset whose
                                    // transcript prefix was not also committed.
                                    let prior = episode.transcriptCompleteThrough
                                        ?? resumeOffset
                                    var saved = transcriptSegments(episode)
                                    saved.append(contentsOf: batch.filter {
                                        $0.end > prior
                                    })
                                    guard let encoded = try? TranscriptSegment.encode(saved) else {
                                        return
                                    }
                                    episode.transcriptJSON = encoded
                                    episode.transcriptCompleteThrough = completeThrough
                                    Persistence.save(
                                        self.context,
                                        operation: "Checkpoint episode transcript",
                                        pipeline: self)
                                },
                                progress: { fraction in
                                    let handled = fraction * audioDuration
                                    let eta = estimator.tick(
                                        handled,
                                        remaining: max(0, audioDuration - handled))
                                    Task { @MainActor in
                                        self.mutate(guid) {
                                            $0.transcribe.fraction = fraction
                                            $0.transcribe.eta = eta
                                            $0.transcribe.isEstimate = false
                                        }
                                    }
                                })
                        }
                    }
                    // Rebuild from the prefix that existed on entry plus this
                    // complete resumed pass. Checkpoint callbacks may already
                    // have appended parts of the pass to the model, so using
                    // the entry boundary is what prevents duplicate seams.
                    segments = TranscriptionService.stitch(
                        completed: transcriptSegments(episode),
                        resumed: transcription.segments,
                        after: resumeOffset)
                    episode.transcriptJSON = try TranscriptSegment.encode(segments)
                    episode.transcriptCompleteThrough = nil
                    if transcription.duration > 0 {
                        // AVAudioFile is the decoded file's authority. Feed
                        // metadata can omit dynamically inserted audio, so save
                        // this measured value before detection starts.
                        episode.duration = transcription.duration
                    }
                    Persistence.save(
                        self.context,
                        operation: "Complete episode transcript",
                        pipeline: self)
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
                try await withBackgroundStage("detect") {
                    try await self.detectAndPersist(
                        episode: episode, transcript: segments
                    ) { [weak self] fraction in
                        self?.reportAnalysis(guid, fraction: fraction,
                                             estimator: analysisEstimator)
                    }
                }
                self.mutate(guid, immediate: true) {
                    $0.analyze.phase = .done
                    $0.analyze.fraction = 1
                    $0.analyze.eta = nil
                }
                Task { @MainActor [weak self] in
                    await self?.generateChaptersIfNeeded(episode)
                }
            } catch is CancellationError {
                self.pauseAfterCancellation(episode)
            } catch {
                episode.processing = .failed
                // Timestamped, so automation retries this episode after a
                // backoff instead of excluding it permanently.
                episode.recordPreparationFailure()
                Persistence.save(self.context, operation: "Mark pipeline failure", pipeline: self)
                self.lastError = error.localizedDescription
                self.mutate(guid, immediate: true) {
                    $0.failure = error.localizedDescription
                    if $0.download.isActive { $0.download.phase = .failed }
                    if $0.transcribe.isActive { $0.transcribe.phase = .failed }
                    if $0.analyze.isActive { $0.analyze.phase = .failed }
                }
            }
        }
        jobs[guid] = job
    }

    private func cancel(_ guid: String) {
        let job = jobs.removeValue(forKey: guid)
        job?.cancel()
        let waiters = completionWaiters.removeValue(forKey: guid) ?? []
        for waiter in waiters { waiter.resume() }
        let promoted = admission.cancel(guid, capacity: Self.maxConcurrentJobs)
        if let episode = episodesByGUID[guid], episode.processing == .queued {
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
        if let promoted, let episode = episodesByGUID[promoted] {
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
        guard let data = episode.transcriptJSON,
              let segments = try? JSONDecoder().decode([TranscriptSegment].self, from: data)
        else { return }
        guard !redetecting.contains(episode.guid),
              !admission.isPending(episode.guid) else { return }
        redetecting.insert(episode.guid)
        episodesByGUID[episode.guid] = episode

        // Remove stale detector/model output synchronously so the UI and
        // callers never observe the previous pass while the async model stage
        // is running. `detectAndPersist` repeats this idempotently immediately
        // before inserting the new engine result.
        deleteDetectorSegments(from: episode)
        episode.processing = .analyzing
        var redetectProgress = Self.forecast(for: episode)
        redetectProgress.queuePosition = nil
        redetectProgress.analyze.phase = .active
        redetectProgress.analyze.fraction = 0
        redetectProgress.analyze.eta = Estimates.analysisSeconds(
            audioDuration: episode.duration)
        setProgress(episode.guid, value: redetectProgress)
        Persistence.save(context, operation: "Start ad redetection", pipeline: self)
        // Redetection intentionally clears the old derived rows before the
        // async pass starts. Notify playback and transcript views now so they
        // cannot keep skipping a stale block while the replacement is being
        // computed; `finishDetection` posts again for the final result.
        NotificationCenter.default.post(
            name: .listenArcEpisodeSegmentsDidChange, object: episode.guid)
        let guid = episode.guid
        let analysisEstimator = RateBox()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.redetecting.remove(guid)
                self.jobs.removeValue(forKey: guid)
                self.episodesByGUID.removeValue(forKey: guid)
                for waiter in self.completionWaiters.removeValue(forKey: guid) ?? [] {
                    waiter.resume()
                }
            }
            do {
                try Task.checkCancellation()
                try await self.detectAndPersist(
                    episode: episode, transcript: segments
                ) { [weak self] fraction in
                    self?.reportAnalysis(guid, fraction: fraction,
                                         estimator: analysisEstimator)
                }
                try Task.checkCancellation()
            } catch is CancellationError {
                episode.processing = .none
                Persistence.save(
                    self.context,
                    operation: "Cancel ad redetection",
                    pipeline: self)
                return
            } catch {
                episode.processing = .failed
                episode.recordPreparationFailure()
                self.lastError = error.localizedDescription
                Persistence.save(
                    self.context,
                    operation: "Fail ad redetection",
                    pipeline: self)
                return
            }
            if episode.chapters.isEmpty {
                await self.generateChaptersIfNeeded(episode)
            }
            self.discardSuccessfulProgress(episode.guid)
        }
        jobs[guid] = task
    }

    /// Re-run a selected stage while keeping user-created ad segments and all
    /// annotations as durable ground truth.
    func reprocess(_ episode: Episode, from stage: ReprocessStage) {
        let guid = episode.guid
        guard !isRunning(guid) else { return }

        switch stage {
        case .adDetection:
            redetect(episode)

        case .transcription, .download:
            deleteDetectorSegments(from: episode)
            for chapter in Array(episode.chapters) {
                context.delete(chapter)
            }
            episode.transcriptJSON = nil
            episode.transcriptCompleteThrough = nil
            episode.processing = .none

            if stage == .download {
                if let audioURL = episode.localURL {
                    try? FileManager.default.removeItem(at: audioURL)
                }
                episode.localFileName = nil
            }

            Persistence.save(context, operation: "Reset episode processing", pipeline: self)
            NotificationCenter.default.post(
                name: .listenArcEpisodeSegmentsDidChange, object: guid)
            NotificationCenter.default.post(
                name: .listenArcEpisodeChaptersDidChange, object: guid)
            process(episode)
        }
    }

    /// Backfill navigation metadata without changing playback readiness. This
    /// is intentionally safe to call from the player UI and background work;
    /// it exits for old episodes that already have chapters.
    func generateChaptersIfNeeded(_ episode: Episode) async {
        guard episode.processing == .ready,
              episode.chapters.isEmpty,
              let _ = episode.transcriptJSON,
              !generatingChapters.contains(episode.guid) else { return }
        generatingChapters.insert(episode.guid)
        defer { generatingChapters.remove(episode.guid) }
        guard await ChapterService.isAvailable() else { return }

        let segments = transcriptSegments(episode)
        guard !segments.isEmpty else { return }
        let ads = episode.activeAdSegments.map { (start: $0.start, end: $0.end) }
        guard let generated = try? await ChapterService.generate(
            segments: segments, adSpans: ads) else { return }

        for chapter in Array(episode.chapters) { context.delete(chapter) }
        for candidate in generated {
            let chapter = Chapter(start: candidate.start, title: candidate.title)
            chapter.episode = episode
            context.insert(chapter)
        }
        Persistence.save(context, operation: "Save generated chapters", pipeline: self)
        NotificationCenter.default.post(
            name: .listenArcEpisodeChaptersDidChange, object: episode.guid)
    }

    private func setProgress(_ guid: String, value: PipelineProgress) {
        let object = progressObjects[guid] ?? EpisodeProgress()
        progressObjects[guid] = object
        progressFlushTasks.removeValue(forKey: guid)?.cancel()
        pendingProgress.removeValue(forKey: guid)
        object.value = value
        lastProgressWrite[guid] = .now
    }

    /// Byte and transcription callbacks can arrive much faster than a human
    /// can see. Keep the latest value, but publish it at most four times a
    /// second; stage transitions use `immediate` so terminal values never sit
    /// behind the limiter.
    private func mutate(_ guid: String, immediate: Bool = false,
                        _ body: (inout PipelineProgress) -> Void) {
        let object = progressObjects[guid] ?? EpisodeProgress()
        progressObjects[guid] = object
        var current = pendingProgress[guid] ?? object.value
        body(&current)

        if immediate {
            progressFlushTasks.removeValue(forKey: guid)?.cancel()
            pendingProgress.removeValue(forKey: guid)
            object.value = current
            lastProgressWrite[guid] = .now
            return
        }

        pendingProgress[guid] = current
        let elapsed = Date.now.timeIntervalSince(lastProgressWrite[guid] ?? .distantPast)
        if elapsed >= Self.progressWriteInterval {
            flushProgress(guid)
        } else if progressFlushTasks[guid] == nil {
            let delay = Self.progressWriteInterval - elapsed
            progressFlushTasks[guid] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.flushProgress(guid)
            }
        }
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
        guard progressObjects[guid] != nil else { return }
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
        progressFlushTasks.removeValue(forKey: guid)
        guard let value = pendingProgress.removeValue(forKey: guid) else { return }
        let object = progressObjects[guid] ?? EpisodeProgress()
        progressObjects[guid] = object
        object.value = value
        lastProgressWrite[guid] = .now
    }

    private func acquireTranscriptionSlot(_ guid: String) async {
        guard transcribing >= Self.maxConcurrentTranscriptions else {
            transcribing += 1
            return
        }

        transcriptionWaiters.append((guid: guid, continuation: nil))
        let position = transcriptionWaiters.count
        mutate(guid, immediate: true) {
            $0.transcribe.phase = .waiting
            $0.transcribe.eta = Estimates.transcriptionSeconds(
                audioDuration: episodesByGUID[guid]?.duration ?? 0)
            $0.queuePosition = position
        }

        await withCheckedContinuation { continuation in
            guard let index = transcriptionWaiters.firstIndex(where: { $0.guid == guid && $0.continuation == nil }) else {
                continuation.resume()
                return
            }
            transcriptionWaiters[index].continuation = continuation
        }
        mutate(guid, immediate: true) { $0.queuePosition = nil }
    }

    private func releaseTranscriptionSlot(_ guid: String) {
        transcribing = max(0, transcribing - 1)
        guard transcribing < Self.maxConcurrentTranscriptions,
              !transcriptionWaiters.isEmpty else { return }

        let waiter = transcriptionWaiters.removeFirst()
        transcribing += 1
        waiter.continuation?.resume()
        for (index, pending) in transcriptionWaiters.enumerated() {
            mutate(pending.guid, immediate: true) { $0.queuePosition = index + 1 }
        }
    }

    private func renumberWaiting() {
        for (index, guid) in admission.waiting.enumerated() {
            mutate(guid, immediate: true) { $0.queuePosition = index + 1 }
        }
    }

    private func finish(_ guid: String) {
        jobs.removeValue(forKey: guid)
        flushProgress(guid)
        let promoted = admission.finish(guid, capacity: Self.maxConcurrentJobs)
        let waiters = completionWaiters.removeValue(forKey: guid) ?? []
        for waiter in waiters { waiter.resume() }

        if let promoted, let episode = episodesByGUID[promoted] {
            start(episode)
        }
        // Drop the finished job's bookkeeping. `episodesByGUID` holds a strong
        // reference to a SwiftData model, so leaving entries here would retain
        // every episode ever prepared for the lifetime of the process.
        episodesByGUID.removeValue(forKey: guid)
        discardSuccessfulProgress(guid)
        renumberWaiting()
    }

    private func discardSuccessfulProgress(_ guid: String) {
        guard progressObjects[guid]?.value.failure == nil else { return }
        progressObjects.removeValue(forKey: guid)
        pendingProgress.removeValue(forKey: guid)
        progressFlushTasks.removeValue(forKey: guid)?.cancel()
        lastProgressWrite.removeValue(forKey: guid)
    }

    private func deleteDetectorSegments(from episode: Episode) {
        for segment in Array(episode.adSegments)
        where segment.source == .detector || segment.source == .model {
            context.delete(segment)
        }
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
    private func detectAndPersist(
        episode: Episode,
        transcript: [TranscriptSegment],
        progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }
    ) async throws {
        try Task.checkCancellation()
        guard let policy = await loadDetectionPolicy(for: episode.guid) else {
            // A missing or malformed imported policy must never make the
            // lexical detector disappear. `loadDetectionPolicy` makes one
            // direct bundled-policy attempt before giving up; this final
            // failure means the bundle itself is unavailable or invalid.
            finishDetection(for: episode)
            return
        }
        try Task.checkCancellation()
        progress(Self.analysisPolicyLoaded)

        // Do not let model availability determine whether the lexical pass
        // runs. The adapter is an optional enhancement to the same engine
        // invocation, never a second producer of SwiftData segments.
        var adapter: (any AdModelAdapter)?
        do {
            adapter = try await AdModelStore.shared.makeAdapter()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error(
                "Ad model unavailable for \(episode.guid, privacy: .public): \(error.localizedDescription, privacy: .public)")
            adapter = nil
        }
        // Compiling or loading the Core ML release is the one part of this
        // stage the first episode after launch pays for and later ones don't.
        progress(Self.analysisModelReady)

        var modelProbabilities: [Double]?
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
                    modelProbabilities = try await adapter.lineProbabilities(
                        for: transcript
                    ) { window in
                        Task { @MainActor in
                            progress(Self.analysisModelReady + window * span)
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // A malformed output (including a wrong line count) is not a
                    // reason to drop lexical results. Ignore just this model pass.
                    logger.error(
                        "Ad model inference failed for \(episode.guid, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    modelProbabilities = nil
                    modelIsCalibrated = false
                }
            } else {
                // Raw scores from an uncalibrated release are shadow-only. Do
                // not spend a Core ML pass on probabilities that the engine
                // is forbidden to consume.
                modelProbabilities = nil
            }
        } else {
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
            showTitle: showTitle)
        try Task.checkCancellation()
        let result = detection.result
        progress(Self.analysisFusionDone)

        let mayPersistModelOnly = modelIsCalibrated && emitModelOnly

        deleteDetectorSegments(from: episode)
        for block in result.blocks {
            // Keep this persistence-side guard even though uncalibrated scores
            // are withheld from the engine above. It protects this boundary
            // if a future engine policy exposes a diagnostic model-only block.
            guard block.source != .model || mayPersistModelOnly else { continue }

            let segment = AdSegment(
                start: block.start,
                end: block.end,
                evidence: block.evidence,
                source: block.source)
            segment.episode = episode
            context.insert(segment)
        }

        finishDetection(for: episode)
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
        showTitle: String?
    ) async -> DetectionExecution {
        let detectionTask = Task.detached(priority: .userInitiated) {
            let ranOnMainThread = currentThreadIsMain()
            let signals = AdDetector.signals(for: transcript)
            let lexical = AdDetector.detect(transcript, signals: signals)
            let result = AdEngine.detect(
                transcript: transcript,
                episodeDuration: episodeDuration,
                lexical: lexical,
                modelProbabilities: modelProbabilities,
                policy: policy,
                modelIsCalibrated: modelIsCalibrated,
                emitModelOnly: emitModelOnly,
                showTitle: showTitle,
                signals: signals)
            return DetectionExecution(result: result, ranOnMainThread: ranOnMainThread)
        }
        return await withTaskCancellationHandler {
            await detectionTask.value
        } onCancel: {
            detectionTask.cancel()
        }
    }

    /// Synchronous shim because Foundation marks `Thread.isMainThread`
    /// unavailable directly from async contexts.
    private nonisolated static func currentThreadIsMain() -> Bool {
        Thread.isMainThread
    }

    /// Imported policy files are user-provided runtime data and can be stale,
    /// truncated, or otherwise invalid. Keep the store's normal precedence,
    /// but recover to the shipped policy for this production path so a bad
    /// import cannot suppress lexical detection. The shared store remains
    /// strict for callers that need to report an invalid imported file; this
    /// boundary is deliberately fail-open to the known-good bundle.
    private func loadDetectionPolicy(for guid: String) async -> AdEnginePolicy? {
        do {
            return try await AdEnginePolicyStore.shared.load()
        } catch {
            logger.error(
                "Imported ad engine policy unavailable for \(guid, privacy: .public): \(error.localizedDescription, privacy: .public); falling back to bundle")
            do {
                return try AdEnginePolicy.loadBundled()
            } catch {
                logger.error(
                    "Bundled ad engine policy unavailable for \(guid, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
    }

    private func finishDetection(for episode: Episode) {
        episode.processing = .ready
        // Reaching ready fulfils the durable request; leaving the marker set
        // would make the queue drainer rediscover work that is already done.
        episode.preparationRequestedAt = nil
        // A run that reached the end clears any backoff an earlier attempt
        // left behind, so a later unrelated failure starts from one attempt
        // rather than inheriting a long wait.
        episode.clearPreparationFailures()
        Persistence.save(context, operation: "Save detected ad segments", pipeline: self)
        // Initial processing updates this stage immediately after the shared
        // helper returns; redetection has no outer stage wrapper, so complete
        // the progress object here as well. The assignment is idempotent for
        // the first-run path and keeps both paths observably equivalent.
        mutate(episode.guid, immediate: true) {
            $0.analyze.phase = .done
            $0.analyze.fraction = 1
            $0.analyze.eta = nil
        }
        NotificationCenter.default.post(
            name: .listenArcEpisodeSegmentsDidChange, object: episode.guid)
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
        var errorDescription: String? {
            switch self {
            case .missingAudio: return "The episode audio couldn't be found after downloading."
            }
        }
    }
}

/// Thread-safe wrapper so progress callbacks (which arrive off the main actor)
/// can share one estimator.
final class RateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var estimator: RateEstimator

    init(seed: Double? = nil) {
        estimator = RateEstimator(seed: seed)
    }

    func tick(_ value: Double, remaining: Double) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        estimator.update(value)
        return estimator.eta(remaining: remaining)
    }
}

func transcriptSegments(_ episode: Episode) -> [TranscriptSegment] {
    guard let data = episode.transcriptJSON else { return [] }
    return (try? JSONDecoder().decode([TranscriptSegment].self, from: data)) ?? []
}
