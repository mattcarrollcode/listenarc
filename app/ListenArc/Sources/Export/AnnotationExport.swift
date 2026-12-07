import Foundation

enum AnnotationExport {
    struct Record: Codable {
        let schema: Int
        let episode: EpisodeRecord
        let detector: DetectionRecord
        let predictions: [PredictionRecord]
        let annotations: [AnnotationRecord]
        let transcript: [TranscriptRecord]
    }

    struct EpisodeRecord: Codable {
        let internalID: String
        let show: String
        let feedURL: String
        let guid: String
        let title: String
        let duration: Double
    }

    struct DetectionRecord: Codable {
        let detectorVersion: String
        let appVersion: String
        let runRevision: String?
        let transcriptRevision: String?
        let policyVersion: String?
        let modelVersion: String?
        let assetIdentity: String?
        let buildIdentity: String?
        let releaseIdentity: String?
        let generatedAt: Date?
    }

    struct PredictionRecord: Codable {
        let start: Double
        let end: Double
        let evidence: [String]
        let source: String
        /// `untouched` is not confirmation. Schema 1 called every non-rejected
        /// prediction confirmed; consumers must migrate that value to unknown
        /// unless a separate user action proves it.
        let review: String
    }

    struct AnnotationRecord: Codable {
        let start: Double
        let end: Double
        let type: String
        let category: String
        let source: String
        let needsReview: Bool
        let previousStart: Double?
        let previousEnd: Double?
        let assetIdentity: String?
        let transcriptRevision: String?
        let releaseIdentity: String?
    }

    struct TranscriptRecord: Codable {
        let start: Double
        let end: Double
        let text: String
        var words: [TranscriptWord]? = nil
    }

    /// Compatibility convenience for code that only displays an already
    /// validated export. The sharing flow uses the throwing entry point.
    static func build(episodes: [Episode]) -> String {
        (try? buildChecked(episodes: episodes)) ?? ""
    }

    static func buildChecked(episodes: [Episode]) throws -> String {
        let diagnosticSpan = DiagnosticSpan.begin("Export.AnnotationExport.buildChecked")
        defer { diagnosticSpan?.end() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try episodes.filter { !$0.annotations.isEmpty }.map { episode in
            let segments = transcriptSegments(episode)
            guard episode.duration.isFinite else {
                throw ExportError.invalidNumber("episode duration")
            }
            for segment in episode.adSegments {
                try validateSpan(segment.start, segment.end, label: "prediction")
            }
            for annotation in episode.annotations {
                try validateSpan(annotation.start, annotation.end, label: "annotation")
            }
            for segment in segments {
                try validateSpan(segment.start, segment.end, label: "transcript")
            }
            var windows: [ClosedRange<Double>] = episode.adSegments.map {
                ($0.start - 60)...($0.end + 60)
            }
            windows.append(contentsOf: episode.annotations.map {
                ($0.start - 60)...($0.end + 60)
            })
            let excerpt = segments.filter { segment in
                windows.contains { window in
                    segment.start <= window.upperBound
                        && segment.end >= window.lowerBound
                }
            }
            let record = Record(
                schema: 2,
                episode: EpisodeRecord(
                    internalID: episode.episodeID,
                    show: episode.podcast?.title ?? "",
                    feedURL: episode.podcast?.feedURL ?? "",
                    guid: episode.guid,
                    title: episode.title,
                    duration: episode.duration),
                detector: DetectionRecord(
                    detectorVersion: StructureModelVersion.detector,
                    appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"]
                        as? String ?? "0.1",
                    runRevision: episode.analysisRevision,
                    transcriptRevision: episode.analysisTranscriptRevision,
                    policyVersion: episode.analysisPolicyVersion,
                    modelVersion: episode.analysisModelVersion,
                    assetIdentity: episode.analysisAssetIdentity,
                    buildIdentity: episode.analysisBuildIdentity,
                    releaseIdentity: episode.analysisReleaseIdentity,
                    generatedAt: episode.analysisGeneratedAt),
                predictions: episode.adSegments
                    .filter { $0.source == .detector || $0.source == .model }
                    .map { segment in
                        PredictionRecord(
                            start: segment.start, end: segment.end,
                            evidence: segment.evidence,
                            source: segment.source == .model ? "model" : "detector",
                            review: reviewValue(segment.override))
                    },
                annotations: episode.annotations.map {
                    AnnotationRecord(
                        start: $0.start, end: $0.end, type: $0.kind,
                        category: $0.category, source: $0.sourceKind,
                        needsReview: $0.needsReview, previousStart: $0.previousStart, previousEnd: $0.previousEnd, assetIdentity: $0.capturedAssetIdentity,
                        transcriptRevision: $0.capturedTranscriptRevision, releaseIdentity: $0.capturedReleaseIdentity)
                },
                transcript: excerpt.map {
                    TranscriptRecord(start: $0.start, end: $0.end, text: $0.text, words: $0.words)
                })
            return String(decoding: try encoder.encode(record), as: UTF8.self)
        }.joined(separator: "\n")
    }

    static func write(
        _ contents: String,
        directory: URL = URL.documentsDirectory.appending(
            path: "exports", directoryHint: .isDirectory)
    ) throws -> URL {
        let diagnosticSpan = DiagnosticSpan.begin("Export.AnnotationExport.write")
        defer { diagnosticSpan?.end() }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let url = directory.appending(
            path: "listenarc-annotations-\(UUID().uuidString).jsonl")
        let staging = directory.appending(
            path: ".listenarc-export-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: staging) }
        // Foundation traps when `.atomic` and `.withoutOverwriting` are
        // combined. Write a private atomic staging file, then rename it to a
        // UUID destination; `moveItem` fails rather than replacing a collision.
        try Data(contents.utf8).write(to: staging, options: .atomic)
        try FileManager.default.moveItem(at: staging, to: url)
        return url
    }

    private static func reviewValue(_ value: UserOverride) -> String {
        switch value {
        case .none: "untouched"
        case .notAnAd: "rejected"
        case .adjusted: "adjusted"
        }
    }

    private static func validateSpan(
        _ start: Double, _ end: Double, label: String
    ) throws {
        guard start.isFinite, end.isFinite, end >= start else {
            throw ExportError.invalidNumber("\(label) interval")
        }
    }

    enum ExportError: LocalizedError, Equatable {
        case invalidNumber(String)
        var errorDescription: String? {
            switch self {
            case .invalidNumber(let field):
                "The export contains an invalid \(field)."
            }
        }
    }
}
