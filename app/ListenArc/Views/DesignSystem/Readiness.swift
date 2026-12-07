import Foundation

/// Where an episode stands on the way to being ready, as one value every
/// surface agrees on. The readiness ring draws it; rows and summaries phrase it.
enum Readiness: Equatable, Sendable {
    /// Download, transcription, ads, and chapters, each 0...1.
    struct Stages: Equatable, Sendable {
        var download: Double
        var transcribe: Double
        var ads: Double
        var chapters: Double

        init(download: Double = 0, transcribe: Double = 0, ads: Double = 0, chapters: Double = 0) {
            self.download = download
            self.transcribe = transcribe
            self.ads = ads
            self.chapters = chapters
        }

        init(_ progress: PipelineProgress) {
            func value(_ stage: StageState) -> Double {
                stage.isDone ? 1 : min(1, max(0, stage.fraction))
            }
            self.init(download: value(progress.download),
                      transcribe: value(progress.transcribe),
                      ads: value(progress.analyze),
                      chapters: progress.chapters.phase == .skipped ? 1 : value(progress.chapters))
        }

        /// The stage now under way, for labels.
        var current: String {
            if download < 1 { return "Downloading" }
            if transcribe < 1 { return "Transcribing" }
            if ads < 1 { return "Finding chapters and ads" }
            return "Writing chapter titles"
        }
    }

    case notPrepared
    /// Asked for, waiting its turn.
    case queued
    case preparing(Stages, paused: Bool)
    /// Audio, transcript, ads, and the chapter stage are complete.
    case ready
    /// Preparation failed; it needs a retry.
    case needsRetry

    /// `requested` is whether automatic preparation has promised this
    /// episode, so an episode waiting for its window reads as queued, not as
    /// untouched.
    @MainActor
    static func of(_ episode: Episode, progress: PipelineProgress?,
                   requested: Bool = false) -> Readiness {
        switch episode.processing {
        case .ready:
            let value = progress ?? Pipeline.forecast(for: episode)
            if value.chapters.phase == .failed { return .needsRetry }
            if value.isComplete { return .ready }
            return .preparing(Stages(value), paused: value.isPaused)
        case .failed:
            return .needsRetry
        case .queued:
            if let progress, progress.isWorking {
                return .preparing(Stages(progress), paused: false)
            }
            return .queued
        case .downloading, .transcribing, .analyzing, .paused:
            let value = progress ?? Pipeline.forecast(for: episode)
            let working = progress?.isWorking ?? false
            return .preparing(Stages(value), paused: !working)
        case .none:
            if let progress, progress.isWorking {
                return .preparing(Stages(progress), paused: false)
            }
            return requested ? .queued : .notPrepared
        }
    }

    var isReady: Bool { self == .ready }

    var accessibilityLabel: String {
        switch self {
        case .notPrepared: "Not prepared"
        case .queued: "Queued for preparation"
        case .preparing(let stages, let paused): paused ? "Paused" : stages.current
        case .ready: "Ready"
        case .needsRetry: "Couldn't prepare"
        }
    }
}

/// The one-line state of a set of episodes, such as the Queue.
struct ReadinessSummary: Equatable, Sendable {
    var ready = 0
    var preparing = 0
    var needsRetry = 0
    var notPrepared = 0

    init(_ states: [Readiness]) {
        for state in states {
            switch state {
            case .ready: ready += 1
            case .queued, .preparing: preparing += 1
            case .needsRetry: needsRetry += 1
            case .notPrepared: notPrepared += 1
            }
        }
    }

    var total: Int { ready + preparing + needsRetry + notPrepared }
    var allReady: Bool { total > 0 && ready == total }

    /// "All 4 ready", or "2 of 4 ready · 1 preparing · 1 needs a retry".
    var text: String {
        guard total > 0 else { return "Nothing up next" }
        if allReady { return total == 1 ? "Ready" : "All \(total) ready" }
        var parts = ["\(ready) of \(total) ready"]
        if preparing > 0 { parts.append("\(preparing) preparing") }
        if needsRetry > 0 {
            parts.append(needsRetry == 1 ? "1 needs a retry" : "\(needsRetry) need a retry")
        }
        if notPrepared > 0 { parts.append("\(notPrepared) not prepared") }
        return parts.joined(separator: " · ")
    }
}
