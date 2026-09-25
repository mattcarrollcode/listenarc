import Foundation

/// Deterministic edge refinement shared by the app and replay tooling.  A
/// learned edge model can replace the feature producer later; the output
/// contract remains an independent start/end distribution with uncertainty.
public enum NextGenBoundaryRefiner {
    public struct Policy: Codable, Equatable, Sendable {
        public var enabled: Bool = false
        public var contextSeconds: Double = 60
        public var maxShiftSeconds: Double = 60
        public var minimumEdgeConfidence: Double = 0.45
        public var boundaryEventPrior: Double = 0.02

        public init() {}

        private enum CodingKeys: String, CodingKey {
            case enabled, contextSeconds, maxShiftSeconds, minimumEdgeConfidence, boundaryEventPrior
        }

        public init(from decoder: Decoder) throws {
            self.init()
            let values = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
            contextSeconds = try values.decodeIfPresent(Double.self, forKey: .contextSeconds) ?? 60
            maxShiftSeconds = try values.decodeIfPresent(Double.self, forKey: .maxShiftSeconds) ?? 60
            minimumEdgeConfidence = try values.decodeIfPresent(Double.self, forKey: .minimumEdgeConfidence) ?? 0.45
            boundaryEventPrior = try values.decodeIfPresent(Double.self, forKey: .boundaryEventPrior) ?? 0.02
        }
    }

    public struct Edge: Codable, Equatable, Sendable {
        public let time: Double
        public let confidence: Double
        public let uncertainty: AdInterval
        public let sourceUnit: Int

        public init(time: Double, confidence: Double, uncertainty: AdInterval, sourceUnit: Int) {
            self.time = time
            self.confidence = confidence
            self.uncertainty = uncertainty
            self.sourceUnit = sourceUnit
        }
    }

    public static func refine(
        units: [NextGenEvidenceUnit],
        local: [NextGenLocalEvidence],
        temporal: [NextGenTemporalEvidence],
        result: NextGenDetectionResult,
        policy: Policy = .init(),
        minimumSkipConfidence: Double = 0.72
    ) -> NextGenDetectionResult {
        // The heuristic is retained for explicit ablations, not enabled by
        // default: measured development recall worsened after refinement.
        guard policy.enabled else { return result }
        guard !units.isEmpty, units.count == local.count,
              temporal.isEmpty || temporal.count == units.count else {
            return result
        }
        var refined = [NextGenCreative]()
        for creative in result.creatives {
            let left = edge(units: units, local: local, temporal: temporal,
                            point: creative.start, start: true, policy: policy)
            let right = edge(units: units, local: local, temporal: temporal,
                             point: creative.end, start: false, policy: policy)
            let start = max(0, min(left.time, right.time - 0.25))
            let end = min(units.last?.end ?? creative.end, max(right.time, start + 0.25))
            guard end > start else { continue }
            refined.append(NextGenCreative(
                id: creative.id,
                start: start,
                end: end,
                type: creative.type,
                sponsor: creative.sponsor,
                confidence: creative.confidence,
                startConfidence: left.confidence,
                endConfidence: right.confidence,
                unitIndices: creative.unitIndices))
        }
        let byID = Dictionary(uniqueKeysWithValues: refined.map { ($0.id, $0) })
        let blocks = result.blocks.map { block -> NextGenBlock in
            let children = block.creativeIDs.compactMap { byID[$0] }
            guard let first = children.first, let last = children.last else { return block }
            let edgeQuality = sqrt(max(0.000001,
                                       children.map(\.startConfidence).min()! *
                                       children.map(\.endConfidence).min()!))
            let skip = clamp(0.65 * block.skipConfidence + 0.35 * edgeQuality)
            return NextGenBlock(
                id: block.id,
                start: first.start,
                end: last.end,
                confidence: block.confidence,
                skipConfidence: skip,
                creativeIDs: block.creativeIDs,
                bridgeUnits: block.bridgeUnits,
                abstained: block.confidence < 0.45 || skip < policy.minimumEdgeConfidence)
        }
        let spans = blocks
            .filter { !$0.abstained && $0.skipConfidence >= minimumSkipConfidence }
            .map { AdInterval(start: $0.start, end: $0.end) }
        return NextGenDetectionResult(
            units: result.units,
            local: result.local,
            temporal: result.temporal,
            creatives: refined,
            blocks: blocks,
            skipSpans: spans,
            rejected: result.rejected,
            residualBlocks: result.residualBlocks,
            iterations: result.iterations,
            diagnostics: result.diagnostics.merging(["boundary_refiner": "deterministic-v1"]) { _, new in new })
    }

    private static func edge(
        units: [NextGenEvidenceUnit],
        local: [NextGenLocalEvidence],
        temporal: [NextGenTemporalEvidence],
        point: Double,
        start: Bool,
        policy: Policy
    ) -> Edge {
        let candidates = units.indices.filter {
            units[$0].end >= point - policy.maxShiftSeconds &&
                units[$0].start <= point + policy.maxShiftSeconds
        }
        let ids = candidates.isEmpty
            ? [units.indices.min { abs(units[$0].start - point) < abs(units[$1].start - point) }!]
            : candidates
        func ad(_ index: Int) -> Double {
            temporal.count == units.count
                ? temporal[index].adness
                : local[index].adness
        }
        func boundary(_ index: Int) -> Double {
            temporal.count == units.count
                ? (start ? temporal[index].adStart : temporal[index].adEnd)
                : (start ? local[index].adStart : local[index].adEnd)
        }
        var scored = ids.map { index -> (score: Double, index: Int, time: Double, edge: Double) in
            let before = units.indices.filter { $0 >= max(0, index - 4) && $0 < index }.map(ad)
            let after = units.indices.filter { $0 > index && $0 < min(units.count, index + 5) }.map(ad)
            let left = before.isEmpty ? 0 : before.reduce(0, +) / Double(before.count)
            let right = after.isEmpty ? ad(index) : ([ad(index)] + Array(after.prefix(2))).reduce(0, +) / Double(1 + min(2, after.count))
            let rightOfEnd = after.isEmpty ? 0 : after.reduce(0, +) / Double(after.count)
            let leftOfEnd = (Array(before.suffix(2)) + [ad(index)]).reduce(0, +) / Double(1 + min(2, before.count))
            let edgeValue = boundary(index)
            let margin = start ? (right - left) : (leftOfEnd - rightOfEnd)
            let time = start ? units[index].start : units[index].end
            let words = units[index].words
            let timing = words.isEmpty ? 0 : words.map(\.confidence).reduce(0, +) / Double(words.count)
            let score = 1.4 * (logit(edgeValue) - logit(policy.boundaryEventPrior)) + 2.0 * margin - min(3.0, abs(time - point) / 6.0) + 0.25 * timing
            return (score, index, time, edgeValue)
        }.sorted { $0.score > $1.score }
        let best = scored.removeFirst()
        let ambiguity = scored.first.map { clamp(1 - abs(best.score - $0.score) / 4) } ?? 0
        let probability = sigmoid(best.score)
        let confidence = clamp(probability * (1 - 0.35 * ambiguity))
        let times = ids.map { start ? units[$0].start : units[$0].end }
        return Edge(
            time: best.time,
            confidence: confidence,
            uncertainty: AdInterval(start: times.min() ?? best.time, end: times.max() ?? best.time),
            sourceUnit: best.index)
    }

    private static func clamp(_ value: Double) -> Double {
        max(0, min(1, value.isFinite ? value : 0))
    }

    private static func logit(_ value: Double) -> Double {
        let p = max(0.00001, min(0.99999, clamp(value)))
        return log(p) - log1p(-p)
    }

    private static func sigmoid(_ value: Double) -> Double {
        let bounded = max(-20, min(20, value))
        return 1 / (1 + exp(-bounded))
    }
}
