import Foundation

enum PreparationStageServices {
    nonisolated static func decodeTranscript(_ data: Data) async throws -> [TranscriptSegment] {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try JSONDecoder().decode([TranscriptSegment].self, from: data)
        }
        let segments = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        return segments
    }

    @MainActor
    static func download(
        episodeID: String,
        legacyID: String,
        from enclosureURL: String,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> String {
        try await BackgroundDownloader.shared.download(
            guid: episodeID,
            legacyGUID: legacyID,
            from: enclosureURL,
            progress: progress)
    }

    @MainActor
    static func transcribe(
        url: URL,
        resumingFrom offset: TimeInterval,
        languageCode: String?,
        checkpoint: @MainActor @Sendable @escaping
            ([TranscriptSegment], TimeInterval) throws -> Void,
        progress: @Sendable @escaping (Double) -> Void
    ) async throws -> TranscriptionService.Result {
        try await TranscriptionService.transcribe(
            url: url,
            resumingFrom: offset,
            languageCode: languageCode,
            checkpoint: checkpoint,
            progress: progress)
    }
}

func transcriptSegments(_ episode: Episode) -> [TranscriptSegment] {
    guard let data = episode.transcriptJSON else { return [] }
    return (try? JSONDecoder().decode([TranscriptSegment].self, from: data)) ?? []
}
