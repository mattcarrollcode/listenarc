import Foundation
import Observation

@MainActor
@Observable
final class EpisodeProgress {
    var value: PipelineProgress

    init(value: PipelineProgress = PipelineProgress()) {
        self.value = value
    }
}

/// Derives durable progress and owns the throttled live overlay. Finished
/// progress can disappear without changing readiness because the base value is
/// always reconstructed from the episode's persisted artifacts.
@MainActor
final class PipelineProgressPresenter {
    private var objects: [String: EpisodeProgress] = [:]
    private var pending: [String: PipelineProgress] = [:]
    private var flushTasks: [String: Task<Void, Never>] = [:]
    private var lastWrite: [String: Date] = [:]
    private static let writeInterval: TimeInterval = 0.25

    func progress(for episodeID: String) -> EpisodeProgress? {
        objects[episodeID]
    }

    func contains(_ episodeID: String) -> Bool {
        objects[episodeID] != nil
    }

    func set(_ episodeID: String, value: PipelineProgress) {
        let object = objects[episodeID] ?? EpisodeProgress()
        objects[episodeID] = object
        flushTasks.removeValue(forKey: episodeID)?.cancel()
        pending.removeValue(forKey: episodeID)
        object.value = value
        lastWrite[episodeID] = .now
    }

    func mutate(
        _ episodeID: String,
        immediate: Bool = false,
        _ body: (inout PipelineProgress) -> Void
    ) {
        let object = objects[episodeID] ?? EpisodeProgress()
        objects[episodeID] = object
        var current = pending[episodeID] ?? object.value
        body(&current)

        if immediate {
            flushTasks.removeValue(forKey: episodeID)?.cancel()
            pending.removeValue(forKey: episodeID)
            object.value = current
            lastWrite[episodeID] = .now
            return
        }

        pending[episodeID] = current
        let elapsed = Date.now.timeIntervalSince(lastWrite[episodeID] ?? .distantPast)
        if elapsed >= Self.writeInterval {
            flush(episodeID)
        } else if flushTasks[episodeID] == nil {
            let delay = Self.writeInterval - elapsed
            flushTasks[episodeID] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.flush(episodeID)
            }
        }
    }

    func flush(_ episodeID: String) {
        flushTasks.removeValue(forKey: episodeID)
        guard let value = pending.removeValue(forKey: episodeID) else { return }
        let object = objects[episodeID] ?? EpisodeProgress()
        objects[episodeID] = object
        object.value = value
        lastWrite[episodeID] = .now
    }

    func discardIfSuccessful(_ episodeID: String) {
        guard objects[episodeID]?.value.failure == nil else { return }
        objects.removeValue(forKey: episodeID)
        pending.removeValue(forKey: episodeID)
        flushTasks.removeValue(forKey: episodeID)?.cancel()
        lastWrite.removeValue(forKey: episodeID)
    }

    static func forecast(for episode: Episode, chapterStatus: ChapterWorkStatus? = nil) -> PipelineProgress {
        var progress = PipelineProgress()
        let bytes = Estimates.downloadBytes(
            duration: episode.duration, declared: episode.enclosureLength ?? 0)
        let hasTranscript = episode.transcriptJSON?.isEmpty == false
        let hasAnalysis = episode.processing == .ready
            && (episode.analysisRevision == nil
                || episode.artifactState.analysisIsCurrent)

        if episode.isDownloaded {
            progress.download.phase = .done
            progress.download.fraction = 1
            progress.download.eta = nil
        } else {
            progress.download.eta = bytes > 0 ? bytes / 2_000_000 : nil
        }
        if hasTranscript && episode.transcriptCompleteThrough == nil {
            progress.transcribe.phase = .done
            progress.transcribe.fraction = 1
            progress.transcribe.eta = nil
        } else {
            if episode.duration > 0,
               let checkpoint = episode.transcriptCompleteThrough {
                progress.transcribe.fraction = min(
                    1, max(0, checkpoint / episode.duration))
            }
            progress.transcribe.eta = Estimates.transcriptionSeconds(
                audioDuration: max(
                    0, episode.duration - (episode.transcriptCompleteThrough ?? 0)))
        }
        if hasAnalysis {
            progress.analyze.phase = .done
            progress.analyze.fraction = 1
            progress.analyze.eta = nil
        } else {
            progress.analyze.eta = Estimates.analysisSeconds(
                audioDuration: episode.duration)
        }

        if episode.processing == .failed {
            if progress.download.phase != .done {
                progress.download.phase = .failed
                progress.download.eta = nil
            } else if progress.transcribe.phase != .done {
                progress.transcribe.phase = .failed
                progress.transcribe.eta = nil
            } else if progress.analyze.phase != .done {
                progress.analyze.phase = .failed
                progress.analyze.eta = nil
            }
        }
        progress.chapters = ChapterPreparation.state(for: episode, status: chapterStatus)
        progress.isPaused = episode.processing == .paused
        return progress
    }
}

/// Thread-safe wrapper so progress callbacks arriving off the main actor can
/// share a single estimator.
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
