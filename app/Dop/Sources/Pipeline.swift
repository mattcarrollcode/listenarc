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
    @ObservationIgnored private var generatingChapters: Set<String> = []
    private let context: ModelContext
    @ObservationIgnored private var episodesByGUID: [String: Episode] = [:]
    @ObservationIgnored private var transcribing = 0
    @ObservationIgnored private var transcriptionWaiters: [(guid: String,
                                                               continuation: CheckedContinuation<Void, Never>?)] = []
    @ObservationIgnored private var completionWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var pendingProgress: [String: PipelineProgress] = [:]
    @ObservationIgnored private var progressFlushTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastProgressWrite: [String: Date] = [:]
    private static let progressWriteInterval: TimeInterval = 0.25
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "ListenArc",
        category: "Pipeline")

    static let maxConcurrentJobs = 2
    static let maxConcurrentTranscriptions = 1

    init(context: ModelContext) { self.context = context }

    func progress(for guid: String) -> EpisodeProgress? { progressObjects[guid] }
    func isRunning(_ guid: String) -> Bool { admission.running.contains(guid) }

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
        if hasTranscript {
            p.transcribe.phase = .done
            p.transcribe.fraction = 1
            p.transcribe.eta = nil
        } else {
            p.transcribe.eta = Estimates.transcriptionSeconds(
                audioDuration: episode.duration)
        }
        if hasAnalysis {
            p.analyze.phase = .done
            p.analyze.fraction = 1
            p.analyze.eta = nil
        } else {
            p.analyze.eta = Estimates.analysisSeconds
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
        return p
    }

    /// Same work as `process`, but awaitable so a background task can hold its
    /// time slice until the episode is actually finished.
    func processAndWait(_ episode: Episode) async {
        process(episode)
        let guid = episode.guid
        if admission.isPending(guid) {
            await withCheckedContinuation { continuation in
                if admission.isPending(guid) {
                    completionWaiters[guid, default: []].append(continuation)
                } else {
                    continuation.resume()
                }
            }
        }
        await generateChaptersIfNeeded(episode)
    }

    func process(_ episode: Episode) {
        let guid = episode.guid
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
            try? context.save()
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

        Task { [weak self] in
            guard let self else { return }
            defer { self.finish(guid) }
            do {
                // ── 1. Download ────────────────────────────────────────────
                if episode.localURL == nil {
                    self.mutate(guid) { $0.download.phase = .active }
                    episode.processing = .downloading

                    let estimator = RateBox()
                    let fileName = try await BackgroundDownloader.shared.download(
                        guid: guid, from: enclosure
                    ) { received, total in
                        let expected = total > 0
                            ? Double(total)
                            : Estimates.downloadBytes(duration: audioDuration,
                                                      declared: declaredBytes)
                        let eta = estimator.tick(Double(received),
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
                    episode.localFileName = fileName
                    try? self.context.save()
                }
                self.mutate(guid) {
                    $0.download.phase = .done
                    $0.download.fraction = 1
                    $0.download.eta = nil
                }

                guard let audioURL = episode.localURL else {
                    throw PipelineError.missingAudio
                }

                // ── 2. Transcribe ──────────────────────────────────────────
                await self.acquireTranscriptionSlot(guid)
                let transcription: TranscriptionService.Result
                do {
                    defer { self.releaseTranscriptionSlot(guid) }
                    self.mutate(guid, immediate: true) { $0.transcribe.phase = .active }
                    episode.processing = .transcribing

                    // Seed the estimator with the measured device rate so the
                    // very first ETA is sane rather than blank.
                    let estimator = RateBox(seed: Estimates.transcriptionRealtimeFactor)
                    transcription = try await TranscriptionService.transcribe(url: audioURL) {
                        fraction in
                        let handled = fraction * audioDuration
                        let eta = estimator.tick(handled,
                                                 remaining: max(0, audioDuration - handled))
                        Task { @MainActor in
                            self.mutate(guid) {
                                $0.transcribe.fraction = fraction
                                $0.transcribe.eta = eta
                                $0.transcribe.isEstimate = false
                            }
                        }
                    }
                }
                let segments = transcription.segments
                if transcription.duration > 0 {
                    // AVAudioFile is the decoded file's authority. Feed
                    // metadata can omit dynamically inserted audio, so save
                    // this measured value before detection starts.
                    episode.duration = transcription.duration
                    try? self.context.save()
                }
                episode.transcriptJSON = try? JSONEncoder().encode(segments)
                self.mutate(guid, immediate: true) {
                    $0.transcribe.phase = .done
                    $0.transcribe.fraction = 1
                    $0.transcribe.eta = nil
                }

                // ── 3. Find ads ────────────────────────────────────────────
                self.mutate(guid, immediate: true) { $0.analyze.phase = .active }
                episode.processing = .analyzing

                let blocks = AdDetector.detect(segments)
                self.deleteDetectorSegments(from: episode)
                for block in blocks {
                    let segment = AdSegment(start: block.startSec, end: block.endSec,
                                            evidence: block.evidence)
                    segment.episode = episode
                    self.context.insert(segment)
                }

                // The model is deliberately a best-effort shadow stage. A
                // failed load or prediction must not hold an episode in work.
                await self.insertModelSegments(
                    for: episode,
                    transcript: segments,
                    lexical: blocks.map {
                        AdInterval(start: $0.startSec, end: $0.endSec)
                    })

                episode.processing = .ready
                try? self.context.save()
                NotificationCenter.default.post(
                    name: .listenArcEpisodeSegmentsDidChange, object: episode.guid)
                self.mutate(guid, immediate: true) {
                    $0.analyze.phase = .done
                    $0.analyze.fraction = 1
                    $0.analyze.eta = nil
                }
                Task { @MainActor [weak self] in
                    await self?.generateChaptersIfNeeded(episode)
                }
            } catch {
                episode.processing = .failed
                try? self.context.save()
                self.lastError = error.localizedDescription
                self.mutate(guid, immediate: true) {
                    $0.failure = error.localizedDescription
                    if $0.download.isActive { $0.download.phase = .failed }
                    if $0.transcribe.isActive { $0.transcribe.phase = .failed }
                    if $0.analyze.isActive { $0.analyze.phase = .failed }
                }
            }
        }
    }

    /// Re-run detection on a stored transcript. 31 ms measured, so it's fine to
    /// call this after any detector change.
    func redetect(_ episode: Episode) {
        guard let data = episode.transcriptJSON,
              let segments = try? JSONDecoder().decode([TranscriptSegment].self, from: data)
        else { return }
        deleteDetectorSegments(from: episode)
        let blocks = AdDetector.detect(segments)
        for block in blocks {
            let segment = AdSegment(start: block.startSec, end: block.endSec,
                                    evidence: block.evidence)
            segment.episode = episode
            context.insert(segment)
        }
        try? context.save()
        NotificationCenter.default.post(
            name: .listenArcEpisodeSegmentsDidChange, object: episode.guid)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.insertModelSegments(
                for: episode,
                transcript: segments,
                lexical: blocks.map {
                    AdInterval(start: $0.startSec, end: $0.endSec)
                })
            try? self.context.save()
            NotificationCenter.default.post(
                name: .listenArcEpisodeSegmentsDidChange, object: episode.guid)
            if episode.chapters.isEmpty {
                await self.generateChaptersIfNeeded(episode)
            }
        }
    }

    /// Re-run a selected stage while keeping user-created ad segments and all
    /// annotations as durable ground truth.
    func reprocess(_ episode: Episode, from stage: ReprocessStage) {
        let guid = episode.guid
        guard !admission.isPending(guid) else { return }

        switch stage {
        case .adDetection:
            redetect(episode)

        case .transcription, .download:
            deleteDetectorSegments(from: episode)
            for chapter in Array(episode.chapters) {
                context.delete(chapter)
            }
            episode.transcriptJSON = nil
            episode.processing = .none

            if stage == .download {
                if let audioURL = episode.localURL {
                    try? FileManager.default.removeItem(at: audioURL)
                }
                episode.localFileName = nil
            }

            try? context.save()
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
        try? context.save()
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
        // `progressObjects` deliberately survives: the UI still reads a
        // finished episode's failure text from it.
        episodesByGUID.removeValue(forKey: guid)
        lastProgressWrite.removeValue(forKey: guid)
        renumberWaiting()
    }

    private func deleteDetectorSegments(from episode: Episode) {
        for segment in Array(episode.adSegments)
        where segment.source == .detector || segment.source == .model {
            context.delete(segment)
        }
    }

    private func insertModelSegments(
        for episode: Episode,
        transcript: [TranscriptSegment],
        lexical: [AdInterval]
    ) async {
        let availability = await AdModelStore.shared.availability()
        switch availability {
        case .absent:
            return
        case .failed(let reason):
            logger.error(
                "Ad model unavailable for \(episode.guid, privacy: .public): \(reason, privacy: .public)")
            return
        case .ready:
            break
        }

        do {
            let modelConfig = try await AdModelStore.shared.configuration()
            let detector = try await AdModelStore.shared.makeDetector()
            let result = try await detector.detect(transcript)

            for block in result.blocks {
                let coveredByLexical = lexical.contains {
                    block.startSec >= $0.start && block.endSec <= $0.end
                }
                guard !coveredByLexical else { continue }

                let probability = block.confidence.isFinite
                    ? min(max(block.confidence, 0), 1)
                    : 0
                let segment = AdSegment(
                    start: block.startSec,
                    end: block.endSec,
                    confidence: Int((probability * 100).rounded()),
                    evidence: [String(format: "model p=%.2f", probability)],
                    source: .model,
                    detectorVersion: modelConfig.modelVersion)
                segment.episode = episode
                context.insert(segment)
            }
        } catch {
            logger.error(
                "Ad model stage failed for \(episode.guid, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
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
