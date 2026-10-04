import FoundationModels
import SwiftData
import XCTest
@testable import ListenArc

/// Scripted stand-in for Foundation Models. Each call answers from the first
/// line ID of the transcript it was asked to label.
actor ScriptedChapterGenerator: ChapterGenerating {
    enum Reply: Sendable {
        case topic
        case none
        case fault(ChapterGenerationFault)
        case modelError(any Error)
    }

    enum TextReply: Sendable {
        case topic
        /// A line-by-line listing rather than topic starts.
        case enumerated
        case refused
        case fault(ChapterGenerationFault)
        case modelError(any Error)
    }

    private let delay: Duration
    private let reply: @Sendable (Int) -> Reply
    private let textReply: @Sendable (Int) -> TextReply
    private(set) var calls = 0

    init(delay: Duration = .zero,
         reply: @escaping @Sendable (Int) -> Reply = { _ in .topic },
         textReply: @escaping @Sendable (Int) -> TextReply = { _ in .fault(.filtered) }) {
        self.delay = delay
        self.reply = reply
        self.textReply = textReply
    }

    func unavailableReason() async -> String? { nil }

    func structured(instructions: String, prompt: String) async throws -> [ChapterLineParser.Entry] {
        calls += 1
        if delay > .zero { try await Task.sleep(for: delay) }
        let start = Self.bodyStart(in: prompt)
        switch reply(start) {
        case .topic: return [.init(line: start, title: "Topic at line \(start)")]
        case .none: return []
        case .fault(let fault): throw fault
        case .modelError(let error): throw FoundationModelsChapterGenerator.normalizedError(error)
        }
    }

    func plainText(instructions: String, prompt: String) async throws -> String {
        let start = Self.bodyStart(in: prompt)
        switch textReply(start) {
        case .topic: return "L\(start) | Recovered topic at line \(start)"
        case .enumerated: return (start..<start + 6).map { "L\($0) | Line \($0)" }.joined(separator: "\n")
        case .refused: return "I can't help with that."
        case .fault(let fault): throw fault
        case .modelError(let error): throw FoundationModelsChapterGenerator.normalizedError(error)
        }
    }

    static func bodyStart(in prompt: String) -> Int {
        let body = prompt.components(separatedBy: "--- transcript to label ---\n").last ?? prompt
        return Int(body.dropFirst().prefix(while: \.isNumber)) ?? -1
    }
}

@MainActor
func makeChapterFixtureContainer() throws -> ModelContainer {
    try ModelContainer(
        for: Schema([Podcast.self, Episode.self, AdSegment.self,
                     Chapter.self, Annotation.self]),
        configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
}

/// A ready episode whose 48 lines of ~200 characters each form three chunks
/// starting at lines 0, 16, and 32 — 0, 8, and 16 minutes in.
@MainActor
func insertReadyChapterEpisode(into context: ModelContext) throws -> Episode {
    // ~418 rendered characters: 16 lines fill one chunk at the worst-case budget.
    let text = String(repeating: "word ", count: 82)
    let segments = (0..<48).map {
        TranscriptSegment(start: Double($0) * 30, end: Double($0) * 30 + 29, text: text)
    }
    let episode = Episode(
        guid: "chapters-\(UUID().uuidString)", title: "Episode", pubDate: .now,
        duration: 48 * 30, enclosureURL: "https://example.com/audio.mp3")
    episode.transcriptJSON = try TranscriptSegment.encode(segments)
    episode.transcriptRevision = "transcript-1"
    episode.analysisRevision = "analysis-1"
    episode.analysisTranscriptRevision = "transcript-1"
    episode.analysisAssetIdentity = episode.currentAssetIdentity
    episode.processing = .ready
    context.insert(episode)
    try context.save()
    return episode
}

@MainActor
func waitUntil(timeout: Duration = .seconds(5),
               _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            throw XCTSkip("condition not reached in time")
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
final class ChapterTests: XCTestCase {
    private nonisolated(unsafe) var container: ModelContainer?

    nonisolated override func tearDown() {
        container = nil
        super.tearDown()
    }

    private func makeFixture(
        _ generator: ScriptedChapterGenerator
    ) throws -> (Pipeline, Episode, ModelContext) {
        let opened = try makeChapterFixtureContainer()
        container = opened
        let context = opened.mainContext
        let episode = try insertReadyChapterEpisode(into: context)
        let pipeline = Pipeline(
            context: context, chapterGenerator: generator, chapterAdmitted: { _ in true })
        return (pipeline, episode, context)
    }

    func testChapterInputDropsAdsAndMergesShortLines() {
        let segments = (0..<12).map {
            TranscriptSegment(start: Double($0) * 5, end: Double($0) * 5 + 5, text: "s\($0)")
        }
        // Segments 4-5 (20-30 s) are a skipped ad.
        let lines = ChapterInput.lines(segments, excluding: [(start: 20, end: 30)])
        // A line closes once it reaches 15 s; the ad also ends one.
        XCTAssertEqual(lines.map(\.text), ["s0 s1 s2", "s3", "s6 s7 s8", "s9 s10 s11"])
        XCTAssertEqual(lines.map(\.start), [0, 15, 30, 45])
    }

    func testDensityCapMergesShortestSectionsToTwelvePerHour() {
        let starts = [0.0, 300, 330, 900, 1_200, 1_260, 1_800, 2_400, 2_700, 2_760,
                      3_000, 3_100, 3_300, 3_400]
        let chapters = starts.map { ChapterCandidate(start: $0, title: "t\($0)", sourceChunk: 0) }
        let capped = ChapterReducer.capDensity(chapters, duration: 3_600)
        XCTAssertEqual(capped.count, 12)
        XCTAssertEqual(capped.first?.start, 0)
        XCTAssertFalse(capped.contains { $0.start == 300 || $0.start == 1_200 },
                       "the two 30 s and 60 s sections merge into their predecessors")
        XCTAssertEqual(ChapterReducer.capDensity(Array(chapters.prefix(5)), duration: 3_600).count, 5,
                       "nothing is split or dropped below the cap")
        XCTAssertEqual(ChapterReducer.capDensity(chapters, duration: .greatestFiniteMagnitude).count, chapters.count)
        XCTAssertTrue(ChapterReducer.capDensity([], duration: 3_600).isEmpty)
    }

    func testLineParserAcceptsCommonShapesAndRejectsNoise() {
        let text = """
        L12 | Opening
        - L40: Budget fight
        2. [L55] — “Weather”
        **L60** - Sports.
        random text
        L12 | Duplicate
        L70 |
        """
        XCTAssertEqual(ChapterLineParser.parse(text), [
            .init(line: 12, title: "Opening"),
            .init(line: 40, title: "Budget fight"),
            .init(line: 55, title: "Weather"),
            .init(line: 60, title: "Sports")
        ])

        let segments = (0..<30).map {
            TranscriptSegment(start: Double($0), end: Double($0) + 1, text: "x")
        }
        let chunk = ChapterChunk(id: 0, bodyStartIdx: 10, bodyEndIdx: 20, contextStartIdx: 5)
        XCTAssertEqual(
            ChapterService.parse("L7 | Context\nL15 | Body", chunk: chunk, segments: segments),
            .produced([ChapterCandidate(start: 15, title: "Body", sourceChunk: 0)]),
            "a line from the replayed context belongs to the previous chunk")
        XCTAssertEqual(ChapterService.parse(" NONE. ", chunk: chunk, segments: segments),
                       .produced([]))
        XCTAssertEqual(ChapterService.parse("I can't help with that.", chunk: chunk,
                                            segments: segments), .malformed)
    }

    /// A refused structured pass gets one plain-text retry, which counts only
    /// when it names a few separated topic starts.
    func testRefusedChunkFallsBackToRestrainedPlainText() async throws {
        let segments = (0..<40).map {
            TranscriptSegment(start: Double($0) * 30, end: Double($0) * 30 + 29, text: "x")
        }
        let chunk = ChapterChunk(id: 0, bodyStartIdx: 10, bodyEndIdx: 30, contextStartIdx: 5)
        func run(_ text: ScriptedChapterGenerator.TextReply) async throws -> ChapterChunkResult {
            try await ChapterService.process(
                chunk, segments: segments,
                generator: ScriptedChapterGenerator(
                    reply: { _ in .fault(.filtered) }, textReply: { _ in text }))
        }

        let recovered = try await run(.topic)
        XCTAssertEqual(recovered, .recovered([
            ChapterCandidate(start: 300, title: "Recovered topic at line 10", sourceChunk: 0)
        ]))
        let enumerated = try await run(.enumerated)
        XCTAssertEqual(enumerated, .filtered, "a line-by-line list is not a topic list")
        let refused = try await run(.refused)
        XCTAssertEqual(refused, .filtered)
        XCTAssertNil(ChapterLineParser.restrained([.init(line: 10, title: "A"),
                                                   .init(line: 12, title: "B")]))
    }

    @available(iOS 27.0, *)
    func testIOS27RefusalRecoversAndContinuesPreparation() async throws {
        let refusal = LanguageModelError.refusal(.init(
            explanation: "Refused", debugDescription: "Diagnostic regression"))
        let generator = ScriptedChapterGenerator(
            reply: { $0 == 16 ? .modelError(refusal) : .topic },
            textReply: { _ in .topic })
        let (pipeline, episode, _) = try makeFixture(generator)

        pipeline.requestChapters(episode)
        await pipeline.chapterWork.waitUntilIdle()

        XCTAssertEqual(episode.chapterOutcomeValue, .complete)
        XCTAssertEqual(episode.chapters.map(\.start).sorted(), [0, 480, 960])
        XCTAssertEqual(episode.chapterLedger?.stats.recovered, 1)
        XCTAssertEqual(ChapterPreparation.state(for: episode).phase, .done)
    }

    @available(iOS 27.0, *)
    func testIOS27RefusedFallbackSkipsOnlyThatChunk() async throws {
        let refusal = LanguageModelError.refusal(.init(
            explanation: "Refused", debugDescription: "Diagnostic regression"))
        let generator = ScriptedChapterGenerator(
            reply: { $0 == 16 ? .modelError(refusal) : .topic },
            textReply: { _ in .modelError(refusal) })
        let (pipeline, episode, _) = try makeFixture(generator)

        pipeline.requestChapters(episode)
        await pipeline.chapterWork.waitUntilIdle()

        XCTAssertEqual(episode.chapterOutcomeValue, .complete)
        XCTAssertEqual(episode.chapters.map(\.start).sorted(), [0, 960])
        XCTAssertEqual(episode.chapterLedger?.nextChunk, 3)
        XCTAssertEqual(episode.chapterLedger?.stats.filtered, 1)
    }

    @available(iOS 27.0, *)
    func testModelErrorNormalizationPreservesRetryAndCancellationSemantics() {
        let cases: [(any Error, ChapterGenerationFault)] = [
            (LanguageModelError.guardrailViolation(.init(debugDescription: "filtered")), .filtered),
            (LanguageModelError.contextSizeExceeded(.init(
                contextSize: 4096, tokenCount: 5000, debugDescription: "overflow")), .contextOverflow),
            (LanguageModelError.rateLimited(.init(resetDate: nil, debugDescription: "limited")),
             .retryLater("rate_limited")),
            (LanguageModelError.timeout(.init(debugDescription: "timeout")), .retryLater("timeout")),
            (LanguageModelError.unsupportedGenerationGuide(.init(
                schemaName: nil, debugDescription: "guide")), .malformed),
            (SystemLanguageModel.Error.assetsUnavailable(.init(debugDescription: "assets")),
             .unavailable("Apple Intelligence assets are unavailable. Chapters will retry.")),
            (LanguageModelSession.Error.concurrentRequests, .retryLater("concurrent_requests")),
            (LanguageModelSession.GenerationError.guardrailViolation(.init(debugDescription: "legacy")),
             .filtered),
            (LanguageModelSession.GenerationError.rateLimited(.init(debugDescription: "legacy")),
             .retryLater("rate_limited"))
        ]
        for (error, expected) in cases {
            XCTAssertEqual(FoundationModelsChapterGenerator.normalizedError(error)
                           as? ChapterGenerationFault, expected)
        }
        XCTAssertTrue(FoundationModelsChapterGenerator.normalizedError(CancellationError())
                      is CancellationError)
        let unknown = NSError(domain: "test", code: 123)
        XCTAssertEqual(FoundationModelsChapterGenerator.normalizedError(unknown) as NSError, unknown)
    }

    func testExhaustedVersion2RunIsAutomaticallyReadmitted() async throws {
        let (pipeline, episode, _) = try makeFixture(ScriptedChapterGenerator())
        episode.chapterAttemptRevision = "g2:transcript-1"
        episode.chapterOutcome = ChapterOutcome.retryLater.rawValue
        episode.chapterFailureCount = 3
        episode.chapterRetryAfter = .distantFuture
        episode.chapterLedgerJSON = ChapterLedger(
            origin: .generated, generatorVersion: 2, inputKey: "transcript-1",
            chunkCount: 3, nextChunk: 1, candidates: [],
            stats: ChapterRunStats(produced: 1)).encoded()

        XCTAssertEqual(ChapterPlanner.work(for: episode), .generate)
        pipeline.requestChapters(episode)
        await pipeline.chapterWork.waitUntilIdle()

        XCTAssertEqual(episode.chapterOutcomeValue, .complete)
        XCTAssertEqual(episode.chapterLedger?.generatorVersion, ChapterService.generatorVersion)
        XCTAssertEqual(episode.chapters.count, 3)
    }

    func testAChunkThatTripsTheGuardrailStillYieldsChapters() async throws {
        let generator = ScriptedChapterGenerator { $0 == 16 ? .fault(.filtered) : .topic }
        let (pipeline, episode, _) = try makeFixture(generator)

        pipeline.requestChapters(episode)
        await pipeline.chapterWork.waitUntilIdle()

        XCTAssertEqual(episode.chapterOutcomeValue, .complete)
        XCTAssertEqual(episode.chapters.map(\.start).sorted(), [0, 960])
        XCTAssertEqual(episode.chapterLedger?.stats,
                       ChapterRunStats(produced: 2, filtered: 1, malformed: 0))
    }

    /// The version-1 generator saved a lone "Introduction" as complete when
    /// nothing decoded. The new generator re-admits it, and a run in which
    /// every chunk fails is recorded as failed with no chapters.
    func testEveryChunkFilteredReplacesTheLoneIntroductionAndIsNotComplete() async throws {
        let generator = ScriptedChapterGenerator { _ in .fault(.filtered) }
        let (pipeline, episode, context) = try makeFixture(generator)
        let introduction = Chapter(start: 0, title: "Introduction")
        introduction.episode = episode
        context.insert(introduction)
        episode.chapterOutcome = "complete"
        episode.chapterAttemptRevision = "transcript-1:analysis-1"
        try context.save()
        XCTAssertEqual(ChapterPlanner.work(for: episode), .generate)

        pipeline.requestChapters(episode)
        await pipeline.chapterWork.waitUntilIdle()

        XCTAssertEqual(episode.chapterOutcomeValue, .failed)
        XCTAssertTrue(episode.chapters.isEmpty)
        XCTAssertEqual(ChapterPlanner.work(for: episode), .none,
                       "a deterministic failure is not retried automatically")
        XCTAssertEqual(ChapterPlanner.work(for: episode, retry: true), .generate)
    }

    func testOldGeneratorRefusalsAreReadmittedAndFinishedRunsAreNot() throws {
        let opened = try makeChapterFixtureContainer()
        container = opened
        let episode = try insertReadyChapterEpisode(into: opened.mainContext)
        episode.chapterAttemptRevision = "transcript-1:analysis-1"
        episode.chapterOutcome = "guardrail_refused"
        XCTAssertEqual(ChapterPlanner.work(for: episode), .generate)

        episode.chapterLedgerJSON = ChapterLedger(
            origin: .generated, generatorVersion: ChapterService.generatorVersion,
            inputKey: "transcript-1", chunkCount: 3, nextChunk: 3,
            candidates: [], stats: ChapterRunStats(produced: 3)).encoded()
        episode.chapterInputRevision = "analysis-1"
        XCTAssertEqual(ChapterPlanner.work(for: episode), .none)

        episode.analysisRevision = "analysis-2"
        XCTAssertEqual(ChapterPlanner.work(for: episode), .reapply,
                       "new ad spans re-apply exclusions without another model run")
    }

    func testAdRescanKeepsFinishedChaptersCurrent() async throws {
        let (pipeline, episode, _) = try makeFixture(ScriptedChapterGenerator())
        pipeline.requestChapters(episode)
        await pipeline.chapterWork.waitUntilIdle()
        XCTAssertEqual(episode.chapterOutcomeValue, .complete)
        let chapters = episode.chapters.map(\.start).sorted()

        // While a rescan runs, the last durable ad result stays current, so
        // the finished chapter step must not look unfinished.
        episode.processing = .analyzing
        XCTAssertEqual(ChapterPreparation.state(for: episode).phase, .done)

        // The rescan persists a new analysis; exclusions re-apply at once,
        // without waiting for a chapter-work window or a model run.
        episode.analysisRevision = "analysis-2"
        episode.processing = .ready
        pipeline.chapterWork.detectionDidComplete(episode)
        XCTAssertEqual(episode.chapterInputRevision, "analysis-2")
        XCTAssertTrue(episode.artifactState.chaptersAreCurrent)
        XCTAssertNil(pipeline.chapterWork.statuses[episode.episodeID])
        XCTAssertEqual(ChapterPreparation.state(for: episode).phase, .done)
        XCTAssertEqual(episode.chapters.map(\.start).sorted(), chapters)
    }

    /// Stands in for a view's `.task` being cancelled when the screen closes.
    func testDismissingTheRequesterDoesNotCancelGeneration() async throws {
        let generator = ScriptedChapterGenerator(delay: .milliseconds(30))
        let (pipeline, episode, _) = try makeFixture(generator)
        let id = episode.episodeID
        let requester = Task { @MainActor in
            pipeline.requestChapters(episode)
            try? await Task.sleep(for: .seconds(60))
        }
        try await waitUntil { pipeline.chapterWork.statuses[id] != nil }
        requester.cancel()

        await pipeline.chapterWork.waitUntilIdle()

        XCTAssertEqual(episode.chapterOutcomeValue, .complete)
        XCTAssertEqual(episode.chapters.count, 3)
    }

    func testPausedRunResumesFromItsCheckpoint() async throws {
        let generator = ScriptedChapterGenerator(delay: .milliseconds(40))
        let (pipeline, episode, _) = try makeFixture(generator)
        let id = episode.episodeID
        pipeline.requestChapters(episode)
        try await waitUntil {
            if case .running(let completed, _)? = pipeline.chapterWork.statuses[id] {
                return completed >= 1
            }
            return false
        }

        pipeline.chapterWork.pause()
        await pipeline.chapterWork.waitUntilIdle()
        XCTAssertEqual(pipeline.chapterWork.statuses[id], .paused)
        let checkpoint = try XCTUnwrap(episode.chapterLedger?.nextChunk)
        XCTAssertGreaterThanOrEqual(checkpoint, 1)
        let callsBeforeResume = await generator.calls

        pipeline.chapterWork.resume()
        await pipeline.chapterWork.waitUntilIdle()

        let calls = await generator.calls
        XCTAssertEqual(calls - callsBeforeResume, 3 - checkpoint,
                       "resumed at the checkpoint instead of chunk 0")
        XCTAssertEqual(episode.chapterOutcomeValue, .complete)
    }

    func testReplacingTheTranscriptDiscardsTheRun() async throws {
        let generator = ScriptedChapterGenerator(delay: .milliseconds(40))
        let (pipeline, episode, context) = try makeFixture(generator)
        let id = episode.episodeID
        pipeline.requestChapters(episode)
        try await waitUntil {
            if case .running? = pipeline.chapterWork.statuses[id] { return true }
            return false
        }

        episode.transcriptRevision = "transcript-2"
        episode.analysisTranscriptRevision = "transcript-2"
        try context.save()
        await pipeline.chapterWork.waitUntilIdle()

        XCTAssertTrue(episode.chapters.isEmpty)
        XCTAssertNotEqual(episode.chapterLedger?.isFinished, true)
        XCTAssertNil(pipeline.chapterWork.statuses[id])
    }

    func testChapterNavigationRestartsThenStepsBack() {
        let starts: [Double] = [0, 100, 250]
        XCTAssertEqual(ChapterNavigation.index(at: 150, starts: starts), 1)
        XCTAssertEqual(ChapterNavigation.nextStart(after: 150, in: starts), 250)
        XCTAssertNil(ChapterNavigation.nextStart(after: 260, in: starts))
        XCTAssertEqual(ChapterNavigation.previousStart(before: 150, in: starts), 100)
        XCTAssertEqual(ChapterNavigation.previousStart(before: 101, in: starts), 0)
        XCTAssertEqual(ChapterNavigation.previousStart(before: 1, in: starts), 0)
    }
}
