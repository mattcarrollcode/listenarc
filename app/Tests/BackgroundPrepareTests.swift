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
    private nonisolated(unsafe) var container: ModelContainer?

    nonisolated override func tearDown() {
        container = nil
        super.tearDown()
    }

    private func makeEpisode(guid: String) throws -> (Episode, ModelContext) {
        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self])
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

    private var permittedIdentifiers: [String] {
        Bundle.main.object(
            forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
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

    /// The crash this file exists for, at its actual source.
    ///
    /// `BGTaskScheduler.submit` distinguishes two kinds of unknown identifier.
    /// One the Info.plist does not permit throws `BGTaskSchedulerErrorDomain`
    /// Code 3, which `submit` logs. One the Info.plist *does* permit but that
    /// has no registered launch handler raises
    /// NSInternalInconsistencyException — "No launch handler registered for
    /// task with identifier" — which Swift cannot catch and which an
    /// Objective-C `@try`/`@catch` does not save the process from either.
    ///
    /// A wildcard entry permits every suffix, so it turns every such mismatch
    /// into the fatal kind. Listing the identifiers concretely is what keeps
    /// them recoverable.
    func testPermittedIdentifiersAreConcreteAndComplete() {
        XCTAssertFalse(permittedIdentifiers.isEmpty,
                       "Info.plist lost its permitted identifiers")
        for identifier in permittedIdentifiers {
            XCTAssertFalse(
                identifier.contains("*"),
                "\(identifier) permits unregistered suffixes; a submission of one terminates the app")
        }
        // Everything the app can submit has to be listed, or the system
        // refuses to register a handler for it at launch.
        let submittable = Set([BackgroundIdentifiers.processing,
                               BackgroundIdentifiers.refresh]
                              + BackgroundIdentifiers.continuedSlots)
        XCTAssertTrue(
            submittable.isSubset(of: Set(permittedIdentifiers)),
            "identifiers the app submits are missing from BGTaskSchedulerPermittedIdentifiers")
    }

    /// The launch handlers really installed, so the gates in `BackgroundWork`
    /// are permitting real submissions rather than silently disabling them.
    func testEveryContinuedSlotRegistersAtLaunch() {
        XCTAssertEqual(Set(BackgroundWork.availableContinuedSlots),
                       Set(BackgroundIdentifiers.continuedSlots),
                       "a slot failed to register; its preparation gets no progress UI")
    }

    func testPreparingAnEpisodeDoesNotTerminateTheApp() throws {
        let (episode, context) = try makeEpisode(guid: "prepare-now")
        let pipeline = Pipeline(context: context)

        BackgroundWork.prepareNow(episode, pipeline: pipeline)

        XCTAssertNotNil(episode.preparationRequestedAt)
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
        XCTAssertNotNil(episode.preparationRequestedAt)
        XCTAssertTrue(pipeline.isRunning(episode.guid),
                      "queueing with auto-prepare on must start preparation")
    }
}
