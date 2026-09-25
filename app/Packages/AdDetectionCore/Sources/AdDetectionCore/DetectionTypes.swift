import Foundation

/// One time-aligned transcript row consumed by the pure detector.
public struct TranscriptWordTiming: Codable, Sendable, Hashable {
    public var start: Double
    public var end: Double
    public var text: String
    public var confidence: Double

    public init(start: Double, end: Double, text: String, confidence: Double = 1.0) {
        self.start = start
        self.end = end
        self.text = text
        self.confidence = confidence
    }
}

public struct TranscriptSegment: Codable, Sendable, Hashable {
    public var start: Double
    public var end: Double
    public var text: String
    public var words: [TranscriptWordTiming]?

    public init(start: Double, end: Double, text: String, words: [TranscriptWordTiming]? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.words = words
    }
}

/// Provenance for an emitted detection block. Raw values match the app's
/// persisted `SegmentSource` values and are part of the replay contract.
public enum SegmentSource: Int, Codable, Sendable {
    case detector = 0
    case user
    case model = 2
}

enum AdFusion {
    struct Interval: Equatable, Sendable {
        let start: Double
        let end: Double
    }

    struct Block: Equatable, Sendable {
        let start: Double
        let end: Double
        let includesLexical: Bool
    }

    static func union(
        lexical: [Interval],
        model: [Interval],
        mergeGapSeconds: Double = 1.0
    ) -> [Block] {
        struct Candidate {
            let start: Double
            let end: Double
            let includesLexical: Bool
        }

        let candidates = (lexical.map {
            Candidate(start: $0.start, end: $0.end, includesLexical: true)
        } + model.map {
            Candidate(start: $0.start, end: $0.end, includesLexical: false)
        })
        .filter { $0.start.isFinite && $0.end.isFinite && $0.end >= $0.start }
        .sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.end != $1.end { return $0.end < $1.end }
            return $0.includesLexical && !$1.includesLexical
        }

        guard var current = candidates.first else { return [] }
        let mergeGap = mergeGapSeconds.isFinite ? max(0, mergeGapSeconds) : 0
        var result = [Block]()
        for candidate in candidates.dropFirst() {
            if candidate.start - current.end <= mergeGap {
                current = Candidate(
                    start: current.start,
                    end: max(current.end, candidate.end),
                    includesLexical: current.includesLexical || candidate.includesLexical)
            } else {
                result.append(Block(
                    start: current.start,
                    end: current.end,
                    includesLexical: current.includesLexical))
                current = candidate
            }
        }
        result.append(Block(
            start: current.start,
            end: current.end,
            includesLexical: current.includesLexical))
        return result
    }
}
