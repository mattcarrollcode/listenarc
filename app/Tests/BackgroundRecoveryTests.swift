import XCTest
import SwiftData
@testable import ListenArc

/// Covers the paths that let background work finish without the person
/// reopening the app: a transfer delivered to a process that no longer has a
/// waiting pipeline job, and a failure that must not be permanent.
@MainActor
final class BackgroundRecoveryTests: XCTestCase {
    /// Held for the lifetime of the test: a `ModelContext` whose container has
    /// been released takes its store with it, and the next fetch traps inside
    /// SwiftData rather than failing.
    private nonisolated(unsafe) var container: ModelContainer?

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self])
        let built = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        container = built
        return built.mainContext
    }

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    private func makeEpisode(_ guid: String) -> Episode {
        Episode(guid: guid, title: "Episode", pubDate: .now, duration: 1_800,
                enclosureURL: "https://example.com/\(guid).mp3")
    }

    // MARK: Failures expire

    func testAFailedEpisodeBecomesEligibleAgainOnlyAfterItsBackoff() {
        let episode = makeEpisode("retry")
        episode.processing = .failed
        let failedAt = Date(timeIntervalSinceReferenceDate: 10_000)
        episode.lastFailedAt = failedAt
        episode.preparationFailureCount = 1

        XCTAssertFalse(episode.needsPreparation(
            now: failedAt.addingTimeInterval(Episode.preparationRetryDelay - 1)))
        XCTAssertTrue(episode.needsPreparation(
            now: failedAt.addingTimeInterval(Episode.preparationRetryDelay)))
    }

    func testTheBackoffDoublesWithConsecutiveFailures() {
        let episode = makeEpisode("backoff")
        episode.processing = .failed
        let failedAt = Date(timeIntervalSinceReferenceDate: 10_000)
        episode.lastFailedAt = failedAt
        episode.preparationFailureCount = 3

        // 30 min * 2^2 = 2 hours.
        let expected = Episode.preparationRetryDelay * 4
        XCTAssertFalse(episode.needsPreparation(
            now: failedAt.addingTimeInterval(expected - 1)))
        XCTAssertTrue(episode.needsPreparation(
            now: failedAt.addingTimeInterval(expected)))
    }

    func testAutomationGivesUpAfterTheFailureCap() {
        let episode = makeEpisode("dead-enclosure")
        episode.processing = .failed
        episode.lastFailedAt = Date(timeIntervalSinceReferenceDate: 0)
        episode.preparationFailureCount = Episode.maxPreparationFailures

        XCTAssertFalse(episode.needsPreparation(
            now: Date(timeIntervalSinceReferenceDate: 10 * 24 * 60 * 60)))
    }

    func testAnEpisodeThatFailedBeforeTheFieldExistedRetriesImmediately() {
        let episode = makeEpisode("legacy-failure")
        episode.processing = .failed
        XCTAssertNil(episode.lastFailedAt)
        XCTAssertTrue(episode.needsPreparation())
    }

    func testReadyAndCompletedEpisodesAreNeverEligible() {
        let ready = makeEpisode("ready")
        ready.processing = .ready
        XCTAssertFalse(ready.needsPreparation())

        let played = makeEpisode("played")
        played.isPlayed = true
        XCTAssertFalse(played.needsPreparation())

        let unplayable = Episode(guid: "no-url", title: "No enclosure",
                                 pubDate: .now, duration: 60, enclosureURL: "")
        XCTAssertFalse(unplayable.needsPreparation())
    }

    func testFailureBookkeepingAccumulatesAndClears() {
        let episode = makeEpisode("bookkeeping")
        episode.recordPreparationFailure()
        episode.recordPreparationFailure()
        XCTAssertEqual(episode.preparationFailureCount, 2)
        XCTAssertNotNil(episode.lastFailedAt)

        episode.clearPreparationFailures()
        XCTAssertNil(episode.preparationFailureCount)
        XCTAssertNil(episode.lastFailedAt)
    }

    func testPendingEpisodesIncludesARetryableFailureAndSkipsAFreshOne() throws {
        let context = try makeContext()
        AppDefaults.register()

        let retryable = makeEpisode("retryable")
        retryable.processing = .failed
        retryable.addedToQueueAt = .now
        retryable.lastFailedAt = Date(timeIntervalSinceNow: -24 * 60 * 60)
        retryable.preparationFailureCount = 1
        context.insert(retryable)

        let fresh = makeEpisode("just-failed")
        fresh.processing = .failed
        fresh.addedToQueueAt = .now
        fresh.lastFailedAt = .now
        fresh.preparationFailureCount = 1
        context.insert(fresh)
        try context.save()

        XCTAssertEqual(BackgroundWork.pendingEpisodes(in: context).map(\.guid),
                       [retryable.guid])
    }

    // MARK: Delivery that outlives the process

    func testReconciliationAttachesAFileDeliveredWithNoWaitingJob() throws {
        let context = try makeContext()
        let episode = makeEpisode("delivered-while-suspended")
        context.insert(episode)
        try context.save()

        let url = try XCTUnwrap(URL(string: episode.enclosureURL))
        let name = BackgroundDownloader.fileName(for: episode.guid, url: url)
        let destination = BackgroundDownloader.audioDirectory.appending(path: name)
        try Data("ID3audio".utf8).write(to: destination)
        defer {
            try? FileManager.default.removeItem(at: destination)
            BackgroundDownloader.clearInFlight(episode.guid)
        }

        // The marker the delegate leaves behind when no continuation was there
        // to receive the result. Without it reconciliation has nothing to look
        // for and the file stays orphaned.
        BackgroundDownloader.markInFlight(episode.guid)
        XCTAssertNil(episode.localFileName)

        XCTAssertTrue(BackgroundWork.reconcileDownloads(in: context),
                      "attaching a delivered file is what schedules the follow-on pass")

        XCTAssertEqual(episode.localFileName, name)
        XCTAssertTrue(episode.isDownloaded)
        XCTAssertFalse(BackgroundDownloader.inFlightGUIDs.contains(episode.guid),
                       "reconciliation owns clearing the marker")

        // Nothing left to attach, so no second pass gets scheduled.
        XCTAssertFalse(BackgroundWork.reconcileDownloads(in: context))
    }

    func testReconciliationRetainsMarkerAndRestoresFieldsWhenSaveFails() throws {
        struct Injected: Error { }
        let context = try makeContext()
        let episode = makeEpisode("reconcile-save-failure")
        context.insert(episode)
        try context.save()
        let url = try XCTUnwrap(URL(string: episode.enclosureURL))
        let name = BackgroundDownloader.fileName(for: episode.guid, url: url)
        let destination = BackgroundDownloader.audioDirectory.appending(path: name)
        try Data("ID3audio".utf8).write(to: destination)
        BackgroundDownloader.markInFlight(episode.guid)
        defer {
            try? FileManager.default.removeItem(at: destination)
            BackgroundDownloader.clearInFlight(episode.guid)
            Persistence.requiredSaveOverride = nil
        }
        Persistence.requiredSaveOverride = { _ in throw Injected() }

        XCTAssertFalse(BackgroundWork.reconcileDownloads(in: context))
        XCTAssertNil(episode.localFileName)
        XCTAssertNil(episode.downloadedEnclosureURL)
        XCTAssertTrue(BackgroundDownloader.inFlightGUIDs.contains(episode.guid))

        Persistence.requiredSaveOverride = nil
        XCTAssertTrue(BackgroundWork.reconcileDownloads(in: context))
        XCTAssertEqual(episode.localFileName, name)
        XCTAssertFalse(BackgroundDownloader.inFlightGUIDs.contains(episode.guid))
    }

    func testReconciliationUsesTheExactProgressiveFileInsteadOfAnOlderCachedResponse() throws {
        let context = try makeContext()
        let episode = makeEpisode("progressive-recovery")
        context.insert(episode)
        try context.save()
        let url = try XCTUnwrap(URL(string: episode.enclosureURL))
        let oldName = BackgroundDownloader.fileName(for: episode.episodeID, url: url)
        let name = "progressive-recovery-\(UUID().uuidString).mp3"
        let directory = BackgroundDownloader.audioDirectory
        for file in [oldName, name] {
            try Data("ID3audio".utf8).write(to: directory.appending(path: file))
        }
        defer {
            for file in [oldName, name] { try? FileManager.default.removeItem(at: directory.appending(path: file)) }
            BackgroundDownloader.clearInFlight(episode.episodeID)
        }
        BackgroundDownloader.markInFlight(episode.episodeID, episodeID: episode.episodeID, fileName: name)
        XCTAssertTrue(BackgroundWork.reconcileDownloads(in: context))
        XCTAssertEqual(episode.localFileName, name)
        XCTAssertNil(BackgroundDownloader.inFlightFileNames[episode.episodeID])
    }

    func testLegacyTransferMappingPreventsCrossFeedGUIDAmbiguity() throws {
        let context = try makeContext()
        let first = makeEpisode("shared-guid")
        let second = makeEpisode("shared-guid")
        first.enclosureURL = "https://one.example/episode.mp3"
        second.enclosureURL = "https://two.example/episode.mp3"
        _ = first.ensureIdentity()
        _ = second.ensureIdentity()
        context.insert(first)
        context.insert(second)
        try context.save()

        let transferID = first.guid
        let url = try XCTUnwrap(URL(string: first.enclosureURL))
        let name = BackgroundDownloader.fileName(for: transferID, url: url)
        let destination = BackgroundDownloader.audioDirectory.appending(path: name)
        try Data("ID3audio".utf8).write(to: destination)
        defer {
            try? FileManager.default.removeItem(at: destination)
            BackgroundDownloader.clearInFlight(transferID)
        }
        BackgroundDownloader.markInFlight(transferID)

        XCTAssertFalse(BackgroundWork.reconcileDownloads(in: context),
                       "a raw GUID collision must never choose an arbitrary feed")
        XCTAssertNil(first.localFileName)
        XCTAssertNil(second.localFileName)

        BackgroundDownloader.bindTransfer(transferID, toEpisodeID: first.episodeID)
        XCTAssertTrue(BackgroundWork.reconcileDownloads(in: context))
        XCTAssertEqual(first.localFileName, name)
        XCTAssertNil(second.localFileName)
    }

    func testResumedTaskMatchesLegacyDescriptionWithoutCreatingANewIdentity() {
        XCTAssertTrue(BackgroundDownloader.taskDescription(
            "legacy-guid", matches: "internal-id", legacyGUID: "legacy-guid"))
        XCTAssertTrue(BackgroundDownloader.taskDescription(
            "internal-id", matches: "internal-id", legacyGUID: "legacy-guid"))
        XCTAssertFalse(BackgroundDownloader.taskDescription(
            "other", matches: "internal-id", legacyGUID: "legacy-guid"))
    }

    func testTheBackgroundSessionIsConfiguredToActuallyTransfer() {
        let config = BackgroundDownloader.makeSessionConfiguration(
            identifier: "ListenArcTests.transfer-policy")
        // A discretionary session hands the start time to the system, which
        // waits for charging and Wi-Fi; and cellular counts as expensive, so
        // allowsCellularAccess alone does not permit it. These three together
        // decide whether a queued episode ever arrives.
        XCTAssertFalse(config.isDiscretionary)
        XCTAssertTrue(config.allowsCellularAccess)
        XCTAssertTrue(config.allowsExpensiveNetworkAccess)
        XCTAssertTrue(config.sessionSendsLaunchEvents,
                      "the relaunch is what delivers a transfer that outlived us")
    }
}
