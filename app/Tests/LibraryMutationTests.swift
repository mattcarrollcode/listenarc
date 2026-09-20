import Foundation
import SwiftData
import XCTest
import LibraryTransferCore
#if canImport(ListenArc)
@testable import ListenArc
#else
@testable import ListenArcTransferHarness
#endif

@MainActor final class LibraryMutationTests: XCTestCase {
    private func library() throws -> (ModelContainer, Episode) {
        let schema = LibrarySchema.current
        let container = try ModelContainer(for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        container.mainContext.autosaveEnabled = false
        let episode = Episode(guid: UUID().uuidString, title: "Episode", pubDate: .now, duration: 100, enclosureURL: "https://example.com/audio")
        container.mainContext.insert(episode)
        episode.addedToQueueAt = .now
        try Persistence.saveRequired(container.mainContext, operation: "Seed")
        return (container, episode)
    }

    func testPlaybackFailureRollsBackCompletionAndCanRetryImmediately() throws {
        let (container, episode) = try library()
        let context = container.mainContext
        let writer = PlaybackPositionPersistence(); writer.attach(modelContext: context)
        var callbacks = 0; writer.didCheckpoint = { _ in callbacks += 1 }
        let before = try context.fetch(FetchDescriptor<LibrarySyncOutbox>()).map(\.revision).sorted()
        Persistence.requiredSaveOverride = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        defer { Persistence.requiredSaveOverride = nil }
        XCTAssertFalse(writer.finish(episode: episode, measuredDuration: 100))
        XCTAssertFalse(episode.isPlayed)
        XCTAssertNotNil(episode.addedToQueueAt)
        XCTAssertEqual(episode.playPosition, 0)
        XCTAssertEqual(callbacks, 0)
        Persistence.requiredSaveOverride = nil
        try Persistence.saveRequired(context, operation: "Unrelated save")
        XCTAssertFalse(episode.isPlayed)
        XCTAssertEqual(try context.fetch(FetchDescriptor<LibrarySyncOutbox>()).map(\.revision).sorted(), before)
        writer.checkpoint(episode: episode, position: 40, measuredDuration: 100)
        XCTAssertEqual(episode.playPosition, 40)
        XCTAssertEqual(callbacks, 1)
        XCTAssertTrue(writer.finish(episode: episode, measuredDuration: 100))
        XCTAssertNil(episode.addedToQueueAt)
    }

    func testRetentionPreservesLogicalArtifactsAndDoesNotPublishTheirDeletion() throws {
        let (container, episode) = try library()
        let context = container.mainContext
        episode.localFileName = "test-audio.mp3"
        episode.audioSHA256 = String(repeating: "a", count: 64)
        episode.transcriptJSON = Data("transcript".utf8)
        episode.analysisAssetIdentity = episode.currentAssetIdentity
        episode.transcriptCheckpointAsset = episode.currentAssetIdentity
        let ad = AdSegment(start: 10, end: 20); ad.episode = episode; context.insert(ad)
        let chapter = Chapter(start: 0, title: "Generated", source: .generated); chapter.episode = episode; context.insert(chapter)
        try Persistence.saveRequired(context, operation: "Prepare")
        let before = try context.fetch(FetchDescriptor<LibrarySyncOutbox>()).map(\.revision).sorted()
        Persistence.requiredSaveOverride = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        defer { Persistence.requiredSaveOverride = nil }
        XCTAssertThrowsError(try EpisodeRepository(context: context).evictLocalAudio([episode]))
        Persistence.requiredSaveOverride = nil
        try Persistence.saveRequired(context, operation: "Unrelated save")
        XCTAssertEqual(episode.localFileName, "test-audio.mp3")
        try EpisodeRepository(context: context).evictLocalAudio([episode])
        XCTAssertNil(episode.localFileName)
        XCTAssertEqual(episode.transcriptJSON, Data("transcript".utf8))
        XCTAssertEqual(episode.logicalAssetIdentity, "sha256:" + String(repeating: "a", count: 64))
        XCTAssertEqual(episode.adSegments.count, 1)
        XCTAssertEqual(episode.chapters.count, 1)
        XCTAssertTrue(episode.activeAdSegments.isEmpty, "Unknown streamed audio must not use retained timings")
        XCTAssertEqual(try context.fetch(FetchDescriptor<LibrarySyncOutbox>()).map(\.revision).sorted(), before)
    }

    func testStaleAcknowledgmentCannotDropANewRewindAndClearBecomesTombstone() throws {
        let (container, episode) = try library()
        let context = container.mainContext
        let writer = PlaybackPositionPersistence(); writer.attach(modelContext: context)
        writer.checkpoint(episode: episode, position: 70, measuredDuration: 100, force: true)
        let receipts = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<LibrarySyncOutbox>()).map { ($0.key, $0.revision) })
        writer.checkpoint(episode: episode, position: 20, measuredDuration: 100, force: true, reopening: true)
        try LibrarySyncJournal.acknowledge(receipts, in: context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LibrarySyncOutbox>()), 1)
        try Persistence.transaction(context, operation: "Remove from queue") { episode.addedToQueueAt = nil }
        let fields = try context.fetch(FetchDescriptor<LibrarySyncField>())
        let queue = try XCTUnwrap(fields.first { $0.field == "addedToQueueAt" })
        let register = try JSONDecoder().decode(ReplicaRegister.self, from: queue.registerJSON)
        XCTAssertNotNil(register.selected)
        XCTAssertNil(register.selected?.value)
        try Persistence.transaction(context, operation: "Remove episode") { context.delete(episode) }
        let membership = try XCTUnwrap(try context.fetch(FetchDescriptor<LibrarySyncField>()).first { $0.entityKey.hasPrefix("episode:") && $0.field == "membership" })
        XCTAssertNil(try JSONDecoder().decode(ReplicaRegister.self, from: membership.registerJSON).selected?.value)
    }

    func testFrozenArchiveSchemaMigratesToJournalSchemaOnDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Library.store")
        do {
            let schema = LibrarySchemaV1.schema
            let old = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
            let episode = LibrarySchemaV1.Episode(); episode.guid = "old"; episode.title = "Keep"; episode.audioSHA256 = String(repeating: "b", count: 64)
            old.mainContext.insert(episode); try old.mainContext.save()
        }
        let schema = LibrarySchema.current
        let migrated = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        let episode = try XCTUnwrap(migrated.mainContext.fetch(FetchDescriptor<Episode>()).first)
        XCTAssertEqual(episode.title, "Keep")
        XCTAssertEqual(episode.audioSHA256, String(repeating: "b", count: 64))
        try Persistence.saveRequired(migrated.mainContext, operation: "Bootstrap journal")
        XCTAssertGreaterThan(try migrated.mainContext.fetchCount(FetchDescriptor<LibrarySyncField>()), 0)
    }

    func testQueueFailureDoesNotLeakIntoLaterSaves() throws {
        let (container, episode) = try library()
        let context = container.mainContext
        let queuedAt = episode.addedToQueueAt
        Persistence.requiredSaveOverride = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        defer { Persistence.requiredSaveOverride = nil }
        EpisodeAutomation.removeFromQueue(episode, context: context)
        Persistence.requiredSaveOverride = nil
        try Persistence.saveRequired(context, operation: "Unrelated save")
        XCTAssertEqual(episode.addedToQueueAt, queuedAt)
        EpisodeAutomation.removeFromQueue(episode, context: context)
        let suite = "LibraryMutationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(defaults: defaults); app.autoPrepareQueuedEpisodes = true
        Persistence.requiredSaveOverride = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        EpisodeAutomation.queue(episode, context: context, app: app, pipeline: nil)
        Persistence.requiredSaveOverride = nil
        try Persistence.saveRequired(context, operation: "Another unrelated save")
        XCTAssertNil(episode.addedToQueueAt)
        XCTAssertNil(episode.preparationRequestedAt)
        EpisodeAutomation.queue(episode, context: context, app: app, pipeline: nil)
        XCTAssertNotNil(episode.addedToQueueAt)
        XCTAssertNotNil(episode.preparationRequestedAt)
    }

    func testFailedFeedCommitPreservesEpisodesAndValidatorsTogether() throws {
        let (container, episode) = try library()
        let context = container.mainContext
        let podcast = Podcast(feedURL: "https://example.com/feed", title: "Original")
        podcast.feedETag = "old"
        context.insert(podcast); episode.podcast = podcast
        try Persistence.saveRequired(context, operation: "Seed show")
        let feed = ParsedFeed(title: "New title", items: [
            ParsedItem(guid: episode.guid, title: "Changed", pubDate: .now, duration: 100, enclosureURL: episode.enclosureURL),
            ParsedItem(guid: "new", title: "New episode", pubDate: .now, duration: 100, enclosureURL: "https://example.com/new")])
        Persistence.requiredSaveOverride = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        defer { Persistence.requiredSaveOverride = nil }
        XCTAssertFalse(FeedRefresh.apply(.modified(feed, .init(eTag: "new")), to: podcast, context: context, app: nil, pipeline: nil))
        Persistence.requiredSaveOverride = nil
        try Persistence.saveRequired(context, operation: "Unrelated save")
        XCTAssertEqual(podcast.title, "Original")
        XCTAssertEqual(podcast.feedETag, "old")
        XCTAssertEqual(episode.title, "Episode")
        XCTAssertEqual(podcast.episodes.count, 1)
        XCTAssertTrue(FeedRefresh.apply(.modified(feed, .init(eTag: "new")), to: podcast, context: context, app: nil, pipeline: nil))
        XCTAssertEqual(podcast.feedETag, "new")
        XCTAssertEqual(podcast.episodes.count, 2)
    }

    func testBaselineUsesEveryBatchAndIsIdempotent() async throws {
        let (container, _) = try library()
        let context = container.mainContext
        for index in 0..<40 {
            context.insert(Episode(guid: "legacy-\(index)", title: "Legacy", pubDate: .now, duration: 100, enclosureURL: "https://example.com/audio"))
        }
        try context.save() // Simulate a pre-journal store.
        try await LibrarySyncJournal.bootstrap(context)
        let rows = try context.fetch(FetchDescriptor<LibrarySyncField>()).filter { $0.field == "membership" && $0.entityKey.hasPrefix("episode:") }
        XCTAssertEqual(rows.count, 41)
        let revisions = try context.fetch(FetchDescriptor<LibrarySyncOutbox>()).map(\.revision).sorted()
        try await LibrarySyncJournal.bootstrap(context)
        XCTAssertEqual(try context.fetch(FetchDescriptor<LibrarySyncOutbox>()).map(\.revision).sorted(), revisions)
        XCTAssertTrue(try XCTUnwrap(context.fetch(FetchDescriptor<LibrarySyncReplica>()).first).bootstrapped)
    }

    func testDifferentRecordingCannotReuseCompleteTranscriptOrManualAdTimes() throws {
        let (container, episode) = try library()
        let context = container.mainContext
        episode.localFileName = "first.mp3"; episode.audioSHA256 = String(repeating: "a", count: 64)
        let first = episode.currentAssetIdentity
        episode.transcriptJSON = Data("complete transcript".utf8)
        episode.transcriptCheckpointAsset = first; episode.analysisAssetIdentity = first
        let manual = AdSegment(start: 10, end: 20, source: .user)
        manual.assetIdentity = first; manual.episode = episode; context.insert(manual)
        try Persistence.saveRequired(context, operation: "Bind original recording")
        XCTAssertTrue(episode.hasCompatibleCompleteTranscript)
        try EpisodeRepository(context: context).evictLocalAudio([episode])
        XCTAssertFalse(episode.hasCompatibleCompleteTranscript)
        episode.localFileName = "second.mp3"; episode.audioSHA256 = String(repeating: "b", count: 64)
        // Fresh detection on the second recording must not make the retained
        // manual segment from the first recording eligible for skipping.
        episode.analysisAssetIdentity = episode.currentAssetIdentity
        XCTAssertFalse(episode.hasCompatibleCompleteTranscript)
        XCTAssertTrue(episode.activeAdSegments.isEmpty)
        XCTAssertEqual(episode.adSegments.count, 1)
    }

    func testBaselineBelongsToTheCurrentInstallation() async throws {
        let (container, _) = try library()
        let context = container.mainContext
        try await LibrarySyncJournal.bootstrap(context)
        let defaults = UserDefaults.standard
        let key = "librarySyncInstallationID"
        let previous = defaults.string(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let replacement = UUID().uuidString
        defaults.set(replacement, forKey: key)
        let legacy = Episode(guid: "restored-legacy", title: "Restored", pubDate: .now, duration: 100, enclosureURL: "https://example.com/restored")
        context.insert(legacy)
        try context.save()
        try await LibrarySyncJournal.bootstrap(context)
        let replica = try XCTUnwrap(context.fetch(FetchDescriptor<LibrarySyncReplica>(predicate: #Predicate { $0.key == replacement })).first)
        XCTAssertTrue(replica.bootstrapped)
        let entityKey = "episode:\(legacy.episodeID)"
        XCTAssertFalse(try context.fetch(FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.entityKey == entityKey })).isEmpty)
    }

    func testReattachedFilenameRequiresFreshDigestAndFailureRestoresIt() throws {
        let (container, episode) = try library()
        episode.localFileName = "same.mp3"; episode.audioSHA256 = String(repeating: "a", count: 64)
        episode.downloadedEnclosureURL = episode.enclosureURL
        episode.transcriptJSON = Data("legacy".utf8)
        let oldAsset = episode.currentAssetIdentity
        try Persistence.saveRequired(container.mainContext, operation: "Original file")
        let attachment = EpisodeAudioAttachment(episode)
        attachment.apply(fileName: "same.mp3", enclosureURL: episode.enclosureURL)
        XCTAssertNil(episode.audioSHA256)
        XCTAssertEqual(episode.transcriptCheckpointAsset, oldAsset)
        XCTAssertFalse(episode.hasCompatibleCompleteTranscript)
        attachment.restore()
        XCTAssertEqual(episode.currentAssetIdentity, oldAsset)
        XCTAssertNil(episode.transcriptCheckpointAsset)
    }
}
