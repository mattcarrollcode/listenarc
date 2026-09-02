import Foundation
import SwiftData
import XCTest
@testable import ListenArc

/// Simulator coverage for the decisions around resumability and chaining.
/// The Simulator has no SpeechAnalyzer assets and never launches BG tasks, so
/// these tests exercise the same seams those system callbacks use without
/// pretending either facility is available here.
@MainActor
final class BackgroundPreparationTests: XCTestCase {
    private nonisolated(unsafe) var containers: [ModelContainer] = []

    nonisolated override func tearDown() {
        containers = []
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        return container.mainContext
    }

    private func makeEpisode(_ guid: String, date: Date = .now) -> Episode {
        Episode(guid: guid, title: guid, pubDate: date, duration: 3_600,
                enclosureURL: "https://example.com/\(guid).mp3")
    }

    // MARK: 3.1 — resumable transcription

    func testCheckpointResumeMatchesTheUninterruptedFixtureWithoutASeam() throws {
        let fixture = try XCTUnwrap(SampleData.load(size: .large)).segments
        let cancellationTarget = try XCTUnwrap(fixture.last?.end) * 0.5
        var firstPass = TranscriptionService.CheckpointAccumulator(
            resumingFrom: 0)
        var durable: [TranscriptSegment] = []
        var checkpoint: TimeInterval = 0
        for segment in fixture {
            if let emitted = firstPass.append(segment) {
                durable.append(contentsOf: emitted.batch)
                checkpoint = emitted.completeThrough
            }
            if segment.end >= cancellationTarget { break }
        }
        XCTAssertGreaterThan(checkpoint, 0)
        XCTAssertLessThan(durable.count, fixture.count)

        // A checkpoint is always the end of a complete emitted segment. The
        // resumed file analyzer keeps absolute episode timestamps before they
        // reach this stitch.
        var secondPass = TranscriptionService.CheckpointAccumulator(
            resumingFrom: checkpoint)
        for segment in fixture where segment.end > checkpoint {
            _ = secondPass.append(segment)
        }
        let stitched = TranscriptionService.stitch(
            completed: durable, resumed: secondPass.segments, after: checkpoint)

        XCTAssertEqual(stitched, fixture)
        XCTAssertEqual(try TranscriptSegment.encode(stitched),
                       try TranscriptSegment.encode(fixture),
                       "resuming must produce byte-identical stored JSON")
        let seamIndex = try XCTUnwrap(
            fixture.firstIndex(where: { $0.end == checkpoint }))
        XCTAssertEqual(stitched.filter { $0 == fixture[seamIndex] }.count, 1,
                       "the last checkpointed segment must not be duplicated")
        XCTAssertEqual(stitched[seamIndex + 1], fixture[seamIndex + 1],
                       "the first resumed segment must not be dropped")
    }

    func testTranscriptCheckpointFieldsLightweightMigrateAnExistingStore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "ListenArcMigration-\(UUID().uuidString)",
                       directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appending(path: "library.store")

        // This test-only model has the shipped Episode attributes from before
        // the two additions and, importantly, the same entity name. It writes
        // a real store whose model metadata has never seen either new column.
        let oldSchema = Schema([LegacyPreparationSchema.Episode.self])
        XCTAssertNotNil(oldSchema.entitiesByName["Episode"])
        do {
            let configuration = ModelConfiguration(
                "ListenArcMigration", schema: oldSchema, url: storeURL,
                cloudKitDatabase: .none)
            let container = try ModelContainer(
                for: oldSchema, configurations: configuration)
            let episode = LegacyPreparationSchema.Episode(
                guid: "legacy-checkpoint-store")
            container.mainContext.insert(episode)
            try container.mainContext.save()
        }

        let currentSchema = Schema([Podcast.self, Episode.self, AdSegment.self,
                                    Chapter.self, Annotation.self])
        let configuration = ModelConfiguration(
            "ListenArcMigration", schema: currentSchema, url: storeURL,
            cloudKitDatabase: .none)
        let reopened = try ModelContainer(
            for: currentSchema, configurations: configuration)
        let migrated = try XCTUnwrap(
            try reopened.mainContext.fetch(FetchDescriptor<Episode>()).first)

        XCTAssertEqual(migrated.guid, "legacy-checkpoint-store")
        XCTAssertNil(migrated.transcriptCompleteThrough)
        XCTAssertNil(migrated.preparationRequestedAt)
    }

    // MARK: 3.2 — runtime loss

    func testCancellationPreservesCheckpointAndDoesNotSpendRetryBudget() throws {
        let context = try makeContext()
        let episode = makeEpisode("cancelled-transcript")
        let prefix = [TranscriptSegment(start: 0, end: 65, text: "saved")]
        let data = try JSONEncoder().encode(prefix)
        episode.transcriptJSON = data
        episode.transcriptCompleteThrough = 65
        episode.preparationRequestedAt = .now
        episode.processing = .transcribing
        context.insert(episode)
        try context.save()

        Pipeline(context: context).pauseAfterCancellation(episode)

        XCTAssertEqual(episode.processing, .paused)
        XCTAssertEqual(episode.transcriptJSON, data)
        XCTAssertEqual(episode.transcriptCompleteThrough, 65)
        XCTAssertNil(episode.lastFailedAt)
        XCTAssertNil(episode.preparationFailureCount)
        XCTAssertTrue(episode.needsPreparation(),
                      "a pause has no failure backoff and remains immediately eligible")
        XCTAssertEqual(Pipeline.forecast(for: episode).currentLabel,
                       "Paused — resumes in the background")
    }

    func testUIKitStageExpiryOnlyCancelsWithoutASystemTask() {
        var cancellations = 0
        BackgroundRuntime.resetForTesting()

        BackgroundRuntime.handleStageExpiration(named: "test") {
            cancellations += 1
        }
        XCTAssertEqual(cancellations, 1)

        BackgroundRuntime.beginSystemTask()
        BackgroundRuntime.handleStageExpiration(named: "test") {
            cancellations += 1
        }
        XCTAssertEqual(cancellations, 1,
                       "UIKit expiry says nothing while a BG task owns runtime")
        BackgroundRuntime.endSystemTask()
    }

    // MARK: 3.3 and 3.4 — chaining and draining

    func testDownloadDeliveryChainsWhenReconciliationIsFalseButWorkIsPending() {
        var submissions = 0
        let submitted = BackgroundWork.chainDownloadDelivery(
            reconciled: false, hasPending: true) { submissions += 1 }

        XCTAssertTrue(submitted)
        XCTAssertEqual(submissions, 1)
    }

    func testDrainerUsesPendingOrderAndExpiryQueuesTheRemainder() async throws {
        let context = try makeContext()
        let defaults = UserDefaults.standard
        let key = AppDefaults.autoPrepareQueuedEpisodesKey
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        defaults.set(true, forKey: key)

        let base = Date(timeIntervalSinceReferenceDate: 10_000)
        for index in 0..<3 {
            let episode = makeEpisode(
                "drain-\(index)", date: base.addingTimeInterval(Double(-index)))
            episode.addedToQueueAt = base.addingTimeInterval(Double(index))
            context.insert(episode)
        }
        try context.save()

        let expected = BackgroundWork.pendingEpisodes(in: context).map(\.guid)
        var observed: [String] = []
        var expired = false
        let result = await BackgroundPreparationDrainer.run(
            fetchPending: { BackgroundWork.pendingEpisodes(in: context) },
            isExpired: { expired },
            process: { episode in
                observed.append(episode.guid)
                episode.processing = .ready
                expired = true
            })

        XCTAssertEqual(observed, Array(expected.prefix(1)))
        XCTAssertTrue(result.expired)
        XCTAssertEqual(result.remaining, 2)
        var successors = 0
        XCTAssertTrue(BackgroundWork.chainRemainingPreparation(
            remaining: result.remaining) { successors += 1 })
        XCTAssertEqual(successors, 1)
    }

    // MARK: 3.6 and 3.7 — durable intent and transfer admission

    func testExplicitPreparationIntentIsPendingOutsideEveryAutomationSet() throws {
        let context = try makeContext()
        let podcast = Podcast(
            feedURL: "https://example.com/manual.xml", title: "Manual")
        podcast.autoPrepareEpisodeCount = 0
        let episode = makeEpisode("manual-request")
        episode.podcast = podcast
        episode.preparationRequestedAt = .now
        context.insert(podcast)
        context.insert(episode)
        try context.save()

        XCTAssertNil(episode.addedToQueueAt)
        XCTAssertEqual(podcast.preparesLatestCount, 0)
        XCTAssertEqual(BackgroundWork.pendingEpisodes(in: context).map(\.guid),
                       [episode.guid])
    }

    func testConcurrentStartAndDownloadAdmissionCreatesOneTransfer() async {
        let guid = "one-transfer-\(UUID().uuidString)"
        let start = Task { @MainActor in
            BackgroundDownloadStartGate.claim(guid)
        }
        let download = Task { @MainActor in
            BackgroundDownloadStartGate.claim(guid)
        }
        let claims = await [start.value, download.value]

        XCTAssertEqual(claims.filter { $0 }.count, 1,
                       "only the winning path may create the URLSession task")
        BackgroundDownloadStartGate.release(guid)
    }
}

private enum LegacyPreparationSchema {
    @Model
    final class Episode {
        @Attribute(.unique) var guid: String
        var title: String
        var subtitle: String
        var pubDate: Date
        var duration: Double
        var enclosureURL: String
        var enclosureLength: Int64?
        var localFileName: String?
        var playPosition: Double
        var isPlayed: Bool
        var playedAt: Date?
        var addedToQueueAt: Date?
        var processingRaw: Int
        var lastFailedAt: Date?
        var preparationFailureCount: Int?
        var transcriptJSON: Data?

        init(guid: String) {
            self.guid = guid
            self.title = "Legacy"
            self.subtitle = ""
            self.pubDate = .now
            self.duration = 3_600
            self.enclosureURL = "https://example.com/legacy.mp3"
            self.enclosureLength = 0
            self.localFileName = nil
            self.playPosition = 0
            self.isPlayed = false
            self.playedAt = nil
            self.addedToQueueAt = nil
            self.processingRaw = ProcessingState.none.rawValue
            self.lastFailedAt = nil
            self.preparationFailureCount = nil
            self.transcriptJSON = nil
        }
    }
}
