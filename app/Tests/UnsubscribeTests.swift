import AdDetectionCore
import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class UnsubscribeTests: XCTestCase {
    private final class SilentTransport: PlaybackTransporting {
        var eventHandler: ((PlaybackTransportEvent) -> Void)?
        func load(url: URL, initialTime: Double, generation: Int) {}
        func play(rate: Double) {}
        func setRate(_ rate: Double) {}
        func pause() {}
        func seek(to seconds: Double) {}
        func stop() {}
    }

    private final class SilentPublisher: PlaybackPublishing {
        func installRemoteCommands(_ commands: PlaybackRemoteCommands) {}
        func publish(_ snapshot: PlaybackNowPlayingSnapshot) {}
        func clear() {}
        func setNextEnabled(_ enabled: Bool) {}
    }

    private nonisolated(unsafe) var container: ModelContainer?

    nonisolated override func tearDown() {
        container = nil
        super.tearDown()
    }

    /// Playing, generating chapters, and downloaded all at once: the deletion
    /// must stop each without a delayed callback reading a deleted model.
    func testUnsubscribingMidWorkStopsEverythingAndDeletesAudio() async throws {
        let opened = try makeChapterFixtureContainer()
        container = opened
        let context = opened.mainContext
        let podcast = Podcast(feedURL: "https://example.com/\(UUID().uuidString)",
                              title: "Show")
        context.insert(podcast)
        let episode = try insertReadyChapterEpisode(into: context)
        episode.podcast = podcast
        let name = "unsubscribe-\(UUID().uuidString).mp3"
        let audio = BackgroundDownloader.audioDirectory.appending(path: name)
        try Data("ID3fixture".utf8).write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }
        episode.localFileName = name
        episode.analysisAssetIdentity = episode.currentAssetIdentity
        episode.structureJSON = try StructureRecord(
            modelVersion: "structure-fixture", textSHA256: "fixture",
            chapters: [StructureChapter(first: 0, last: 47, start: 0, kind: .content)]).encoded()
        try context.save()

        let pipeline = Pipeline(
            context: context,
            chapterAdmitted: { _ in true })
        let player = PlayerService(transport: SilentTransport(), publisher: SilentPublisher())
        player.attach(modelContext: context)
        XCTAssertTrue(player.load(episode, autoplay: false))
        let id = episode.episodeID
        pipeline.requestChapters(episode)
        try await waitUntil {
            if case .running(_, let total)? = pipeline.chapterWork.statuses[id] { return total > 0 }
            return false
        }

        try EpisodeRepository(context: context, pipeline: pipeline)
            .unsubscribe(podcast, player: player)
        await pipeline.chapterWork.waitUntilIdle()

        XCTAssertNil(player.current)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertTrue(try context.fetch(FetchDescriptor<Podcast>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Episode>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Chapter>()).isEmpty)
        XCTAssertTrue(pipeline.chapterWork.statuses.isEmpty)
        XCTAssertTrue(pipeline.isForgotten(id))
    }

    func testOrphanSweepKeepsReferencedInFlightAndRecentAudio() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "orphans-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = Date.now.addingTimeInterval(-3 * 86_400)
        let transferStem = BackgroundDownloader.fileStem(for: "transfer")
        for (name, modified) in [
            ("kept.mp3", old), ("orphan.mp3", old), ("\(transferStem).m4a", old),
            ("recent.mp3", Date.now), (".staging-old", old), (".staging-new", Date.now),
            (".progressive-old", old), (".progressive-new", Date.now)
        ] {
            let url = directory.appending(path: name)
            try Data([1]).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: modified], ofItemAtPath: url.path)
        }

        let found = DownloadStore.orphanedFiles(
            in: directory, referenced: ["kept.mp3"], protectedStems: [transferStem])

        XCTAssertEqual(Set(found.map(\.lastPathComponent)), ["orphan.mp3", ".staging-old", ".progressive-old"])
    }
}
