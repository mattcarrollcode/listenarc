import Foundation
import FoundationModels

// ============================================================================
// The chapter pass as the app ships it (generator version 2 in
// app/ListenArc/Sources/Chapters.swift): structured output capped at six
// topics, and — only for a chunk the guardrails refuse — a plain-text retry
// under permissive guardrails whose answer counts only if it is restrained.
// Keep the instructions, schema, and parser in step with the app so this pass
// measures what ships.
// ============================================================================

extension PromptRender {
    static let appStructuredInstructions = """
    You divide podcast transcripts into chapters.

    Each line is prefixed with an ID like L42. Report each distinct substantial \
    topic with the line ID where it starts and a short factual title drawn from \
    what is actually said. Do not invent topics that are not discussed. Prefer a \
    handful of substantial chapters over many tiny ones.
    """

    static let chaptersTextInstructions = """
    You mark chapter boundaries in a podcast transcript.

    Each transcript line starts with an ID like L42. Read the whole transcript \
    to label, then decide where the conversation moves to a genuinely different \
    subject. Most excerpts have one or two such points; many have none. \
    Neighbouring lines are never separate chapters.

    Answer with at most three lines, each in exactly this form:
    L42 | Short factual title
    where L42 is the first line of the new subject. Skip subjects that began in \
    the earlier context, advertisements, and sponsor messages. If there is no \
    new subject, answer NONE.
    """
}

@Generable
struct AppChapterOut: Equatable {
    @Guide(description: "Global transcript line ID where this topic starts")
    var startLine: Int
    @Guide(description: "A short factual title, at most 8 words")
    var title: String
}

@Generable
struct AppChaptersResult: Equatable {
    @Guide(description: "The distinct substantial topics in this excerpt, in order.",
           .maximumCount(6))
    var chapters: [AppChapterOut]
}

enum TextChapterParser {
    static func parse(_ text: String) -> [(line: Int, title: String)] {
        var seen = Set<Int>()
        var entries: [(line: Int, title: String)] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            guard let entry = entry(String(raw)), seen.insert(entry.line).inserted else {
                continue
            }
            entries.append(entry)
        }
        return entries
    }

    /// At most four, no two within four lines; keep three. Mirrors
    /// `ChapterLineParser.restrained`.
    static func restrained(_ entries: [(line: Int, title: String)]) -> [(line: Int, title: String)]? {
        let sorted = entries.sorted { $0.line < $1.line }
        guard sorted.count <= 4 else { return nil }
        for (left, right) in zip(sorted, sorted.dropFirst()) where right.line - left.line < 4 {
            return nil
        }
        return Array(sorted.prefix(3))
    }

    private static func entry(_ raw: String) -> (line: Int, title: String)? {
        var rest = Substring(raw.trimmingCharacters(in: .whitespaces))
        if let first = rest.first, "-*•".contains(first) {
            rest = rest.dropFirst().drop(while: \.isWhitespace)
        } else {
            let digits = rest.prefix(while: \.isNumber)
            let after = rest.dropFirst(digits.count)
            if !digits.isEmpty, digits.count <= 3, let mark = after.first, ".)".contains(mark) {
                rest = after.dropFirst().drop(while: \.isWhitespace)
            }
        }
        rest = rest.drop(while: { "*[".contains($0) })
        guard let prefix = rest.first, prefix == "L" || prefix == "l" else { return nil }
        rest = rest.dropFirst()
        let digits = rest.prefix(while: \.isNumber)
        guard !digits.isEmpty, digits.count <= 6, let line = Int(digits) else { return nil }
        rest = rest.dropFirst(digits.count).drop(while: { "]*".contains($0) || $0.isWhitespace })
        guard let separator = rest.first, "|:-–—".contains(separator) else { return nil }
        let collapsed = rest.dropFirst().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var title = collapsed.trimmingCharacters(
            in: CharacterSet(charactersIn: " \"'“”‘’*").union(.whitespaces))
        if title.hasSuffix(".") && !title.hasSuffix("...") { title.removeLast() }
        guard !title.isEmpty else { return nil }
        return (line, String(title.prefix(80)))
    }
}

/// The app's `ChapterReducer` without ad exclusion (the corpus has no ad
/// labels): 45-second de-duplication, no chapter under two minutes except the
/// last, and one at t=0.
enum AppChapterReducer {
    static func reduce(_ input: [Chapter]) -> [Chapter] {
        let merged = Stitcher.mergeChapters(
            input.filter { $0.startSec.isFinite && $0.startSec >= 0 })
        var reduced: [Chapter] = []
        for (index, chapter) in merged.enumerated() {
            if let previous = reduced.last, chapter.startSec - previous.startSec < 120,
               index < merged.count - 1 { continue }
            reduced.append(chapter)
        }
        guard let first = reduced.first else { return [] }
        if first.startSec <= 120 {
            reduced[0].startSec = 0
        } else {
            reduced.insert(Chapter(startLine: 0, startSec: 0, title: "Introduction",
                                   sourceChunk: -1), at: 0)
        }
        return reduced
    }
}

/// One chunk through the shipping generator. `recovered` is true when the
/// structured pass was refused and the plain-text retry answered.
func shippingChapters(chunk: Chunk, prompt: String,
                      segments: [TranscriptSegment]) async throws -> (chapters: [Chapter], recovered: Bool) {
    func inBody(_ line: Int) -> Bool {
        line >= chunk.bodyStartIdx && line <= chunk.bodyEndIdx && line < segments.count
    }
    func chapter(_ line: Int, _ title: String) -> Chapter {
        Chapter(startLine: line, startSec: segments[line].start, title: title,
                sourceChunk: chunk.id)
    }
    do {
        let session = LanguageModelSession(
            model: SystemLanguageModel.default,
            instructions: PromptRender.appStructuredInstructions)
        let response = try await session.respond(
            to: prompt, generating: AppChaptersResult.self,
            options: GenerationOptions(samplingMode: .greedy))
        return (response.content.chapters.filter { inBody($0.startLine) }
            .map { chapter($0.startLine, $0.title) }, false)
    } catch let error as LanguageModelSession.GenerationError {
        switch error {
        case .guardrailViolation, .refusal:
            let session = LanguageModelSession(
                model: SystemLanguageModel(guardrails: .permissiveContentTransformations),
                instructions: PromptRender.chaptersTextInstructions)
            let text = try await session.respond(
                to: prompt,
                options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 200)).content
            guard let kept = TextChapterParser.restrained(
                TextChapterParser.parse(text).filter { inBody($0.line) }) else { return ([], false) }
            return (kept.map { chapter($0.line, $0.title) }, true)
        default:
            throw error
        }
    }
}
