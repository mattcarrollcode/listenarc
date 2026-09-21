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
    static let generatorVersion = 3

    /// Calibrated against the 4,096-token context in benchmarks/ASSESSMENT.md §5.
    static let chunker = ChapterChunker(bodyCharBudget: 3_500, overlapChars: 1_200)

    /// Identifies the inputs a generation attempt was made against. Candidates
    /// depend only on the transcript; the ad exclusion is applied afterwards.
    static func attemptKey(transcriptRevision: String?) -> String {
        "g\(generatorVersion):\(transcriptRevision ?? "legacy")"
    }

    /// Runs one chunk. Structured output comes first: its six-topic cap keeps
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
                let parts = allowSplit ? chunker.split(chunk, segments: segments) : []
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
    @Guide(description: "Global transcript line ID where this topic starts")
    var startLine: Int
    @Guide(description: "A short factual title, at most 8 words")
    var title: String
}

@Generable
struct ChapterTopicsOutput: Equatable {
    @Guide(description: "The distinct substantial topics in this excerpt, in order.",
           .maximumCount(6))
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
    /// in benchmarks/data/analysis/top100: up to 36 "topics" in one chunk).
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
    /// The structured pass. The six-topic cap lives in `ChapterTopicsOutput`.
    static let structuredInstructions = """
    You divide podcast transcripts into chapters.

    Each line is prefixed with an ID like L42. Report each distinct substantial \
    topic with the line ID where it starts and a short factual title drawn from \
    what is actually said. Do not invent topics that are not discussed. Prefer a \
    handful of substantial chapters over many tiny ones.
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

    Answer with at most three lines, each in exactly this form:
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

struct ChapterCandidate: Equatable, Codable, Sendable {
    var start: Double
    var title: String
    var sourceChunk: Int
}

struct ChapterRunStats: Codable, Equatable, Sendable {
    /// Chunks with usable output from either pass, including "no topic".
    var produced = 0
    var filtered = 0
    var malformed = 0
    /// The subset of `produced` answered by the plain-text retry.
    var recovered = 0
}

/// The durable, model-free input to an episode's chapter list. It lets a
/// re-detection re-apply ad exclusions without another model run, and lets an
/// interrupted generation resume at its next chunk instead of chunk 0.
struct ChapterLedger: Codable, Equatable, Sendable {
    enum Origin: String, Codable, Sendable {
        case generated, publisher, embedded

        var source: ChapterSource {
            switch self {
            case .generated: .generated
            case .publisher: .publisher
            case .embedded: .embedded
            }
        }
    }

    var origin: Origin
    var generatorVersion: Int
    /// Generated: the transcript revision. Publisher: the feed input. Embedded:
    /// the audio asset identity.
    var inputKey: String
    var chunkCount: Int
    var nextChunk: Int
    var candidates: [ChapterCandidate]
    var stats: ChapterRunStats

    var isFinished: Bool { nextChunk >= chunkCount }

    static func external(_ origin: Origin, inputKey: String,
                         chapters: [ExternalChapter]) -> ChapterLedger {
        ChapterLedger(
            origin: origin, generatorVersion: 0, inputKey: inputKey,
            chunkCount: 0, nextChunk: 0,
            candidates: chapters.map {
                ChapterCandidate(start: $0.start, title: $0.title, sourceChunk: -1)
            },
            stats: ChapterRunStats())
    }

    mutating func record(_ result: ChapterChunkResult) {
        switch result {
        case .produced(let found):
            candidates += found
            stats.produced += 1
        case .recovered(let found):
            candidates += found
            stats.produced += 1
            stats.recovered += 1
        case .filtered:
            stats.filtered += 1
        case .malformed:
            stats.malformed += 1
        }
    }

    static func decode(_ data: Data?) -> ChapterLedger? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(ChapterLedger.self, from: data)
    }

    func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }
}

/// Planning and progress only need the cursor and provenance. Never construct
/// candidate strings during a scheduler scan. Cache by episode and exact input
/// bytes, so checkpoints/restore/rollback invalidate even at the same length.
struct ChapterLedgerSummary: Decodable {
    let origin: ChapterLedger.Origin
    let generatorVersion: Int
    let inputKey: String
    let chunkCount: Int
    let nextChunk: Int
    var isFinished: Bool { nextChunk >= chunkCount }

    private final class Entry {
        let data: Data
        let summary: ChapterLedgerSummary?
        init(_ data: Data) {
            self.data = data
            summary = try? JSONDecoder().decode(ChapterLedgerSummary.self, from: data)
        }
    }
    @MainActor private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 200
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    @MainActor static func read(_ data: Data?, episodeID: String) -> ChapterLedgerSummary? {
        let key = episodeID as NSString
        guard let data else { cache.removeObject(forKey: key); return nil }
        if let entry = cache.object(forKey: key), entry.data == data { return entry.summary }
        let entry = Entry(data)
        cache.setObject(entry, forKey: key, cost: data.count)
        return entry.summary
    }
}

/// Durable result of the most recent attempt, stored as its raw value in
/// `Episode.chapterOutcome`. Values written by the version-1 generator
/// (`guardrail_refused`, `canceled`) decode as nil; the generator version in
/// the attempt key re-admits those episodes anyway.
enum ChapterOutcome: String, Sendable {
    case complete
    /// The run finished and found nothing usable.
    case empty
    /// Every chunk was filtered or malformed. Deterministic; manual retry only.
    case failed
    case unavailable
    case retryLater = "transient_failure"
}

extension Episode {
    var chapterOutcomeValue: ChapterOutcome? {
        chapterOutcome.flatMap(ChapterOutcome.init(rawValue:))
    }

    var chapterLedger: ChapterLedger? { ChapterLedger.decode(chapterLedgerJSON) }

    @MainActor var chapterLedgerSummary: ChapterLedgerSummary? {
        ChapterLedgerSummary.read(chapterLedgerJSON, episodeID: episodeID)
    }

    /// Inline chapters win over a URL: they need no network.
    var publisherChapterInputKey: String? {
        if let data = publisherChaptersJSON, !data.isEmpty {
            return "psc:" + DiagnosticRedaction.digest(data).prefix(16)
        }
        if let url = publisherChaptersURL, !url.isEmpty { return "json:" + url }
        return nil
    }
}

enum ChapterStitcher {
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

/// Turns generated candidates into navigation: no chapter inside a skipped
/// ad, none shorter than two minutes except the last, and one at t=0.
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

        // No real candidate means no chapters: a synthetic Introduction alone
        // is not a result.
        guard let first = reduced.first else { return [] }
        if first.start <= 120 {
            // A first topic within two minutes of the start is the opening.
            // Give it t=0 and keep its real title.
            reduced[0].start = 0
        } else {
            reduced.insert(ChapterCandidate(start: 0, title: "Introduction",
                                            sourceChunk: -1), at: 0)
        }

        return reduced.map { chapter in
            var chapter = chapter
            let trimmed = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            chapter.title = String((trimmed.isEmpty ? "Untitled" : trimmed).prefix(80))
            return chapter
        }
    }
}

/// Publisher and embedded chapters are exact, so they are never merged or
/// retitled. A start inside a skipped ad is dropped only while at least two
/// chapters remain.
enum ExternalChapterReducer {
    static func reduce(_ input: [ChapterCandidate],
                       excluding adSpans: [(start: Double, end: Double)])
        -> [ChapterCandidate] {
        let sorted = input.sorted { $0.start < $1.start }
        let kept = sorted.filter { chapter in
            !adSpans.contains {
                $0.start.isFinite && $0.end > $0.start
                    && chapter.start >= $0.start && chapter.start < $0.end
            }
        }
        return kept.count >= 2 ? kept : sorted
    }
}

/// Chapter stepping shared by the player screen and Now Playing.
enum ChapterNavigation {
    /// The chapter containing `time`. The first chapter also owns any time
    /// before its start.
    static func index(at time: Double, starts: [Double]) -> Int? {
        guard !starts.isEmpty, time.isFinite else { return nil }
        var lower = 0
        var upper = starts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if starts[middle] <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return max(0, lower - 1)
    }

    static func nextStart(after time: Double, in starts: [Double]) -> Double? {
        starts.first { $0 > time + 0.5 }
    }

    /// Restarts the current chapter, or steps back one when already within
    /// `restartWindow` of its start: the convention of every media player.
    static func previousStart(before time: Double, in starts: [Double],
                              restartWindow: Double = 3) -> Double? {
        guard let index = index(at: time, starts: starts) else { return nil }
        if time - starts[index] > restartWindow { return starts[index] }
        return index > 0 ? starts[index - 1] : starts[index]
    }
}
