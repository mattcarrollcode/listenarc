import Foundation
import AdDetectionCore

/// Immutable input for the pure detection stage. SwiftData stays on the
/// pipeline's main actor; this value is all the detached work can observe.
struct DetectionStageInput: Sendable {
    let transcript: [TranscriptSegment]
    let episodeDuration: Double
    let modelProbabilities: [Double]?
    let policy: AdEnginePolicy
    let modelIsCalibrated: Bool
    let emitModelOnly: Bool
    let showTitle: String?
    var trainedBoundaries: AdDetectionCore.AdSpanDecoder.Scores = .init()
}

struct DetectionStageOutput: Sendable {
    let result: AdEngineResult
    let ranOnMainThread: Bool
}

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

    nonisolated static func detect(
        _ input: DetectionStageInput
    ) async -> DetectionStageOutput {
        let task = Task.detached(priority: .userInitiated) {
            let ranOnMainThread = currentThreadIsMain()
            let signals = AdDetector.signals(for: input.transcript)
            let lexical = AdDetector.detect(input.transcript, signals: signals)
            let result = AdEngine.detect(
                transcript: input.transcript,
                episodeDuration: input.episodeDuration,
                lexical: lexical,
                modelProbabilities: input.modelProbabilities,
                policy: input.policy,
                modelIsCalibrated: input.modelIsCalibrated,
                emitModelOnly: input.emitModelOnly,
                showTitle: input.showTitle,
                signals: signals, trainedBoundaries: input.trainedBoundaries)
            return DetectionStageOutput(
                result: result, ranOnMainThread: ranOnMainThread)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func currentThreadIsMain() -> Bool {
        Thread.isMainThread
    }
}

func transcriptSegments(_ episode: Episode) -> [TranscriptSegment] {
    guard let data = episode.transcriptJSON else { return [] }
    return (try? JSONDecoder().decode([TranscriptSegment].self, from: data)) ?? []
}
