import Foundation

/// The ad model used by detection: a dense, word-level text model whose
/// decoded intervals the pipeline consumes directly.
protocol AdModelAdapter: Sendable {
    var version: String { get }
    var isCalibrated: Bool { get }

    /// Word-dense inference and decoded ad intervals, or nil when this
    /// release cannot produce them.
    func densePredictionIfAvailable(
        for transcript: [TranscriptSegment], episodeDuration: Double?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> ModernBERTDensePrediction?
}
