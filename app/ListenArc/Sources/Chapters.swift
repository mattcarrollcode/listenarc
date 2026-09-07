import Foundation
import FoundationModels

/// On-device chapter generation. Chapters are deliberately kept off the
/// playback path: ads are detected first, the episode becomes ready, and this
/// service fills in navigation metadata opportunistically afterward.
enum ChapterService {
    static func failureKind(_ error: Error) -> String {
        if error is CancellationError { return "canceled" }
        if let error = error as? LanguageModelSession.GenerationError {
            switch error {
            case .guardrailViolation, .refusal: return "guardrail_refused"
            case .assetsUnavailable: return "unavailable"
            default: return "transient_failure"
            }
        }
        return "transient_failure"
    }
    private static let availabilityCache = ChapterAvailabilityCache()

    /// A real, benign generation is the availability test. The simulator can
    /// report an available model while every actual generation fails.
    static func isAvailable() async -> Bool {
        await availabilityCache.resolve {
            do {
                let session = LanguageModelSession(
                    model: SystemLanguageModel.default,
                    instructions: "Answer the following harmless probe briefly and plainly.")
                var produced = false
                for try await _ in session.streamResponse(
                    to: "Reply with the single word ready.",
                    generating: ChapterProbeResult.self,
                    options: GenerationOptions(sampling: .greedy)) {
                    produced = true
                }
                return produced
            } catch {
                Diagnostics.emit("Chapters.error", outcome: "failed", error: error)
                return false
            }
        }
    }

    /// Generate episode-level chapter starts from a transcript. The model only
    /// sees global line IDs; timestamps are resolved locally from the original
    /// transcript so a generated timestamp can never drift.
    static func generate(
        segments: [TranscriptSegment],
        adSpans: [(start: Double, end: Double)]
    ) async throws -> [(start: Double, title: String)] {
        Diagnostics.emit("chapters.generate", outcome: "started", fields: ["segments": "\(segments.count)"])
        guard !segments.isEmpty else { return [] }
        guard await isAvailable() else {
            Diagnostics.emit("chapters.availability", outcome: "skipped", fields: ["reason": "unavailable"])
            throw ChapterError.unavailable
        }

        let chunks = ChapterChunker(bodyCharBudget: 3_500,
                                    overlapChars: 1_200).plan(segments)
        var candidates: [ChapterCandidate] = []

        for chunk in chunks {
            try Task.checkCancellation()
            Diagnostics.emit("chapters.chunk", fields: ["index": "\(chunk.id)", "count": "\(chunks.count)"])
            let prompt = ChapterPrompt.body(chunk, segments)
            let session = LanguageModelSession(
                model: SystemLanguageModel.default,
                instructions: ChapterPrompt.instructions)
            var lastRaw: GeneratedContent?
            for try await snapshot in session.streamResponse(
                to: prompt,
                generating: ListenArcChaptersResult.self,
                options: GenerationOptions(sampling: .greedy)) {
                lastRaw = snapshot.rawContent
            }
            guard let lastRaw,
                  let result = try? ListenArcChaptersResult(lastRaw) else {
                continue
            }

            for output in result.chapters {
                guard let line = ChapterChunker.resolve(
                    output.startLine, in: chunk, segmentCount: segments.count),
                    line >= chunk.bodyStartIdx,
                    line <= chunk.bodyEndIdx else { continue }
                candidates.append(ChapterCandidate(
                    start: segments[line].start,
                    title: output.title,
                    sourceChunk: chunk.id))
            }
        }

        let stitched = ChapterStitcher.merge(candidates, minGapSec: 45)
        return ChapterReducer.reduce(stitched, excluding: adSpans)
            .map { ($0.start, $0.title) }
    }

    enum ChapterError: Error {
        case unavailable
    }
}

actor ChapterAvailabilityCache {
    private var cached: (available: Bool, checkedAt: Date)?
    private var inFlight: Task<Bool, Never>?
    let retryInterval: TimeInterval

    init(retryInterval: TimeInterval = 60) {
        self.retryInterval = retryInterval
    }

    func resolve(
        now: Date = .now,
        probe: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let diagnosticSpan = DiagnosticSpan.begin("Chapters.resolve")
        defer { diagnosticSpan?.end() }
        if let cached,
           cached.available || now.timeIntervalSince(cached.checkedAt) < retryInterval {
            return cached.available
        }
        if let inFlight { return await inFlight.value }
        let task = Task { await probe() }
        inFlight = task
        let available = await task.value
        inFlight = nil
        cached = (available, now)
        return available
    }
}

@Generable
struct ChapterProbeResult {
    @Guide(description: "The short answer to the probe")
    var answer: String
}

@Generable
struct ListenArcChapterOutput: Equatable {
    @Guide(description: "Global transcript line ID where this topic starts")
    var startLine: Int
    @Guide(description: "A short factual title, at most 8 words")
    var title: String
}

@Generable
struct ListenArcChaptersResult: Equatable {
    @Guide(description: "The distinct substantial topics in this excerpt, in order.",
           .maximumCount(6))
    var chapters: [ListenArcChapterOutput]
}

private struct ChapterChunk {
    let id: Int
    let bodyStartIdx: Int
    let bodyEndIdx: Int
    let contextStartIdx: Int
}

private struct ChapterChunker {
    let bodyCharBudget: Int
    let overlapChars: Int

    func plan(_ segments: [TranscriptSegment]) -> [ChapterChunk] {
        guard !segments.isEmpty else { return [] }
        var chunks: [ChapterChunk] = []
        var bodyStart = 0
        var id = 0

        while bodyStart < segments.count {
            var chars = 0
            var bodyEnd = bodyStart
            while bodyEnd < segments.count {
                let cost = renderedLineLength(segments[bodyEnd])
                if chars + cost > bodyCharBudget && bodyEnd > bodyStart { break }
                chars += cost
                bodyEnd += 1
            }
            let inclusiveEnd = max(bodyStart, bodyEnd - 1)

            var contextStart = bodyStart
            var contextChars = 0
            while contextStart > 0 {
                let cost = renderedLineLength(segments[contextStart - 1])
                if contextChars + cost > overlapChars { break }
                contextChars += cost
                contextStart -= 1
            }

            chunks.append(ChapterChunk(id: id,
                                       bodyStartIdx: bodyStart,
                                       bodyEndIdx: inclusiveEnd,
                                       contextStartIdx: contextStart))
            id += 1
            bodyStart = inclusiveEnd + 1
        }
        return chunks
    }

    static func resolve(_ line: Int, in chunk: ChapterChunk,
                        segmentCount: Int) -> Int? {
        let diagnosticSpan = DiagnosticSpan.begin("Chapters.resolve")
        defer { diagnosticSpan?.end() }
        guard line >= 0, line < segmentCount else { return nil }
        // A chapter emitted entirely in the replayed overlap was already
        // judged by the preceding chunk and must not be duplicated.
        guard line >= chunk.bodyStartIdx && line <= chunk.bodyEndIdx else { return nil }
        return line
    }

    private func renderedLineLength(_ segment: TranscriptSegment) -> Int {
        7 + segment.text.count + 1
    }
}

private enum ChapterPrompt {
    static let instructions = """
    You divide podcast transcripts into chapters.

    Each line is prefixed with an ID like L42. Report each distinct substantial
    topic with the line ID where it starts and a short factual title drawn from
    what is actually said. Do not invent topics that are not discussed. Prefer a
    handful of substantial chapters over many tiny ones.
    """

    static func body(_ chunk: ChapterChunk,
                     _ segments: [TranscriptSegment]) -> String {
        var output = ""
        if chunk.contextStartIdx < chunk.bodyStartIdx {
            output += "--- earlier context (already processed, do not report) ---\n"
            for index in chunk.contextStartIdx..<chunk.bodyStartIdx {
                output += "L\(index): \(segments[index].text)\n"
            }
            output += "--- transcript to label ---\n"
        }
        for index in chunk.bodyStartIdx...chunk.bodyEndIdx {
            output += "L\(index): \(segments[index].text)\n"
        }
        return output
    }
}

struct ChapterCandidate: Equatable {
    var start: Double
    var title: String
    var sourceChunk: Int
}

private enum ChapterStitcher {
    static func merge(_ input: [ChapterCandidate],
                      minGapSec: Double) -> [ChapterCandidate] {
        var output: [ChapterCandidate] = []
        for candidate in input.sorted(by: { $0.start < $1.start }) {
            if let last = output.last,
               candidate.start - last.start < minGapSec {
                continue
            }
            output.append(candidate)
        }
        return output
    }
}

enum ChapterReducer {
    static func reduce(_ input: [ChapterCandidate],
                       excluding adSpans: [(start: Double, end: Double)])
        -> [ChapterCandidate] {
        var chapters = input
            .sorted { $0.start < $1.start }
            .filter { $0.start.isFinite && $0.start >= 0 }

        // Remove chapters in known ad spans, and move a chapter immediately
        // after a span to the exact end so the navigation boundary is stable.
        chapters = chapters.compactMap { chapter in
            var chapter = chapter
            for ad in adSpans where ad.start.isFinite && ad.end.isFinite && ad.end > ad.start {
                if chapter.start >= ad.start && chapter.start < ad.end {
                    return nil
                }
                if chapter.start >= ad.end && chapter.start <= ad.end + 5 {
                    chapter.start = ad.end
                }
            }
            return chapter
        }

        chapters = ChapterStitcher.merge(chapters, minGapSec: 45)

        // A short chapter is a local topic change, not a useful navigation
        // destination. Keep the predecessor's title and absorb it into that
        // predecessor; the final chapter is allowed to be short.
        var reduced: [ChapterCandidate] = []
        for (index, chapter) in chapters.enumerated() {
            if let previous = reduced.last,
               chapter.start - previous.start < 120,
               index < chapters.count - 1 {
                continue
            }
            reduced.append(chapter)
        }

        let insertedIntroduction = (reduced.first?.start ?? .infinity) > 0.001
        if insertedIntroduction {
            reduced.insert(ChapterCandidate(start: 0,
                                             title: "Introduction",
                                             sourceChunk: -1), at: 0)
        } else if reduced.isEmpty {
            reduced = [ChapterCandidate(start: 0,
                                        title: "Introduction",
                                        sourceChunk: -1)]
        } else {
            reduced[0].start = 0
        }

        // The synthetic t=0 chapter is added after the primary reduce pass by
        // design. Run the same short-span rule once across that new boundary
        // so the final list still has no sub-two-minute chapter except the
        // last one.
        if insertedIntroduction, reduced.count > 1 {
            var withIntroduction: [ChapterCandidate] = [reduced[0]]
            for (index, chapter) in reduced.dropFirst().enumerated() {
                let isLast = index == reduced.count - 2
                if !isLast,
                   let previous = withIntroduction.last,
                   chapter.start - previous.start < 120 {
                    continue
                }
                withIntroduction.append(chapter)
            }
            reduced = withIntroduction
        }

        return reduced.map { chapter in
            var chapter = chapter
            let trimmed = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            chapter.title = String((trimmed.isEmpty ? "Untitled" : trimmed).prefix(80))
            return chapter
        }
    }
}
