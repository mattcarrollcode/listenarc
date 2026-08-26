import Foundation
import SwiftData
import Observation
import os

enum ReprocessStage: Equatable {
    case adDetection
    case transcription
    case download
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
    private(set) var progressByGUID: [String: PipelineProgress] = [:]
    private(set) var lastError: String?
    private var running: Set<String> = []
    private var generatingChapters: Set<String> = []
    private let context: ModelContext
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "ListenArc",
        category: "Pipeline")

    init(context: ModelContext) { self.context = context }

    func progress(for guid: String) -> PipelineProgress? { progressByGUID[guid] }
    func isRunning(_ guid: String) -> Bool { running.contains(guid) }

    /// What the whole pipeline will cost, before any of it has started.
    /// Lets the UI show "about 3 min" on an episode nobody has touched yet.
    static func forecast(for episode: Episode) -> PipelineProgress {
        var p = PipelineProgress()
        let bytes = Estimates.downloadBytes(duration: episode.duration,
                                            declared: episode.enclosureLength ?? 0)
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
        p.transcribe.eta = Estimates.transcriptionSeconds(audioDuration: episode.duration)
        p.analyze.eta = Estimates.analysisSeconds
        return p
    }

    /// Same work as `process`, but awaitable so a background task can hold its
    /// time slice until the episode is actually finished.
    func processAndWait(_ episode: Episode) async {
        process(episode)
        let guid = episode.guid
        while running.contains(guid) {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(400))
        }
        await generateChaptersIfNeeded(episode)
    }

    func process(_ episode: Episode) {
        let guid = episode.guid
        guard !running.contains(guid) else { return }
        running.insert(guid)

        let enclosure = episode.enclosureURL
        let audioDuration = episode.duration
        let declaredBytes = episode.enclosureLength ?? 0

        progressByGUID[guid] = Self.forecast(for: episode)

        Task { [weak self] in
            guard let self else { return }
            defer { self.running.remove(guid) }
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
                self.mutate(guid) { $0.transcribe.phase = .active }
                episode.processing = .transcribing

                // Seed the estimator with the measured device rate so the very
                // first ETA is sane rather than blank.
                let estimator = RateBox(seed: Estimates.transcriptionRealtimeFactor)
                let transcription = try await TranscriptionService.transcribe(url: audioURL) {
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
                let segments = transcription.segments
                if transcription.duration > 0 {
                    // AVAudioFile is the decoded file's authority. Feed
                    // metadata can omit dynamically inserted audio, so save
                    // this measured value before detection starts.
                    episode.duration = transcription.duration
                    try? self.context.save()
                }
                episode.transcriptJSON = try? JSONEncoder().encode(segments)
                self.mutate(guid) {
                    $0.transcribe.phase = .done
                    $0.transcribe.fraction = 1
                    $0.transcribe.eta = nil
                }

                // ── 3. Find ads ────────────────────────────────────────────
                self.mutate(guid) { $0.analyze.phase = .active }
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
                self.mutate(guid) {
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
                self.mutate(guid) {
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

    private func mutate(_ guid: String, _ body: (inout PipelineProgress) -> Void) {
        var current = progressByGUID[guid] ?? PipelineProgress()
        body(&current)
        progressByGUID[guid] = current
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
