import Foundation

enum AdFusion {
    struct Interval: Equatable, Sendable {
        let start: Double
        let end: Double

        init(start: Double, end: Double) {
            self.start = start
            self.end = end
        }
    }

    struct Block: Equatable, Sendable {
        let start: Double
        let end: Double
        let includesLexical: Bool

        var hasLexical: Bool { includesLexical }
    }

    /// Returns the union used for scoring and display. Provenance is retained
    /// so a fused block can be attributed to lexical detection or the model.
    ///
    /// `mergeGapSeconds` is deliberately an argument rather than an engine
    /// constant. The engine policy owns the gap, while the default preserves
    /// the v2 algorithm and its existing callers/tests.
    static func union(lexical: [Interval], model: [Interval],
                      mergeGapSeconds: Double = 1.0) -> [Block] {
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

typealias AdInterval = AdFusion.Interval
