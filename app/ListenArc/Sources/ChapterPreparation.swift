import Foundation

/// The fourth preparation stage, reconstructed from durable results and the
/// same worker that owns chapter execution and resumable checkpoints.
@MainActor
enum ChapterPreparation {
    static func state(for episode: Episode, status: ChapterWorkStatus? = nil) -> StageState {
        var state = StageState()
        state.isEstimate = false
        if let status {
            switch status {
            case .running(let completed, let total):
                state.phase = .active
                state.fraction = total > 0 ? Double(completed) / Double(total) : 0
            case .queued:
                state.fraction = savedFraction(for: episode)
                state.message = "Queued"
            case .paused:
                state.fraction = savedFraction(for: episode)
                state.message = "Paused"
            }
            return state
        }
        guard episode.processing == .ready else {
            state.fraction = savedFraction(for: episode)
            return state
        }
        if !episode.chapters.isEmpty,
           episode.analysisRevision == nil || episode.artifactState.chaptersAreCurrent {
            state.phase = .done
            state.fraction = 1
            return state
        }
        guard episode.chapterAttemptRevision == ChapterService.attemptKey(
            transcriptRevision: episode.transcriptRevision) else {
                state.fraction = savedFraction(for: episode)
                return state
            }
        switch episode.chapterOutcomeValue {
        case .complete?, .empty?:
            guard episode.analysisRevision == nil || episode.artifactState.chaptersAreCurrent else {
                state.fraction = savedFraction(for: episode)
                return state
            }
            state.phase = .done
            state.fraction = 1
            if episode.chapterOutcomeValue == .empty { state.message = "None found" }
        case .unavailable?:
            state.phase = .skipped
            state.message = "Unavailable"
        case .failed?, .retryLater?:
            state.fraction = savedFraction(for: episode)
            state.phase = .failed
            state.message = "Retry"
        case nil: state.fraction = savedFraction(for: episode)
        }
        return state
    }

    private static func savedFraction(for episode: Episode) -> Double {
        // Progress needs two integers, never the potentially large candidate
        // array. Finished rows and live running updates never decode a ledger.
        struct Cursor: Decodable { var chunkCount: Int; var nextChunk: Int }
        guard let data = episode.chapterLedgerJSON,
              let cursor = try? JSONDecoder().decode(Cursor.self, from: data),
              cursor.chunkCount > 0, cursor.nextChunk < cursor.chunkCount else { return 0 }
        return Double(cursor.nextChunk) / Double(cursor.chunkCount)
    }
}
