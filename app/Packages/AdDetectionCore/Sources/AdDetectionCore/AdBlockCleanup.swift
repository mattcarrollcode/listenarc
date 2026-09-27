import Foundation

/// Rules applied to the final ad blocks, after the model and the engine.
///
/// 1. Ads less than 10 s apart are one break: the gap is skipped too (a
///    stitched break often leaves a legal line or URL between detections).
/// 2. An ad shorter than 10 s is dropped unless it is within the first or
///    last two minutes, where short sponsor stings are real.
public enum AdBlockCleanup {
    public static let maximumGapSeconds: Double = 10
    public static let minimumBlockSeconds: Double = 10
    public static let edgeSeconds: Double = 120

    /// The rules over any block type: `join` merges two blocks into one.
    public static func apply<Block>(_ blocks: [Block], duration: Double,
                                    start: (Block) -> Double, end: (Block) -> Double,
                                    join: (Block, Block) -> Block) -> [Block] {
        var merged: [Block] = []
        for block in blocks.sorted(by: { start($0) < start($1) }) {
            if let previous = merged.last, start(block) - end(previous) < maximumGapSeconds {
                merged[merged.count - 1] = join(previous, block)
            } else {
                merged.append(block)
            }
        }
        return merged.filter { block in
            end(block) - start(block) >= minimumBlockSeconds
                || start(block) < edgeSeconds
                || (duration > 0 && end(block) > duration - edgeSeconds)
        }
    }

    public static func apply(_ blocks: [AdEngineResult.Block],
                             duration: Double) -> [AdEngineResult.Block] {
        apply(blocks, duration: duration, start: \.start, end: \.end, join: join)
    }

    private static func join(_ a: AdEngineResult.Block, _ b: AdEngineResult.Block) -> AdEngineResult.Block {
        let lines: ClosedRange<Int>? = if let x = a.lineRange, let y = b.lineRange {
            min(x.lowerBound, y.lowerBound)...max(x.upperBound, y.upperBound)
        } else { a.lineRange ?? b.lineRange }
        return AdEngineResult.Block(
            start: min(a.start, b.start), end: max(a.end, b.end),
            confidence: max(a.confidence, b.confidence),
            source: a.source == b.source ? a.source : .model,
            evidence: Array(Set(a.evidence + b.evidence)).sorted() + ["rule:gap-bridged"],
            score: max(a.score, b.score), lineRange: lines)
    }
}
