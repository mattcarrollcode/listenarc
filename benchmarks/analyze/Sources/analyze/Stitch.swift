import Foundation

struct AdSpan: Codable, Equatable {
    var startLine: Int
    var endLine: Int
    var startSec: Double
    var endSec: Double
    var category: String
    var advertiser: String
    var confidence: Int
    var sourceChunks: [Int]
    var text: String
}

struct Chapter: Codable, Equatable {
    var startLine: Int
    var startSec: Double
    var title: String
    var sourceChunk: Int
}

struct Violation: Codable {
    var chunkId: Int
    var kind: String
    var detail: String
}

enum Stitcher {
    /// Maps a model-reported line-ID range onto real timestamps, rejecting or
    /// clamping anything outside the chunk the model was actually shown.
    static func resolve(startLine: Int, endLine: Int, chunk: Chunk,
                        segments: [TranscriptSegment],
                        violations: inout [Violation]) -> (Int, Int)? {
        var s = startLine, e = endLine
        if s > e { swap(&s, &e); violations.append(Violation(chunkId: chunk.id, kind: "reversedRange", detail: "\(startLine)>\(endLine)")) }
        let lo = chunk.contextStartIdx, hi = chunk.bodyEndIdx
        if s < lo || e > hi {
            violations.append(Violation(chunkId: chunk.id, kind: "outOfRange",
                                        detail: "got L\(s)-L\(e), chunk covers L\(lo)-L\(hi)"))
            s = min(max(s, lo), hi); e = min(max(e, lo), hi)
        }
        // A span lying entirely in the replayed context was already judged by the
        // previous chunk; drop it rather than double counting.
        if e < chunk.bodyStartIdx {
            violations.append(Violation(chunkId: chunk.id, kind: "entirelyInContext",
                                        detail: "L\(s)-L\(e)"))
            return nil
        }
        guard s >= 0, e < segments.count, s <= e else {
            violations.append(Violation(chunkId: chunk.id, kind: "unresolvable", detail: "L\(s)-L\(e)"))
            return nil
        }
        return (s, e)
    }

    /// Union spans that overlap or sit directly next to each other. This is what
    /// repairs an ad that was split across a chunk boundary, and what removes the
    /// duplicate produced by the overlap window.
    static func mergeAds(_ input: [AdSpan], segments: [TranscriptSegment], gapLines: Int = 1) -> [AdSpan] {
        guard !input.isEmpty else { return [] }
        let sorted = input.sorted { $0.startLine < $1.startLine }
        var out: [AdSpan] = []
        for span in sorted {
            if var last = out.last, span.startLine <= last.endLine + gapLines {
                last.endLine = max(last.endLine, span.endLine)
                last.startLine = min(last.startLine, span.startLine)
                last.startSec = segments[last.startLine].start
                last.endSec = segments[last.endLine].end
                last.confidence = max(last.confidence, span.confidence)
                if last.advertiser.lowercased() != span.advertiser.lowercased(),
                   !span.advertiser.isEmpty,
                   span.advertiser.lowercased() != "none" {
                    last.advertiser += " / " + span.advertiser
                }
                last.sourceChunks = Array(Set(last.sourceChunks + span.sourceChunks)).sorted()
                last.text = segments[last.startLine...last.endLine].map(\.text).joined(separator: " ")
                out[out.count - 1] = last
            } else {
                out.append(span)
            }
        }
        return out
    }

    /// Chapters need de-duplication rather than union: two chunks seeing the same
    /// overlap can both open a chapter at nearly the same place.
    static func mergeChapters(_ input: [Chapter], minGapSec: Double = 45) -> [Chapter] {
        let sorted = input.sorted { $0.startSec < $1.startSec }
        var out: [Chapter] = []
        for c in sorted {
            if let last = out.last, c.startSec - last.startSec < minGapSec { continue }
            out.append(c)
        }
        return out
    }
}
