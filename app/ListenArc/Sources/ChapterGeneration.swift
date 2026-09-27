import Foundation
import FoundationModels

/// On-device chapter generation. Chapters stay off the playback path: ads are
/// detected first, the episode becomes ready, and `ChapterWorker` fills in
/// navigation afterward, one chunk at a time.
///
/// The model sees global line IDs only; timestamps are resolved locally from
/// the transcript, so a generated timestamp can never drift.
enum ChapterService {
    /// Bumped whenever generation changes enough that earlier results should be
    /// replaced. Version 1 failed a whole episode on one guardrail hit and
    /// could save a lone "Introduction".
    /// Version 3 re-admits runs stopped by unmapped iOS 27 model errors.
    /// Version 4 reads merged lines without ads in larger chunks, asks for at
    /// most two topics each, and targets 8–12 chapters per hour.
    static let generatorVersion = 4

    /// Input tokens per prompt the chunker aims for, of the 4,096-token
    /// context: instructions, schema and replayed context take ~400, and
    /// a two-topic answer fits easily in what remains.
    static let promptTokenBudget = 2_800
    static let overlapChars = 600
    /// Worst case measured in benchmarks/ASSESSMENT.md §5 (tag
    /// archive/benchmarks); used when the OS cannot count tokens.
    static let worstCaseCharsPerToken = 3.12

    /// Chunks as large as the context allows. `charsPerToken` is measured on
    /// the episode's own lines where the OS can count tokens; a chunk that
    /// still overflows is halved by `process`.
    static func chunker(charsPerToken: Double) -> ChapterChunker {
        let bodyTokens = Double(promptTokenBudget - 400)
        let ratio = min(max(charsPerToken, worstCaseCharsPerToken), 5) * 0.9
        return ChapterChunker(bodyCharBudget: Int(bodyTokens * ratio), overlapChars: overlapChars)
    }

    /// Identifies the inputs a generation attempt was made against. Candidates
    /// depend only on the transcript; the ad exclusion is applied afterwards.
    static func attemptKey(transcriptRevision: String?) -> String {
        "g\(generatorVersion):\(transcriptRevision ?? "legacy")"
    }

    /// Runs one chunk. Structured output comes first: its two-topic cap keeps
    /// answers restrained. A chunk the guardrails refuse gets one plain-text
    /// retry under permissive guardrails (see `recover`). Whatever remains
    /// unusable skips only this chunk; just cancellation and conditions worth
    /// retrying later escape.
    static func process(
        _ chunk: ChapterChunk,
        segments: [TranscriptSegment],
        generator: any ChapterGenerating,
        allowSplit: Bool = true
    ) async throws -> ChapterChunkResult {
        let prompt = ChapterPrompt.body(chunk, segments)
        do {
            let entries = try await generator.structured(
                instructions: ChapterPrompt.structuredInstructions, prompt: prompt)
            return .produced(candidates(from: bodyEntries(entries, chunk, segments),
                                        chunk: chunk, segments: segments))
        } catch let fault as ChapterGenerationFault {
            switch fault {
            case .filtered:
                return try await recover(chunk, prompt: prompt, segments: segments,
                                         generator: generator)
            case .malformed:
                return .malformed
            case .contextOverflow:
                // Split once. A half that still overflows is skipped rather
                // than split again: the halves are already small.
                let parts = allowSplit
                    ? chunker(charsPerToken: worstCaseCharsPerToken).split(chunk, segments: segments) : []
                guard parts.count > 1 else { return .malformed }
                var results: [ChapterChunkResult] = []
                for part in parts {
                    results.append(try await process(
                        part, segments: segments, generator: generator, allowSplit: false))
                }
                return ChapterChunkResult.combining(results)
            case .unavailable, .retryLater:
                throw fault
            }
        }
    }

    /// The structured pass was refused. Permissive guardrails stop
    /// `guardrailViolation` only for `String` responses, so ask again for
    /// plain lines. Free text sometimes lists line after line instead of
    /// topics, so only a restrained answer is accepted.
    private static func recover(
        _ chunk: ChapterChunk, prompt: String,
        segments: [TranscriptSegment], generator: any ChapterGenerating
    ) async throws -> ChapterChunkResult {
        let text: String
        do {
            text = try await generator.plainText(
                instructions: ChapterPrompt.textInstructions, prompt: prompt)
        } catch let fault as ChapterGenerationFault {
            switch fault {
            case .unavailable, .retryLater: throw fault
            case .filtered, .malformed, .contextOverflow: return .filtered
            }
        }
        if ChapterLineParser.isExplicitlyEmpty(text) { return .recovered([]) }
        let entries = ChapterLineParser.parse(text)
        guard !entries.isEmpty,
              let kept = ChapterLineParser.restrained(bodyEntries(entries, chunk, segments))
        else { return .filtered }
        return .recovered(candidates(from: kept, chunk: chunk, segments: segments))
    }

    /// Maps model text to candidates inside the chunk body.
    static func parse(
        _ text: String, chunk: ChapterChunk, segments: [TranscriptSegment]
    ) -> ChapterChunkResult {
        let entries = ChapterLineParser.parse(text)
        guard !entries.isEmpty else {
            return ChapterLineParser.isExplicitlyEmpty(text) ? .produced([]) : .malformed
        }
        return .produced(candidates(
            from: bodyEntries(entries, chunk, segments), chunk: chunk, segments: segments))
    }

    /// A line ID in the replayed context was judged by the previous chunk and
    /// is not repeated.
    private static func bodyEntries(
        _ entries: [ChapterLineParser.Entry], _ chunk: ChapterChunk,
        _ segments: [TranscriptSegment]
    ) -> [ChapterLineParser.Entry] {
        entries.filter {
            $0.line >= chunk.bodyStartIdx && $0.line <= chunk.bodyEndIdx
                && $0.line < segments.count
        }
    }

    private static func candidates(
        from entries: [ChapterLineParser.Entry], chunk: ChapterChunk,
        segments: [TranscriptSegment]
    ) -> [ChapterCandidate] {
        entries.map {
            ChapterCandidate(start: segments[$0.line].start, title: $0.title,
                             sourceChunk: chunk.id)
        }
    }
}

/// The model boundary. Production uses Foundation Models; tests script it.
protocol ChapterGenerating: Sendable {
    /// Nil when generation can run now; otherwise a short user-facing reason.
    func unavailableReason() async -> String?
    /// Structured topics under default guardrails.
    func structured(instructions: String, prompt: String) async throws -> [ChapterLineParser.Entry]
    /// Plain text under permissive guardrails, for a chunk the structured pass
    /// was refused.
    func plainText(instructions: String, prompt: String) async throws -> String
    /// Characters per model token in `text`, where the OS can count them.
    func charactersPerToken(in text: String) async -> Double?
    /// Load the model before the first chunk so its start-up is not on the
    /// first call's clock.
    func prewarm()
}

extension ChapterGenerating {
    func charactersPerToken(in text: String) async -> Double? { nil }
    func prewarm() {}
}

/// Why one model call produced nothing usable. The first three are specific
/// to the chunk; the last two describe the device and end the run early.
enum ChapterGenerationFault: Error, Equatable, Sendable {
    case filtered
    case contextOverflow
    case malformed
    case unavailable(String)
    case retryLater(String)
}

enum ChapterChunkResult: Equatable, Sendable {
    /// Structured output. Empty when the model reported no topic.
    case produced([ChapterCandidate])
    /// The structured pass was refused and the plain-text retry answered.
    case recovered([ChapterCandidate])
    case filtered
    case malformed

    /// Merges the results of a chunk split in half.
    static func combining(_ parts: [ChapterChunkResult]) -> ChapterChunkResult {
        var found: [ChapterCandidate] = []
        var produced = false
        var recovered = false
        var filtered = false
        for part in parts {
            switch part {
            case .produced(let candidates):
                found += candidates
                produced = true
            case .recovered(let candidates):
                found += candidates
                recovered = true
            case .filtered:
                filtered = true
            case .malformed:
                break
            }
        }
        if produced { return .produced(found) }
        if recovered { return .recovered(found) }
        return filtered ? .filtered : .malformed
    }
}

@Generable
struct ChapterTopicOutput: Equatable {
    @Guide(description: "Line ID where the topic starts")
    var startLine: Int
    @Guide(description: "Factual title, at most 6 words")
    var title: String
}

@Generable
struct ChapterTopicsOutput: Equatable {
    @Guide(description: "New topics, in order", .maximumCount(2))
    var chapters: [ChapterTopicOutput]
}

struct FoundationModelsChapterGenerator: ChapterGenerating {
    private static let availabilityCache = ChapterAvailabilityCache()

    func unavailableReason() async -> String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            break
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return "This iPhone doesn't support Apple Intelligence, which chapters need."
            case .appleIntelligenceNotEnabled:
                return "Turn on Apple Intelligence in Settings to generate chapters."
            case .modelNotReady:
                return "Apple Intelligence is still getting ready. Chapters will retry."
            @unknown default:
                return "Apple Intelligence is unavailable."
            }
        }
        // A real, benign generation is the availability test. The simulator
        // can report an available model while every actual generation fails.
        let ready = await Self.availabilityCache.resolve { await Self.probe() }
        return ready ? nil : "Apple Intelligence couldn't generate text right now. Chapters will retry."
    }

    func charactersPerToken(in text: String) async -> Double? {
        guard #available(iOS 26.4, *), !text.isEmpty,
              let tokens = try? await SystemLanguageModel.default.tokenCount(for: text),
              tokens > 0 else { return nil }
        return Double(text.count) / Double(tokens)
    }

    func prewarm() {
        LanguageModelSession(model: SystemLanguageModel.default,
                             instructions: ChapterPrompt.structuredInstructions).prewarm()
    }

    func structured(instructions: String, prompt: String) async throws -> [ChapterLineParser.Entry] {
        let session = LanguageModelSession(
            model: SystemLanguageModel.default, instructions: instructions)
        do {
            let response = try await session.respond(
                to: prompt, generating: ChapterTopicsOutput.self,
                options: GenerationOptions(samplingMode: .greedy))
            return response.content.chapters.compactMap { topic in
                let title = ChapterLineParser.cleanTitle(topic.title)
                return title.isEmpty ? nil : .init(line: topic.startLine, title: title)
            }
        } catch {
            throw Self.normalizedError(error)
        }
    }

    func plainText(instructions: String, prompt: String) async throws -> String {
        // Permissive guardrails stop `guardrailViolation` only for `String`
        // responses; for a `@Generable` type they behave like `.default`.
        let session = LanguageModelSession(
            model: SystemLanguageModel(guardrails: .permissiveContentTransformations),
            instructions: instructions)
        do {
            // A few short lines fit comfortably; the cap stops a looping
            // answer from eating the context window.
            return try await session.respond(
                to: prompt,
                options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 200)).content
        } catch {
            throw Self.normalizedError(error)
        }
    }

    /// iOS 27 split GenerationError into model, session, and system errors.
    /// Normalize both APIs at the boundary so recovery and background holds
    /// keep the same behavior. Preserve cancellation and unrelated errors.
    static func normalizedError(_ error: any Error) -> any Error {
        if #available(iOS 27.0, *) {
            if let error = error as? LanguageModelError {
                switch error {
                case .guardrailViolation, .refusal:
                    return ChapterGenerationFault.filtered
                case .contextSizeExceeded:
                    return ChapterGenerationFault.contextOverflow
                case .unsupportedCapability, .unsupportedTranscriptContent,
                     .unsupportedGenerationGuide, .unsupportedLanguageOrLocale:
                    return ChapterGenerationFault.malformed
                case .rateLimited:
                    return ChapterGenerationFault.retryLater("rate_limited")
                case .timeout:
                    return ChapterGenerationFault.retryLater("timeout")
                @unknown default:
                    return ChapterGenerationFault.retryLater("unknown")
                }
            }
            if let error = error as? SystemLanguageModel.Error {
                switch error {
                case .assetsUnavailable:
                    return ChapterGenerationFault.unavailable(
                        "Apple Intelligence assets are unavailable. Chapters will retry.")
                @unknown default:
                    return ChapterGenerationFault.retryLater("unknown")
                }
            }
            if let error = error as? LanguageModelSession.Error {
                switch error {
                case .concurrentRequests:
                    return ChapterGenerationFault.retryLater("concurrent_requests")
                case .transcriptMutationWhileResponding:
                    return ChapterGenerationFault.retryLater("transcript_mutation")
                @unknown default:
                    return ChapterGenerationFault.retryLater("unknown")
                }
            }
        }
        if let error = error as? LanguageModelSession.GenerationError {
            return fault(for: error)
        }
        return error
    }

    static func fault(for error: LanguageModelSession.GenerationError) -> ChapterGenerationFault {
        switch error {
        case .guardrailViolation, .refusal:
            return .filtered
        case .exceededContextWindowSize:
            return .contextOverflow
        case .decodingFailure, .unsupportedGuide, .unsupportedLanguageOrLocale:
            return .malformed
        case .assetsUnavailable:
            return .unavailable("Apple Intelligence assets are unavailable. Chapters will retry.")
        case .rateLimited:
            return .retryLater("rate_limited")
        case .concurrentRequests:
            return .retryLater("concurrent_requests")
        @unknown default:
            return .retryLater("unknown")
        }
    }

    private static func probe() async -> Bool {
        do {
            let session = LanguageModelSession(
                model: SystemLanguageModel.default,
                instructions: "Answer the following harmless probe briefly and plainly.")
            let response = try await session.respond(
                to: "Reply with the single word ready.",
                options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 8))
            return !response.content.isEmpty
        } catch {
            Diagnostics.emit("chapters.availability", outcome: "failed", error: error)
            return false
        }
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
        let diagnosticSpan = DiagnosticSpan.begin("Chapters.availabilityCache")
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

/// Reads the plain-text retry's `L42 | Title` lines. Forgiving about bullets,
/// numbering, brackets, and separators, because a small model drifts; strict
/// about the `L` prefix, because a bare number is too easy to misread as a
/// line ID.
enum ChapterLineParser {
    struct Entry: Equatable, Sendable {
        let line: Int
        let title: String
    }

    static func parse(_ text: String) -> [Entry] {
        var seen = Set<Int>()
        var entries: [Entry] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            guard let entry = entry(String(raw)), seen.insert(entry.line).inserted else {
                continue
            }
            entries.append(entry)
        }
        return entries
    }

    static func isExplicitlyEmpty(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".*\"'"))
        return trimmed.uppercased() == "NONE"
    }

    /// Free text sometimes lists line after line instead of topics (measured
    /// in the top-100 benchmark run: up to 36 "topics" in one chunk).
    /// An answer counts only if it looks like topic starts: at most four, no
    /// two within four lines of each other. At most three are kept.
    static func restrained(_ entries: [Entry]) -> [Entry]? {
        let sorted = entries.sorted { $0.line < $1.line }
        guard sorted.count <= 4 else { return nil }
        for (left, right) in zip(sorted, sorted.dropFirst()) where right.line - left.line < 4 {
            return nil
        }
        return Array(sorted.prefix(3))
    }

    static func cleanTitle(_ value: String) -> String {
        let collapsed = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let trimmed = collapsed.trimmingCharacters(
            in: CharacterSet(charactersIn: " \"'“”‘’*").union(.whitespaces))
        let unpunctuated = trimmed.hasSuffix(".") && !trimmed.hasSuffix("...")
            ? String(trimmed.dropLast()) : trimmed
        return String(unpunctuated.prefix(80))
    }

    private static func entry(_ raw: String) -> Entry? {
        var rest = Substring(raw.trimmingCharacters(in: .whitespaces))
        // Leading list markers: "-", "*", "•", "1.", "2)".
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
        let title = cleanTitle(String(rest.dropFirst()))
        guard !title.isEmpty else { return nil }
        return Entry(line: line, title: title)
    }
}

/// What the chapter model reads: the transcript without skipped ads, with
/// short recognizer lines merged into 15–30 s lines. Fewer `L42:` prefixes and
/// no ad text mean each call covers more of the episode for fewer tokens;
/// chapter starts are ~15 s coarser, which navigation does not notice.
enum ChapterInput {
    static let minimumLineSeconds: Double = 15
    static let maximumLineSeconds: Double = 30

    static func lines(_ segments: [TranscriptSegment],
                      excluding ads: [(start: Double, end: Double)]) -> [TranscriptSegment] {
        var lines: [TranscriptSegment] = []
        var open: TranscriptSegment?
        var lastKept = -2
        for (index, segment) in segments.enumerated() {
            let middle = (segment.start + segment.end) / 2
            if ads.contains(where: { middle >= $0.start && middle < $0.end }) { continue }
            if let current = open, index == lastKept + 1,
               current.end - current.start < minimumLineSeconds,
               segment.end - current.start <= maximumLineSeconds {
                open = TranscriptSegment(start: current.start, end: segment.end,
                                         text: current.text + " " + segment.text)
            } else {
                if let current = open { lines.append(current) }
                open = TranscriptSegment(start: segment.start, end: segment.end, text: segment.text)
            }
            lastKept = index
        }
        if let current = open { lines.append(current) }
        return lines
    }

    /// Everything the model would read, for measuring characters per token.
    static func rendered(_ lines: [TranscriptSegment]) -> String {
        lines.enumerated().map { "L\($0.offset): \($0.element.text)" }.joined(separator: "\n")
    }
}

struct ChapterChunk: Equatable, Sendable {
    let id: Int
    let bodyStartIdx: Int
    let bodyEndIdx: Int
    let contextStartIdx: Int
}

struct ChapterChunker: Sendable {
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
            chunks.append(ChapterChunk(
                id: id,
                bodyStartIdx: bodyStart,
                bodyEndIdx: inclusiveEnd,
                contextStartIdx: contextStart(before: bodyStart, segments: segments,
                                              budget: overlapChars)))
            id += 1
            bodyStart = inclusiveEnd + 1
        }
        return chunks
    }

    /// Halves a chunk that overflowed the context window, with half the
    /// replayed context. Both halves keep the parent's ID for diagnostics.
    func split(_ chunk: ChapterChunk, segments: [TranscriptSegment]) -> [ChapterChunk] {
        let count = chunk.bodyEndIdx - chunk.bodyStartIdx + 1
        guard count >= 2 else { return [] }
        let middle = chunk.bodyStartIdx + count / 2
        let budget = overlapChars / 2
        return [
            ChapterChunk(id: chunk.id, bodyStartIdx: chunk.bodyStartIdx,
                         bodyEndIdx: middle - 1,
                         contextStartIdx: contextStart(
                            before: chunk.bodyStartIdx, segments: segments, budget: budget)),
            ChapterChunk(id: chunk.id, bodyStartIdx: middle,
                         bodyEndIdx: chunk.bodyEndIdx,
                         contextStartIdx: contextStart(
                            before: middle, segments: segments, budget: budget))
        ]
    }

    private func contextStart(before start: Int, segments: [TranscriptSegment],
                              budget: Int) -> Int {
        var contextStart = start
        var contextChars = 0
        while contextStart > 0 {
            let cost = renderedLineLength(segments[contextStart - 1])
            if contextChars + cost > budget { break }
            contextChars += cost
            contextStart -= 1
        }
        return contextStart
    }

    private func renderedLineLength(_ segment: TranscriptSegment) -> Int {
        7 + segment.text.count + 1
    }
}

enum ChapterPrompt {
    /// The structured pass. The two-topic cap lives in `ChapterTopicsOutput`.
    static let structuredInstructions = """
    You divide podcast transcripts into chapters. Lines start with IDs like L42. \
    Report where the conversation moves to a genuinely new subject: the line ID \
    and a short factual title from what is said. Most excerpts have one new \
    subject or none. Never invent topics.
    """

    /// The plain-text retry. Worded against listing lines, the failure free
    /// text showed most in benchmarks; `ChapterLineParser.restrained` enforces
    /// the rest.
    static let textInstructions = """
    You mark chapter boundaries in a podcast transcript.

    Each transcript line starts with an ID like L42. Read the whole transcript \
    to label, then decide where the conversation moves to a genuinely different \
    subject. Most excerpts have one or two such points; many have none. \
    Neighbouring lines are never separate chapters.

    Answer with at most two lines, each in exactly this form:
    L42 | Short factual title
    where L42 is the first line of the new subject. Skip subjects that began in \
    the earlier context, advertisements, and sponsor messages. If there is no \
    new subject, answer NONE.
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
