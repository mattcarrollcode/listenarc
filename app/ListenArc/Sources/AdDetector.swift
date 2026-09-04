import AdDetectionCore

/// Source-compatible app adapter for the shared pure detector package.
enum AdDetector {
    typealias Signal = AdDetectionCore.AdDetector.Signal
    typealias Block = AdDetectionCore.AdDetector.Block

    static let version = AdDetectionCore.AdDetector.version
    static let lookahead = AdDetectionCore.AdDetector.lookahead
    static let mergeGap = AdDetectionCore.AdDetector.mergeGap
    static let minSec = AdDetectionCore.AdDetector.minSec

    static func normalize(_ text: String) -> String {
        AdDetectionCore.AdDetector.normalize(text)
    }

    static func containsOpenerLanguage(_ text: String) -> Bool {
        AdDetectionCore.AdDetector.containsOpenerLanguage(text)
    }

    static func evidence(
        _ text: String,
        metadataTerms: [String] = [],
        followingText: String = ""
    ) -> Signal {
        AdDetectionCore.AdDetector.evidence(
            text, metadataTerms: metadataTerms, followingText: followingText)
    }

    static func signals(
        for segments: [TranscriptSegment],
        metadataTerms: [String] = []
    ) -> [Signal] {
        AdDetectionCore.AdDetector.signals(
            for: segments.map(\.detectionCoreValue),
            metadataTerms: metadataTerms)
    }

    static func detect(
        _ segments: [TranscriptSegment],
        lookahead: Int = lookahead,
        mergeGap: Int = mergeGap,
        minSec: Double = minSec,
        metadataTerms: [String] = []
    ) -> [Block] {
        AdDetectionCore.AdDetector.detect(
            segments.map(\.detectionCoreValue),
            lookahead: lookahead,
            mergeGap: mergeGap,
            minSec: minSec,
            metadataTerms: metadataTerms)
    }

    static func detect(
        _ segments: [TranscriptSegment],
        signals: [Signal],
        lookahead: Int = lookahead,
        mergeGap: Int = mergeGap,
        minSec: Double = minSec
    ) -> [Block] {
        AdDetectionCore.AdDetector.detect(
            segments.map(\.detectionCoreValue),
            signals: signals,
            lookahead: lookahead,
            mergeGap: mergeGap,
            minSec: minSec)
    }
}

extension TranscriptSegment {
    var detectionCoreValue: AdDetectionCore.TranscriptSegment {
        .init(start: start, end: end, text: text)
    }
}
