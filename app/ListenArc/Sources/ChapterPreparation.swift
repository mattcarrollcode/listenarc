import Foundation

/// The fourth preparation stage, reconstructed from durable results and the
/// same worker that owns chapter execution and resumable checkpoints.
@MainActor
enum ChapterPreparation {
    static func state(for episode: Episode, status: ChapterWorkStatus? = nil) -> StageState {
        var state = StageState()
        state.isEstimate = false
        if let ledger = episode.chapterLedger, ledger.chunkCount > 0, !ledger.isFinished {
            state.fraction = Double(ledger.nextChunk) / Double(ledger.chunkCount)
        }
        if let status {
            switch status {
            case .running(let completed, let total):
                state.phase = .active
                state.fraction = total > 0 ? Double(completed) / Double(total) : 0
            case .queued: state.message = "Queued"
            case .paused: state.message = "Paused"
            }
            return state
        }
        guard episode.processing == .ready else { return state }
        if !episode.chapters.isEmpty,
           episode.analysisRevision == nil || episode.artifactState.chaptersAreCurrent {
            state.phase = .done
            state.fraction = 1
            return state
        }
        guard episode.chapterAttemptRevision == ChapterService.attemptKey(
            transcriptRevision: episode.transcriptRevision) else { return state }
        switch episode.chapterOutcomeValue {
        case .complete?, .empty?:
            guard episode.analysisRevision == nil || episode.artifactState.chaptersAreCurrent else { return state }
            state.phase = .done
            state.fraction = 1
            if episode.chapterOutcomeValue == .empty { state.message = "None found" }
        case .unavailable?:
            state.phase = .skipped
            state.message = "Unavailable"
        case .failed?, .retryLater?:
            state.phase = .failed
            state.message = "Retry"
        case nil: break
        }
        return state
    }
}
