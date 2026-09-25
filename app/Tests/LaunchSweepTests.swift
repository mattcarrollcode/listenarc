import Foundation
import SwiftData
import XCTest
@testable import ListenArc

/// The launch/foreground sweep reads the library on the main actor, so what it
/// asks for is a startup cost. These pin the two narrowings that made it cheap:
/// reconciliation now asks only about transfers this app started, and
/// latest-N preparation asks the store for a bounded window instead of
/// faulting a show's whole back catalogue.
@MainActor
final class LaunchSweepTests: XCTestCase {
    private nonisolated(unsafe) var container: ModelContainer?
    private nonisolated(unsafe) var written: [URL] = []

    nonisolated override func tearDown() {
        for url in written { try? FileManager.default.removeItem(at: url) }
        written = []
        container = nil
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self])
        let opened = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        container = opened
        return opened.mainContext
    }

    @discardableResult
    private func writeAudio(for episode: Episode) throws -> String {
        let url = try XCTUnwrap(URL(string: episode.enclosureURL))
        let name = BackgroundDownloader.fileName(for: episode.guid, url: url)
        let destination = BackgroundDownloader.audioDirectory.appending(path: name)
        try Data("ID3audio".utf8).write(to: destination)
        written.append(destination)
        return name
    }

    func testReconcileAttachesAFileDeliveredWhileTheAppWasGone() throws {
        let context = try makeContext()
        let episode = Episode(guid: "reconcile-in-flight", title: "Delivered",
                              pubDate: .now, duration: 60,
                              enclosureURL: "https://example.com/delivered.mp3")
        context.insert(episode)
        try context.save()
        let name = try writeAudio(for: episode)
        BackgroundDownloader.markInFlight(episode.guid)
        defer { BackgroundDownloader.clearInFlight(episode.guid) }

        BackgroundWork.reconcileDownloads(in: context)

        XCTAssertEqual(episode.localFileName, name)
        XCTAssertFalse(BackgroundDownloader.inFlightGUIDs.contains(episode.guid),
                       "an attached download is no longer in flight")
    }

    /// The narrowing itself: a file with no recorded transfer is not searched
    /// for, because scanning the library for one cost more than it saved.
    func testReconcileIgnoresEpisodesWithNoRecordedTransfer() throws {
        let context = try makeContext()
        let episode = Episode(guid: "reconcile-untracked", title: "Untracked",
                              pubDate: .now, duration: 60,
                              enclosureURL: "https://example.com/untracked.mp3")
        context.insert(episode)
        try context.save()
        try writeAudio(for: episode)
        BackgroundDownloader.clearInFlight(episode.guid)

        BackgroundWork.reconcileDownloads(in: context)

        XCTAssertNil(episode.localFileName)
    }

    func testLatestNPreparationSkipsEpisodesThatNeedNoWork() throws {
        let context = try makeContext()
        let podcast = Podcast(feedURL: "https://example.com/show.xml", title: "Show")
        podcast.autoPrepareEpisodeCount = 2
        context.insert(podcast)

        // Newest first: one already prepared, one played, then two that need work.
        let states: [(String, (Episode) -> Void)] = [
            ("ready", { $0.processing = .ready }),
            ("played", { $0.isPlayed = true }),
            ("needs-work-1", { _ in }),
            ("needs-work-2", { _ in }),
            ("needs-work-3", { _ in })
        ]
        for (offset, (guid, configure)) in states.enumerated() {
            let episode = Episode(
                guid: guid, title: guid,
                pubDate: Date(timeIntervalSince1970: 1_700_000_000 - Double(offset) * 86_400),
                duration: 1800,
                enclosureURL: "https://example.com/\(guid).mp3")
            configure(episode)
            episode.podcast = podcast
            context.insert(episode)
        }
        try context.save()

        let pending = BackgroundWork.pendingEpisodes(in: context).map(\.guid)

        XCTAssertEqual(pending, ["needs-work-1", "needs-work-2"])
    }
}
