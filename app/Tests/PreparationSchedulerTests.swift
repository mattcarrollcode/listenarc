import BackgroundTasks
import Foundation
import SwiftData
import XCTest
@testable import ListenArc

/// docs/plans/archive/SILENT-BACKGROUND-PREPARATION.md: prepare only what was asked for,
/// in priority order, and in each window only what that window can finish.
@MainActor
final class PreparationSchedulerTests: XCTestCase {
    private nonisolated(unsafe) var container: ModelContainer?

    nonisolated override func tearDown() {
        container = nil
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let opened = try makeChapterFixtureContainer()
        container = opened
        return opened.mainContext
    }

    @discardableResult
    private func insertEpisode(_ guid: String, into context: ModelContext,
                               podcast: Podcast? = nil, published: TimeInterval = 0) -> Episode {
        let episode = Episode(
            guid: guid, title: guid, pubDate: Date(timeIntervalSince1970: 1_700_000_000 + published),
            duration: 1800, enclosureURL: "https://example.com/\(guid).mp3")
        episode.podcast = podcast
        context.insert(episode)
        return episode
    }

    private func withDefault<T>(_ key: String, _ value: Bool, _ body: () throws -> T) rethrows -> T {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defaults.set(value, forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        return try body()
    }

    /// Only what someone asked for — directly, or through the queue and
    /// latest-episode settings — is prepared. A new episode is never
    /// prepared merely because it arrived.
    func testPlanTakesOnlyWhatWasAskedForInPriorityOrder() throws {
        let context = try makeContext()
        let latestShow = Podcast(feedURL: "https://example.com/latest.xml", title: "Latest")
        latestShow.autoPrepareEpisodeCount = 1
        let plainShow = Podcast(feedURL: "https://example.com/plain.xml", title: "Plain")
        context.insert(latestShow)
        context.insert(plainShow)

        insertEpisode("latest-newest", into: context, podcast: latestShow, published: 100)
        insertEpisode("latest-older", into: context, podcast: latestShow, published: 50)
        insertEpisode("new-unrequested", into: context, podcast: plainShow, published: 200)
        insertEpisode("queued-second", into: context, podcast: plainShow)
            .addedToQueueAt = Date(timeIntervalSince1970: 20)
        insertEpisode("queued-first", into: context, podcast: plainShow)
            .addedToQueueAt = Date(timeIntervalSince1970: 10)
        let explicit = insertEpisode("prepare-now", into: context, podcast: plainShow)
        explicit.explicitPreparationAt = .now
        explicit.addedToQueueAt = Date(timeIntervalSince1970: 30)
        let playing = insertEpisode("playing", into: context, podcast: plainShow)
        try context.save()

        PreparationScheduler.playingOverride = playing.episodeID
        defer { PreparationScheduler.playingOverride = nil }

        let withQueue = withDefault(AppDefaults.autoPrepareQueuedEpisodesKey, true) {
            PreparationScheduler.requested(in: context)
        }
        XCTAssertEqual(withQueue.map(\.episode.guid),
                       ["playing", "prepare-now", "queued-first", "queued-second", "latest-newest"])
        XCTAssertEqual(withQueue.map(\.tier), [.playing, .prepareNow, .queue, .queue, .latest])
        XCTAssertTrue(withQueue.allSatisfy { $0.stage == .download })

        let withoutQueue = withDefault(AppDefaults.autoPrepareQueuedEpisodesKey, false) {
            PreparationScheduler.requested(in: context)
        }
        XCTAssertEqual(withoutQueue.map(\.episode.guid), ["playing", "prepare-now", "latest-newest"],
                       "queued episodes wait for the queue setting; Prepare now does not")
    }

    /// G5: every stage checkpoints, so short windows start work too; a
    /// download delivery only transcribes after attaching the file.
    func testEachWindowStartsOnlyTheStagesItCanFinish() {
        let all = Set(PreparationStage.allCases)
        let expected: [PreparationWindow: Set<PreparationStage>] = [
            .foreground: all, .processingOnPower: all, .processingOnBattery: all, .playback: all,
            .leavingGrace: all, .refresh: all, .downloadDelivery: [.download, .transcribe],
            .suspended: [],
        ]
        for window in PreparationWindow.allCases {
            XCTAssertEqual(Set(PreparationStage.allCases.filter(window.admitsNew)),
                           expected[window], "\(window)")
        }
    }

    func testReconcileStartsOnlyWhatTheWindowAdmitsAndLeavesSilentRequests() throws {
        let context = try makeContext()
        let needsDownload = insertEpisode("needs-download", into: context)
        needsDownload.explicitPreparationAt = .now
        let needsTranscript = insertEpisode("needs-transcript", into: context)
        needsTranscript.explicitPreparationAt = .now
        needsTranscript.localFileName = "needs-transcript.mp3"
        try context.save()
        let pipeline = Pipeline(context: context)
        BackgroundRuntime.resetForTesting()
        BackgroundRuntime.windowOverride = .refresh
        defer { BackgroundRuntime.resetForTesting() }
        var requests: [BGTaskRequest] = []
        BackgroundWork.submissionObserver = { requests.append($0) }
        defer { BackgroundWork.submissionObserver = nil }

        withDefault(AppDefaults.prepareOnlyWhileChargingKey, false) {
            PreparationScheduler.reconcile(context: context, pipeline: pipeline, reason: "test")
        }

        XCTAssertTrue(pipeline.isRunning(needsDownload.episodeID), "a refresh starts downloads")
        XCTAssertTrue(pipeline.isRunning(needsTranscript.episodeID), "and transcription")
        XCTAssertEqual(Set(requests.map(\.identifier)),
                       Set(BackgroundIdentifiers.processingIdentifiers))
        XCTAssertFalse(requests.contains { $0 is BGContinuedProcessingTaskRequest })
    }

    /// Leaving mid-way: work continues and starts in the grace window, a
    /// chapter chunk only with enough time left, and the assertion expiring
    /// pauses at a checkpoint.
    func testLeavingGraceStartsCheckpointedWorkAndChaptersOnlyWithTimeLeft() {
        BackgroundRuntime.resetForTesting()
        defer { BackgroundRuntime.resetForTesting() }
        let left = Date.now
        BackgroundRuntime.enterBackground(now: left)
        let window = BackgroundRuntime.currentWindow(now: left.addingTimeInterval(5), foreground: false)
        XCTAssertEqual(window, .leavingGrace)
        XCTAssertTrue(BackgroundRuntime.admitsNew(.transcribe, episode: "a", window: window))
        XCTAssertTrue(BackgroundRuntime.admitsNew(.chapters, episode: "a", window: window))
        XCTAssertTrue(BackgroundRuntime.admitsNew(.detect, episode: "a", window: window))
        BackgroundRuntime.enterBackground(now: left.addingTimeInterval(-25))
        XCTAssertFalse(BackgroundRuntime.admitsNew(.chapters, episode: "a", window: .leavingGrace),
                       "5 s left is too little for a chapter chunk")
        XCTAssertTrue(BackgroundRuntime.admitsNew(.transcribe, episode: "a", window: .leavingGrace))
        BackgroundRuntime.enterBackground(now: left)

        var cancelled = 0
        let stage = BackgroundRuntime.registerStage(.transcribe, episode: "a") { cancelled += 1 }
        defer { BackgroundRuntime.unregisterStage(stage) }
        BackgroundRuntime.pauseUnownedStages(window: window)
        XCTAssertEqual(cancelled, 0, "a running transcription continues through the grace window")

        BackgroundRuntime.handleStageExpiration(named: "transcribe", foreground: false) {
            cancelled += 1
        }
        XCTAssertEqual(cancelled, 1, "with no grant, its assertion expiring pauses it")
        XCTAssertEqual(BackgroundRuntime.currentWindow(
            now: left.addingTimeInterval(BackgroundRuntime.graceInterval + 1), foreground: false),
                       .suspended)
    }

    /// Foundation Models is rate limited in the background on battery. That
    /// is a wait for the next window, not a failure that spends retries.
    func testRateLimitOutsideTheForegroundHoldsWithoutCountingAFailure() async throws {
        let context = try makeContext()
        let episode = try insertReadyChapterEpisode(into: context)
        let generator = ScriptedChapterGenerator(reply: { _ in .fault(.retryLater("rate_limited")) })
        let pipeline = Pipeline(
            context: context, chapterGenerator: generator, chapterAdmitted: { _ in true })
        BackgroundRuntime.resetForTesting()
        BackgroundRuntime.windowOverride = .processingOnBattery
        defer { BackgroundRuntime.resetForTesting() }

        pipeline.chapterWork.enqueue(episode, priority: 0)
        await pipeline.chapterWork.waitUntilIdle()

        XCTAssertNil(episode.chapterFailureCount)
        XCTAssertNotEqual(episode.chapterOutcome, ChapterOutcome.retryLater.rawValue)
        XCTAssertEqual(pipeline.chapterWork.statuses[episode.episodeID], .paused)
        XCTAssertTrue(pipeline.chapterWork.hasPendingWork, "held for the next window")
        let calls = await generator.calls
        XCTAssertEqual(calls, 1, "nothing more is attempted in this window")
    }

    /// Prepare now moves an episode already waiting ahead of the queue.
    func testMoreUrgentRequestMovesUpTheWaitingLine() {
        var admission = PreparationCoordinator()
        XCTAssertEqual(admission.admit("running", capacity: 1, priority: 0), .started)
        XCTAssertEqual(admission.admit("queued-a", capacity: 1, priority: 3_000_000),
                       .queued(position: 1))
        XCTAssertEqual(admission.admit("queued-b", capacity: 1, priority: 3_000_001),
                       .queued(position: 2))
        XCTAssertEqual(admission.admit("queued-b", capacity: 1, priority: 2_000_000), .duplicate)
        XCTAssertEqual(admission.waiting, ["queued-b", "queued-a"])
        XCTAssertEqual(admission.finish("running", capacity: 1), "queued-b")
    }
}
