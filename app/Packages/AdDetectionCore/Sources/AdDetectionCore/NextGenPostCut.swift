import Foundation

public struct NextGenVerificationReport: Codable, Equatable, Sendable {
    public let iterations: Int
    public let residualBlocks: [NextGenBlock]
    public let repairedSpans: [AdInterval]
    public let unresolved: [String]

    public init(iterations: Int, residualBlocks: [NextGenBlock], repairedSpans: [AdInterval], unresolved: [String]) {
        self.iterations = iterations
        self.residualBlocks = residualBlocks
        self.repairedSpans = repairedSpans
        self.unresolved = unresolved
    }
}

/// Second-pass verification is a runtime contract, not an optional report.
/// The scorer closure is supplied by the app/model adapter so this pure core
/// remains independent of Core ML and can be replayed offline.
public enum NextGenPostCutVerifier {
    public static func verify(
        initial: NextGenDetectionResult,
        maxIterations: Int = 2,
        residualThreshold: Double = 0.78,
        rescore: @Sendable ([NextGenEvidenceUnit]) throws -> NextGenDetectionResult
    ) rethrows -> (result: NextGenDetectionResult, report: NextGenVerificationReport) {
        guard maxIterations >= 0, residualThreshold.isFinite, (0...1).contains(residualThreshold) else {
            return (initial, NextGenVerificationReport(iterations: 0, residualBlocks: [], repairedSpans: [], unresolved: ["invalid_policy"]))
        }
        var spans = initial.skipSpans
        var repaired = [AdInterval]()
        var unresolved = [String]()
        var residual = [NextGenBlock]()
        var candidate = initial
        var iterations = 0
        for iteration in 0...maxIterations {
            iterations = iteration + 1
            let masked = mask(units: initial.units, spans: spans)
            if masked.isEmpty { residual = []; break }
            candidate = try rescore(masked)
            residual = residualCandidates(candidate.blocks, removing: spans, threshold: residualThreshold)
            if residual.isEmpty || iteration == maxIterations { break }
            var changed = false
            for block in residual {
                let span = AdInterval(start: block.start, end: block.end)
                guard span.end > span.start, block.skipConfidence >= residualThreshold else {
                    unresolved.append("invalid_refinement:\(block.id)")
                    continue
                }
                if !spans.contains(where: { overlaps(span.start, span.end, $0.start, $0.end) }) {
                    spans.append(span)
                    repaired.append(span)
                    changed = true
                }
            }
            spans = union(spans)
            if !changed {
                unresolved.append(contentsOf: residual.map { "residual_not_repairable:\($0.id)" })
                break
            }
        }
        let extraBlocks = repaired.enumerated().map { index, span in
            NextGenBlock(id: "repair-\(index)-\(Int(span.start * 1000))",
                         start: span.start, end: span.end, confidence: residualThreshold,
                         skipConfidence: residualThreshold, creativeIDs: [], bridgeUnits: [],
                         abstained: false)
        }
        let final = NextGenDetectionResult(
            units: initial.units,
            local: initial.local,
            temporal: initial.temporal,
            creatives: initial.creatives,
            blocks: initial.blocks + extraBlocks,
            skipSpans: union(spans),
            rejected: initial.rejected + unresolved,
            residualBlocks: residual,
            iterations: iterations,
            diagnostics: initial.diagnostics.merging([
                "post_cut": "verified",
                "post_cut_residual_blocks": "\(residual.count)",
            ]) { _, new in new })
        return (final, NextGenVerificationReport(
            iterations: iterations,
            residualBlocks: residual,
            repairedSpans: repaired,
            unresolved: unresolved))
    }

    public static func mask(units: [NextGenEvidenceUnit], spans: [AdInterval]) -> [NextGenEvidenceUnit] {
        var kept = [NextGenEvidenceUnit]()
        for unit in units {
            for fragment in remaining(AdInterval(start: unit.start, end: unit.end), removing: spans) {
                let partial = fragment.start != unit.start || fragment.end != unit.end
                let words = unit.words.compactMap { word -> NextGenWordTiming? in
                    let a = max(fragment.start, word.start), b = min(fragment.end, word.end)
                    guard b > a else { return nil }
                    return NextGenWordTiming(text: word.text, start: a, end: b, confidence: word.confidence)
                }
                var quality = unit.quality
                if partial { quality["partial_audio_features"] = 1 }
                let cuts = union(spans)
                quality["virtual_context_start"] = fragment.start - cuts.reduce(0) { $0 + max(0, min(fragment.start, $1.end) - $1.start) }
                quality["virtual_context_end"] = fragment.end - cuts.reduce(0) { $0 + max(0, min(fragment.end, $1.end) - $1.start) }
                kept.append(NextGenEvidenceUnit(index: kept.count, start: fragment.start, end: fragment.end,
                    text: partial && !unit.words.isEmpty ? words.map(\.text).joined(separator: " ") : unit.text,
                    sourceIndices: unit.sourceIndices, words: words,
                    // A fragment is a different acoustic segment. Retain the
                    // quality flag until exact-source recomputation, but never
                    // expose the original whole-unit features/fingerprint.
                    audio: partial ? ["missing": 1] : unit.audio,
                    audioFingerprint: partial ? [] : unit.audioFingerprint, quality: quality))
            }
        }
        return kept.enumerated().map { index, unit in
            NextGenEvidenceUnit(index: index, start: unit.start, end: unit.end,
                                text: unit.text, sourceIndices: unit.sourceIndices,
                                words: unit.words, audio: unit.audio,
                                audioFingerprint: unit.audioFingerprint, quality: unit.quality)
        }
    }

    public static func remaining(_ interval: AdInterval, removing spans: [AdInterval]) -> [AdInterval] {
        var result = [AdInterval]()
        var cursor = interval.start
        for cut in union(spans) {
            if cut.end <= cursor { continue }
            if cut.start >= interval.end { break }
            if cut.start > cursor { result.append(AdInterval(start: cursor, end: min(cut.start, interval.end))) }
            cursor = max(cursor, cut.end)
        }
        if cursor < interval.end { result.append(AdInterval(start: cursor, end: interval.end)) }
        return result
    }

    public static func residualCandidates(_ blocks: [NextGenBlock], removing spans: [AdInterval], threshold: Double) -> [NextGenBlock] {
        blocks.filter { $0.confidence >= threshold && !$0.abstained }.flatMap { block in
            remaining(AdInterval(start: block.start, end: block.end), removing: spans).map { span in
                NextGenBlock(id: block.id, start: span.start, end: span.end,
                    confidence: block.confidence, skipConfidence: block.skipConfidence,
                    creativeIDs: block.creativeIDs, bridgeUnits: block.bridgeUnits, abstained: false)
            }
        }
    }

    private static func overlaps(_ leftStart: Double, _ leftEnd: Double,
                                 _ rightStart: Double, _ rightEnd: Double) -> Bool {
        max(leftStart, rightStart) < min(leftEnd, rightEnd)
    }

    private static func union(_ spans: [AdInterval]) -> [AdInterval] {
        let sorted = spans.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var result = [AdInterval]()
        for span in sorted {
            if let last = result.last, span.start <= last.end {
                result[result.count - 1] = AdInterval(start: last.start, end: max(last.end, span.end))
            } else {
                result.append(span)
            }
        }
        return result
    }
}
