import Foundation
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import ListenArc

/// The queue-position setting and the two ways an OPML export gets in.
@MainActor
final class QueuePlacementAndImportTests: XCTestCase {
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

    private func makeEpisode(_ guid: String, published: Date) -> Episode {
        Episode(guid: guid, title: guid, pubDate: published, duration: 1_800,
                enclosureURL: "https://example.com/\(guid).mp3")
    }

    /// Runs `body` with the queue-position default forced, then restores it.
    private func withQueueTop(_ atTop: Bool, _ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let key = AppDefaults.addToQueueTopKey
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        defaults.set(atTop, forKey: key)
        try body()
    }

    private func queueOrder(in context: ModelContext) -> [String] {
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.addedToQueueAt != nil },
            sortBy: [SortDescriptor(\Episode.addedToQueueAt)])
        return ((try? context.fetch(descriptor)) ?? []).map(\.guid)
    }

    // MARK: queue placement

    /// The shipped default. Queueing something is nearly always "play this
    /// next", so a new episode has to clear a queue that is already long.
    func testTopIsTheRegisteredDefault() {
        let defaults = UserDefaults()
        AppDefaults.register(defaults)
        XCTAssertTrue(defaults.bool(forKey: AppDefaults.addToQueueTopKey))
    }

    func testPlacementHonoursTheSettingInBothDirections() throws {
        let base = Date(timeIntervalSinceReferenceDate: 100_000)
        for atTop in [true, false] {
            let context = try makeContext()
            let existing = makeEpisode("existing", published: base)
            existing.addedToQueueAt = base
            context.insert(existing)
            let fresh = makeEpisode("fresh", published: base.addingTimeInterval(60))
            context.insert(fresh)
            try context.save()

            withQueueTop(atTop) {
                EpisodeAutomation.placeInQueue([fresh], context: context)
            }

            XCTAssertEqual(queueOrder(in: context),
                           atTop ? ["fresh", "existing"] : ["existing", "fresh"],
                           "atTop=\(atTop)")
        }
    }

    /// A feed refresh queues several episodes at once. They must land together
    /// and in date order, not interleave with what is already queued.
    func testABatchStaysAdjacentAndNewestFirstAtTheTop() throws {
        let context = try makeContext()
        let base = Date(timeIntervalSinceReferenceDate: 200_000)
        let existing = makeEpisode("existing", published: base)
        existing.addedToQueueAt = base
        context.insert(existing)
        let batch = (0..<3).map {
            makeEpisode("new-\($0)", published: base.addingTimeInterval(Double($0)))
        }
        for episode in batch { context.insert(episode) }
        try context.save()

        withQueueTop(true) {
            EpisodeAutomation.placeInQueue(batch, context: context)
        }

        XCTAssertEqual(queueOrder(in: context),
                       ["new-2", "new-1", "new-0", "existing"])
    }

    /// Drag-to-reorder rewrites `addedToQueueAt` relative to the moment it ran,
    /// so an appended episode cannot just take `.now` and assume it is last.
    func testAppendingClearsAQueueReorderedIntoTheFuture() throws {
        let context = try makeContext()
        let future = Date.now.addingTimeInterval(3_600)
        let existing = makeEpisode("existing", published: .now)
        existing.addedToQueueAt = future
        context.insert(existing)
        let fresh = makeEpisode("fresh", published: .now)
        context.insert(fresh)
        try context.save()

        withQueueTop(false) {
            EpisodeAutomation.placeInQueue([fresh], context: context)
        }

        XCTAssertEqual(queueOrder(in: context), ["existing", "fresh"])
    }

    func testAlreadyQueuedEpisodesAreNotMoved() throws {
        let context = try makeContext()
        let base = Date(timeIntervalSinceReferenceDate: 300_000)
        let queued = makeEpisode("queued", published: base)
        queued.addedToQueueAt = base
        context.insert(queued)
        try context.save()

        withQueueTop(true) {
            EpisodeAutomation.placeInQueue([queued], context: context)
        }

        XCTAssertEqual(queued.addedToQueueAt, base)
    }

    // MARK: OPML

    /// The share-sheet integration is entirely Info.plist. If an edit to
    /// project.yml drops either half, ListenArc silently stops appearing as a
    /// destination for another app's export — with no build or runtime error.
    func testInfoPlistClaimsOPMLSoOtherAppsCanShareToUs() throws {
        let declared = Bundle.main.object(
            forInfoDictionaryKey: "UTImportedTypeDeclarations") as? [[String: Any]]
        let opml = try XCTUnwrap(declared?.first {
            $0["UTTypeIdentifier"] as? String == "org.opml.opml"
        }, "the app must declare the OPML type; there is no system UTI for it")
        let tags = opml["UTTypeTagSpecification"] as? [String: Any]
        XCTAssertEqual(tags?["public.filename-extension"] as? [String], ["opml"])

        let documents = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]]
        let handled = try XCTUnwrap(documents?.first {
            ($0["LSItemContentTypes"] as? [String])?.contains("org.opml.opml") == true
        }, "declaring the type is not enough; the app must also claim to open it")
        XCTAssertEqual(handled["CFBundleTypeRole"] as? String, "Viewer")
        XCTAssertEqual(UTType.opml.preferredFilenameExtension, "opml")
    }

    /// A shared file is copied into our own Documents/Inbox and is then ours
    /// to remove. Left behind, every export anyone ever shares stays on disk.
    func testReadingAnInboxCopyConsumesIt() throws {
        let inbox = URL.documentsDirectory.appending(path: "Inbox",
                                                     directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inbox,
                                                withIntermediateDirectories: true)
        let file = inbox.appending(path: "shared-\(UUID().uuidString).opml")
        let xml = Data("""
            <opml version="1.0"><body>
            <outline type="rss" text="Show" xmlUrl="https://example.com/f.xml"/>
            </body></opml>
            """.utf8)
        try xml.write(to: file)

        let read = try OPMLImport.read(file)

        XCTAssertEqual(read, xml)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                       "the Inbox copy must not outlive the import")
        XCTAssertEqual(OPMLParser.parse(read).map(\.feedURL),
                       ["https://example.com/f.xml"])
    }

    /// A file the user picked in Files lives in another container. Deleting it
    /// would be destroying something the app was only lent.
    func testReadingAPickedFileLeavesItWhereItIs() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "opml-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "subscriptions.opml")
        try Data("<opml/>".utf8).write(to: file)

        _ = try OPMLImport.read(file)

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testAnOPMLWithNoSubscriptionsIsReportedRatherThanSilentlyEmpty() async throws {
        let context = try makeContext()
        do {
            _ = try await OPMLImport.run(
                Data("<opml version=\"1.0\"><body/></opml>".utf8),
                context: context, app: nil, pipeline: nil)
            XCTFail("an export with no feeds must not look like a successful import")
        } catch {
            XCTAssertEqual(error as? OPMLImportError, .noSubscriptions)
        }
    }
}

/// The strings handed to `BGContinuedProcessingTask`.
@MainActor
final class ContinuedTaskTextTests: XCTestCase {
    /// A feed trims its titles at parse time but nothing collapses a newline
    /// inside one, and an embedded newline in a system label buys a blank line.
    func testEmbeddedWhitespaceIsCollapsedIntoOneLine() {
        XCTAssertEqual(
            BackgroundWork.continuedTaskText("The Next\n\nMichael Burry  (EP. 4)"),
            "The Next Michael Burry (EP. 4)")
        XCTAssertEqual(
            BackgroundWork.continuedTaskText("  71. Mannequins\t"),
            "71. Mannequins")
        XCTAssertEqual(BackgroundWork.continuedTaskText("Transcribing"),
                       "Transcribing")
    }

    /// The title slot is a single line the system sizes its layout from, so an
    /// episode title — unbounded, and routinely long enough to overflow —
    /// belongs in the subtitle. These are the only two stage labels that ever
    /// reach the title slot.
    func testEveryStageLabelIsShortEnoughForTheTitleSlot() {
        var progress = PipelineProgress()
        var labels: [String] = []
        progress.download.phase = .active
        labels.append(progress.currentLabel)
        progress.download.phase = .done
        progress.transcribe.phase = .active
        labels.append(progress.currentLabel)
        progress.transcribe.phase = .done
        progress.analyze.phase = .active
        labels.append(progress.currentLabel)

        XCTAssertEqual(labels, ["Downloading", "Transcribing", "Finding ads"])
        for label in labels {
            XCTAssertLessThanOrEqual(label.count, 24, "\(label) may overflow")
            XCTAssertFalse(label.contains("\n"))
        }
    }
}
