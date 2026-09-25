import BackgroundTasks
import Foundation
import SwiftData
import XCTest
@testable import ListenArc

/// Prepare now, queueing, and reprocessing all reach `BGTaskScheduler`. It
/// raises `NSInternalInconsistencyException` — uncatchable from Swift — when
/// a submitted identifier has no registered launch handler, so these cover
/// the submission path end to end. None of them may submit a
/// continued-processing request: those always show a Live Activity (G4).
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
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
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

    private func submissions(during body: () throws -> Void) rethrows -> [BGTaskRequest] {
        var requests: [BGTaskRequest] = []
        BackgroundWork.submissionObserver = { requests.append($0) }
        defer { BackgroundWork.submissionObserver = nil }
        try body()
        return requests
    }

    private func assertSilent(_ requests: [BGTaskRequest],
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(requests.isEmpty, "leaving mid-way must find a processing request",
                       file: file, line: line)
        for request in requests {
            XCTAssertFalse(request is BGContinuedProcessingTaskRequest,
                           "\(request.identifier) would show a Live Activity", file: file, line: line)
            XCTAssertTrue(BackgroundIdentifiers.processingIdentifiers.contains(request.identifier),
                          "\(request.identifier) is not a processing request", file: file, line: line)
        }
    }

    /// `BGTaskScheduler.submit` distinguishes two kinds of unknown identifier.
    /// One the Info.plist does not permit throws, which `submit` logs. One the
    /// Info.plist *does* permit but that has no registered launch handler
    /// raises NSInternalInconsistencyException, which nothing can catch. A
    /// wildcard entry turns every mismatch into the fatal kind, so the list
    /// is concrete — and it keeps the retired continued-processing slots for
    /// one release, so a request an earlier build left pending still finds
    /// its no-op handler.
    func testPermittedIdentifiersAreConcreteAndComplete() {
        XCTAssertFalse(permittedIdentifiers.isEmpty,
                       "Info.plist lost its permitted identifiers")
        for identifier in permittedIdentifiers {
            XCTAssertFalse(
                identifier.contains("*"),
                "\(identifier) permits unregistered suffixes; a submission of one terminates the app")
        }
        let registered = Set(BackgroundIdentifiers.processingIdentifiers
                             + [BackgroundIdentifiers.refresh]
                             + BackgroundIdentifiers.retiredContinuedSlots)
        XCTAssertTrue(
            registered.isSubset(of: Set(permittedIdentifiers)),
            "identifiers the app registers are missing from BGTaskSchedulerPermittedIdentifiers")
    }

    /// The launch handlers really installed, so the gates in `BackgroundWork`
    /// permit real submissions rather than silently disabling them.
    func testEveryIdentifierRegistersAtLaunch() {
        XCTAssertEqual(BackgroundWork.registeredProcessingIdentifiers,
                       Set(BackgroundIdentifiers.processingIdentifiers))
        XCTAssertEqual(Set(BackgroundWork.registeredRetiredSlots),
                       Set(BackgroundIdentifiers.retiredContinuedSlots),
                       "a request an earlier build left pending would find no handler")
    }

    func testPreparingAnEpisodeIsSilent() throws {
        let (episode, context) = try makeEpisode(guid: "prepare-now")
        let pipeline = Pipeline(context: context)

        let requests = submissions {
            BackgroundWork.prepareNow(episode, pipeline: pipeline)
        }

        XCTAssertNotNil(episode.explicitPreparationAt)
        XCTAssertTrue(pipeline.isRunning(episode.guid),
                      "the tap must hand the episode to the pipeline")
        assertSilent(requests)
    }

    func testQueueingAnEpisodeIsSilent() throws {
        let (episode, context) = try makeEpisode(guid: "queue-now")
        let pipeline = Pipeline(context: context)
        let app = AppModel()
        let previous = app.autoPrepareQueuedEpisodes
        defer { app.autoPrepareQueuedEpisodes = previous }
        app.autoPrepareQueuedEpisodes = true

        let requests = submissions {
            EpisodeAutomation.queue(episode, context: context, app: app,
                                    pipeline: pipeline)
        }

        XCTAssertNotNil(episode.addedToQueueAt)
        XCTAssertNotNil(episode.preparationRequestedAt)
        XCTAssertTrue(pipeline.isRunning(episode.guid),
                      "queueing with auto-prepare on must start preparation")
        assertSilent(requests)
    }

    func testReprocessingIsSilent() throws {
        let (episode, context) = try makeEpisode(guid: "reprocess-now")
        let pipeline = Pipeline(context: context)

        let requests = submissions {
            pipeline.reprocess(episode, from: .download)
        }

        XCTAssertNotNil(episode.explicitPreparationAt)
        assertSilent(requests)
    }
}
