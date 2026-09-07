import Foundation

struct DiagnosticTrainingRecord: Codable, Sendable {
    var sequence: UInt64 = 0
    var previous: String? = nil
    var launch: String? = nil
    var contextReference: String? = nil
    var timebaseVersion: Int? = nil
    var contextMissingReason: String? = nil
    let schema: Int
    let id: String
    let timestamp: Date
    let episode: String
    let subject: String
    let action: String
    let review: String
    let start: Double
    let end: Double
    let duration: Double
    let transcriptRevision: String?
    let analysisRevision: String?
    let release: String?
    let policy: String?
    let build: String?
    let asset: String?
    let language: String?
    let contextMissing: Bool
    let truncated: Bool
    var transcript: [Excerpt]
    var predictions: [Prediction]
    struct Excerpt: Codable, Sendable { let start: Double; let end: Double; let text: String }
    struct Prediction: Codable, Sendable { let id: String; let start: Double; let end: Double; let source: String; let review: String }
}

struct DiagnosticTrainingContext: Codable, Sendable {
    let transcript: [DiagnosticTrainingRecord.Excerpt]
    let predictions: [DiagnosticTrainingRecord.Prediction]
}

@MainActor
enum DiagnosticTraining {
    static func capture(episode: Episode, subject: @autoclosure () -> String, action: String,
                        start: Double, end: Double, review: String) {
        guard DiagnosticRecorder.shared.isEnabled else { return }
        guard let record = snapshot(episode: episode, subject: subject(), action: action,
                                    start: start, end: end, review: review) else {
            Diagnostics.emit("annotation.context", outcome: "failed", episode: episode.episodeID,
                             fields: ["reason": "invalid_span"])
            return
        }
        DiagnosticRecorder.shared.storeTraining(record)
        Diagnostics.emit("annotation.commit", outcome: "succeeded", episode: episode.episodeID,
                         fields: ["context": record.id, "action": action])
    }

    static func snapshot(episode: Episode, subject: String, action: String,
                         start: Double, end: Double, review: String) -> DiagnosticTrainingRecord? {
        guard start.isFinite, end.isFinite, start >= 0, end >= start,
              episode.duration.isFinite else { return nil }
        let segments = transcriptSegments(episode).filter {
            $0.start.isFinite && $0.end.isFinite && $0.start <= end + 60 && $0.end >= max(0, start - 60)
        }
        let excerpts = segments.prefix(64).map {
            DiagnosticTrainingRecord.Excerpt(start: $0.start, end: $0.end, text: String($0.text.prefix(512)))
        }
        var record = DiagnosticTrainingRecord(schema: 1, id: UUID().uuidString, timestamp: Date(),
            episode: DiagnosticRecorder.shared.reference(episode.episodeID),
            subject: DiagnosticRecorder.shared.reference(episode.episodeID + ":" + subject),
            action: action, review: review, start: start, end: end, duration: episode.duration,
            transcriptRevision: episode.transcriptRevision, analysisRevision: episode.analysisRevision,
            release: episode.analysisReleaseIdentity, policy: episode.analysisPolicyVersion,
            build: episode.analysisBuildIdentity, asset: episode.analysisAssetIdentity.map { DiagnosticRecorder.shared.reference($0) },
            language: episode.podcast?.transcriptLanguageCode, contextMissing: segments.isEmpty,
            truncated: segments.count > 64 || segments.contains { $0.text.count > 512 } || episode.adSegments.count > 256,
            transcript: excerpts, predictions: episode.adSegments.prefix(256).map {
                .init(id: DiagnosticRecorder.shared.reference(episode.episodeID + ":" + $0.diagnosticID),
                      start: $0.start, end: $0.end, source: String(describing: $0.source),
                      review: $0.override == .none ? "untouched" : String(describing: $0.override))
            })
        record.timebaseVersion = episode.transcriptTimebaseVersion
        record.contextMissingReason = segments.isEmpty ? "absent_transcript_context"
            : (episode.transcriptTimebaseVersion == 2 ? nil : "timebase_unverified")
        return record
    }
}
