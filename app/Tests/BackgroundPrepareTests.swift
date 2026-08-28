import BackgroundTasks
import Foundation
import SwiftData
import XCTest
@testable import ListenArc

/// Preparing an episode and queueing one both funnel into
/// `BackgroundWork.prepareNow`, which submits a continued-processing request.
/// `BGTaskScheduler` raises `NSInternalInconsistencyException` — uncatchable
/// from Swift — when a submitted identifier has no registered launch handler,
/// so these cover the submission path end to end rather than in pieces.
@MainActor
final class BackgroundPrepareTests: XCTestCase {
    /// Retained for the duration of a test: releasing the container resets its
    /// context and every model instance taken from it becomes unusable.
    private var container: ModelContainer?

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    private func makeEpisode(guid: String) throws -> (Episode, ModelContext) {
        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self, Playlist.self])
        let opened = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        container = opened
        let context = opened.mainContext
        let episode = Episode(guid: guid, title: "Prepare me", pubDate: .now,
                              duration: 1800,
                              enclosureURL: "https://example.com/\(guid).mp3")
        context.insert(episode)
        try context.save()
        return (episode, context)
    }

    /// A wildcard is rejected by `register` even when the Info.plist advertises
    /// it, so an identifier built from one can never be submitted safely.
    func testContinuedSlotsAreConcreteRegisteredIdentifiers() {
        XCTAssertFalse(BackgroundIdentifiers.continuedSlots.isEmpty)
        for identifier in BackgroundIdentifiers.continuedSlots {
            XCTAssertFalse(identifier.contains("*"),
                           "\(identifier) cannot be registered and must never be submitted")
            XCTAssertTrue(
                identifier.hasPrefix(BackgroundIdentifiers.continuedPrefix),
                "\(identifier) is outside the Info.plist permitted prefix")
        }
        XCTAssertTrue(
            Set(BackgroundWork.availableContinuedSlots)
                .isSubset(of: Set(BackgroundIdentifiers.continuedSlots)),
            "only identifiers registered at launch may be submitted")
    }

    func testPreparingAnEpisodeDoesNotTerminateTheApp() throws {
        let (episode, context) = try makeEpisode(guid: "prepare-now")
        let pipeline = Pipeline(context: context)

        BackgroundWork.prepareNow(episode, pipeline: pipeline)

        XCTAssertTrue(pipeline.isRunning(episode.guid),
                      "the tap must hand the episode to the pipeline")
    }

    func testQueueingAnEpisodeDoesNotTerminateTheApp() throws {
        let (episode, context) = try makeEpisode(guid: "queue-now")
        let pipeline = Pipeline(context: context)
        let app = AppModel()
        let previous = app.autoPrepareQueuedEpisodes
        defer { app.autoPrepareQueuedEpisodes = previous }
        app.autoPrepareQueuedEpisodes = true

        EpisodeAutomation.queue(episode, context: context, app: app,
                                pipeline: pipeline)

        XCTAssertNotNil(episode.addedToQueueAt)
        XCTAssertTrue(pipeline.isRunning(episode.guid),
                      "queueing with auto-prepare on must start preparation")
    }
}
