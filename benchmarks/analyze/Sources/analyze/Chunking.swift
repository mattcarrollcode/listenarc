import Foundation

struct TranscriptSegment: Codable {
    let index: Int
    let start: Double
    let end: Double
    let text: String
}

struct TranscriptFile: Codable {
    let slug: String
    let audioDurationSec: Double
    let segments: [TranscriptSegment]
}

func mmss(_ t: Double) -> String {
    let s = max(0, Int(t.rounded()))
    return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
}

/// One unit of work sent to the model.
struct Chunk: Codable {
    let id: Int
    /// Index into the transcript's segment array for the first line the model must judge.
    let bodyStartIdx: Int
    /// Index of the last line (inclusive).
    let bodyEndIdx: Int
    /// Lines before `bodyStartIdx` replayed as read-only context (the overlap).
    let contextStartIdx: Int
    let startSec: Double
    let endSec: Double
    let bodyChars: Int
    let totalChars: Int
    let lineCount: Int
    let promptCharCount: Int
    /// Filled in by the token-count pass (measured, not estimated) when available.
    var measuredPromptTokens: Int?
    var estimatedPromptTokens: Int
}

/// Chunker.
///
/// STRATEGY
///  - Walk the transcript accumulating whole segments until the rendered prompt
///    would exceed `bodyCharBudget`. Segments are never split, so a line ID always
///    maps to exactly one transcript segment.
///  - Each chunk replays the tail of the previous chunk (`overlapChars`) as
///    context. An ad that straddles a boundary is therefore fully visible inside
///    at least one chunk, which is what makes the boundary recoverable.
///  - Line IDs are GLOBAL transcript indices, not chunk-relative, so the stitcher
///    never has to translate and a mis-parse cannot silently shift timestamps.
///
/// FAILURE MODES (documented in ASSESSMENT.md)
///  1. An ad longer than one chunk body gets reported as two adjacent spans; the
///     stitcher merges spans that touch or overlap and share a category.
///  2. The overlap region is judged twice, so the same ad can be reported by two
///     chunks. Merging by line-range union removes the duplicate.
///  3. A very long ad read (>1 chunk + overlap) can be seen only as "middle of an
///     ad" with no visible start or end, which tends to make the model under-call.
///  4. The model can return a line ID outside the chunk it was shown. We clamp to
///     the chunk body and record the violation rather than trusting it.
struct Chunker {
    var bodyCharBudget: Int
    var overlapChars: Int

    func plan(_ segments: [TranscriptSegment]) -> [Chunk] {
        var chunks: [Chunk] = []
        var i = 0
        var id = 0
        while i < segments.count {
            var chars = 0
            var j = i
            while j < segments.count {
                let lineCost = renderedLineLength(segments[j])
                if chars + lineCost > bodyCharBudget && j > i { break }
                chars += lineCost
                j += 1
            }
            let bodyEnd = min(j, segments.count) - 1
            // Walk backwards from the body start to build the overlap window.
            var ctxStart = i
            var ctxChars = 0
            while ctxStart > 0 {
                let cost = renderedLineLength(segments[ctxStart - 1])
                if ctxChars + cost > overlapChars { break }
                ctxChars += cost
                ctxStart -= 1
            }
            let lineCount = bodyEnd - ctxStart + 1
            let total = chars + ctxChars
            let promptChars = total + 600  // instructions + framing
            chunks.append(Chunk(id: id,
                                bodyStartIdx: i,
                                bodyEndIdx: bodyEnd,
                                contextStartIdx: ctxStart,
                                startSec: segments[ctxStart].start,
                                endSec: segments[bodyEnd].end,
                                bodyChars: chars,
                                totalChars: total,
                                lineCount: lineCount,
                                promptCharCount: promptChars,
                                measuredPromptTokens: nil,
                                // 3.12 chars/token is the WORST case measured against the
                                // real on-device tokenizer over all 37 prompts in this
                                // benchmark (mean 3.88). A chars/4 rule of thumb
                                // underestimates this content by ~40%.
                                estimatedPromptTokens: 8 + Int(Double(promptChars) / 3.12)))
            id += 1
            i = bodyEnd + 1
        }
        return chunks
    }

    private func renderedLineLength(_ s: TranscriptSegment) -> Int {
        // "L123: " prefix plus the text plus a newline.
        return 7 + s.text.count + 1
    }
}

enum PromptRender {
    /// Renders the transcript excerpt. Context lines are marked so the model knows
    /// it may use them for continuity but must not report spans that lie entirely
    /// inside them (the previous chunk already judged those).
    static func body(_ chunk: Chunk, _ segments: [TranscriptSegment]) -> String {
        var out = ""
        if chunk.contextStartIdx < chunk.bodyStartIdx {
            out += "--- earlier context (already processed, do not report) ---\n"
            for k in chunk.contextStartIdx..<chunk.bodyStartIdx {
                out += "L\(segments[k].index): \(segments[k].text)\n"
            }
            out += "--- transcript to label ---\n"
        }
        for k in chunk.bodyStartIdx...chunk.bodyEndIdx {
            out += "L\(segments[k].index): \(segments[k].text)\n"
        }
        return out
    }

    static let adsInstructions = """
    You find advertising inside podcast transcripts.

    Each line is prefixed with an ID like L42. Report advertising breaks by line ID.
    An advertising break is a contiguous run of lines that is paid promotion: a host
    reading a sponsor script, a pre-produced spot, a plug for the show's own merch or
    membership, or a trailer for another show.

    Editorial discussion of a company is NOT an advertisement. If the hosts analyse,
    review or criticise a product as part of the show's subject matter, that is
    content, not an ad. When you are unsure, do not report it: wrongly skipping real
    content is much worse than missing an ad.

    Report only the lines that are actually advertising. Do not extend a span into
    surrounding conversation.

    Categories:
      hostReadSponsor   - a sponsor script read aloud by the host in their own voice
      programmaticSpot  - a pre-produced advert with other voices, music or a jingle
      selfPromo         - a plug for this same show: merch, membership, live events
      networkCrossPromo - a trailer for another show on the same network or a partner
    """

    static let chaptersInstructions = """
    You divide podcast transcripts into chapters.

    Each line is prefixed with an ID like L42. Report each distinct topic with the
    line ID where it starts and a short factual title drawn from what is actually
    said. Do not invent topics that are not discussed. Prefer a handful of
    substantial chapters over many tiny ones.
    """

    static let combinedInstructions = """
    You segment podcast transcripts. You do two things at once: split the excerpt
    into topical chapters, and mark any advertising breaks.

    Each line is prefixed with an ID like L42. Refer to lines by ID.

    An advertising break is paid promotion: a host reading a sponsor script, a
    pre-produced spot, a plug for the show's own merch or membership, or a trailer
    for another show. Editorial discussion of a company is NOT an advertisement.
    When unsure, do not report an ad: wrongly skipping real content is much worse
    than missing an ad.

    Chapter titles must be short and drawn from what is actually said.

    Ad categories:
      hostReadSponsor   - a sponsor script read aloud by the host in their own voice
      programmaticSpot  - a pre-produced advert with other voices, music or a jingle
      selfPromo         - a plug for this same show: merch, membership, live events
      networkCrossPromo - a trailer for another show on the same network or a partner
    """
}
