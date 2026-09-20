import SwiftData
import XCTest
#if canImport(ListenArc)
@testable import ListenArc
#else
@testable import ListenArcTransferHarness
#endif

@MainActor
final class LibraryDeletionTests: XCTestCase {
    func testFailedUnsubscribeCannotDeleteShowOnALaterSave() throws {
        let schema = LibrarySchema.current
        let container = try ModelContainer(for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = container.mainContext
        let podcast = Podcast(feedURL: "https://example.com/keep", title: "Keep")
        let episode = Episode(guid: "episode", title: "Keep episode", pubDate: .now,
            duration: 100, enclosureURL: "https://example.com/audio.mp3")
        context.insert(podcast); context.insert(episode); episode.podcast = podcast
        let chapter = Chapter(start: 0, title: "Keep chapter")
        chapter.episode = episode; context.insert(chapter)
        let annotation = Annotation(start: 10, end: 20, kind: "missed_ad")
        annotation.episode = episode; context.insert(annotation)
        try context.save()
        var writes = 0
        Persistence.requiredSaveOverride = { context in
            writes += 1
            if writes == 2 { throw CocoaError(.fileWriteOutOfSpace) }
            try context.save()
        }
        defer { Persistence.requiredSaveOverride = nil }
        XCTAssertThrowsError(try EpisodeRepository(context: context).unsubscribe(podcast, player: nil))
        Persistence.requiredSaveOverride = nil
        try context.save()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Chapter>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Annotation>()), 1)
    }
}
