import Foundation
import SwiftData
import SQLite3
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

    func testPlaybackCheckpointReusesPreparedPayloadAndPreservesPendingEdits() throws {
        let (container, episode) = try library()
        let context = container.mainContext
        episode.transcriptJSON = Data(repeating: 120, count: 512_000)
        try Persistence.saveRequired(context, operation: "Large prepared fixture")
        let entity = "episode:\(episode.episodeID)"
        let prepared = try LibrarySyncStore.register(entity: entity, field: "prepared", in: context)
        let fullStart = Date.now
        for position in 1...10 {
            try Persistence.transaction(context, operation: "Full checkpoint baseline") {
                episode.playPosition = Double(position)
            }
        }
        let fullDuration = Date.now.timeIntervalSince(fullStart)
        let writer = PlaybackPositionPersistence(); writer.attach(modelContext: context)
        let start = Date.now
        for position in 11...20 {
            writer.checkpoint(episode: episode, position: Double(position), measuredDuration: 100, force: true)
        }
        let duration = Date.now.timeIntervalSince(start)
        print("10 playback saves with 512KB prepared transcript: full=\(fullDuration)s scoped=\(duration)s")
        XCTAssertLessThan(duration, fullDuration, "Playback must avoid rebuilding prepared wire payloads")
        XCTAssertEqual(try LibrarySyncStore.register(entity: entity, field: "prepared", in: context), prepared)
        let progress = try LibrarySyncStore.register(entity: entity, field: "progress", in: context)
        // Full projection must agree byte-for-byte with the scoped projection.
        try Persistence.saveRequired(context, operation: "Compare full projection", journalModels: [episode])
        XCTAssertEqual(try LibrarySyncStore.register(entity: entity, field: "progress", in: context), progress)
        episode.title = "Pending feed edit"
        episode.transcriptJSON = Data("new prepared result".utf8)
        writer.checkpoint(episode: episode, position: 30, measuredDuration: 100, force: true)
        XCTAssertEqual(episode.title, "Pending feed edit")
        let changed = try LibrarySyncStore.register(entity: entity, field: "prepared", in: context)
        XCTAssertNotEqual(changed, prepared, "Unrelated pending artifacts must be committed before using the playback hint")
        XCTAssertEqual(episode.playPosition, 30)
        XCTAssertTrue(writer.finish(episode: episode, measuredDuration: 100))
        let finished = try LibrarySyncStore.register(entity: entity, field: "progress", in: context)
        let queue = try LibrarySyncStore.register(entity: entity, field: "queueMembership", in: context)
        XCTAssertNil(queue?.selected?.value)
        try Persistence.saveRequired(context, operation: "Compare completion projection", journalModels: [episode])
        XCTAssertEqual(try LibrarySyncStore.register(entity: entity, field: "progress", in: context), finished)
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

    func testUnindexedJournalUpgradesOnDiskWithoutLosingRegisters() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Library.store")
        let bytes = Data("preserve existing causal register".utf8)
        do {
            let oldSchema = Schema([UnindexedSyncSchema.LibrarySyncField.self,
                                    UnindexedSyncSchema.LibrarySyncOutbox.self,
                                    UnindexedSyncSchema.LibrarySyncAlias.self,
                                    UnindexedSyncSchema.LibrarySyncReplica.self,
                                    UnindexedSyncSchema.LibrarySyncProjection.self,
                                    UnindexedSyncSchema.LibrarySyncLink.self,
                                    UnindexedSyncSchema.LibrarySyncLocalState.self])
            let old = try ModelContainer(for: oldSchema, configurations: ModelConfiguration(schema: oldSchema, url: url, cloudKitDatabase: .none))
            old.mainContext.insert(UnindexedSyncSchema.LibrarySyncField(key: "record", entityKey: "episode:fixture", field: "progress", registerJSON: bytes))
            old.mainContext.insert(UnindexedSyncSchema.LibrarySyncAlias(key: "alias", alias: "publisher", entityKey: "episode:fixture"))
            old.mainContext.insert(UnindexedSyncSchema.LibrarySyncLink(key: "episode:other", canonical: "episode:fixture"))
            try old.mainContext.save()
        }
        let schema = LibrarySchema.current
        let migrated = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        let field = try XCTUnwrap(migrated.mainContext.fetch(FetchDescriptor<LibrarySyncField>()).first)
        XCTAssertEqual(field.registerJSON, bytes)
        XCTAssertEqual(field.entityKey, "episode:fixture")
        XCTAssertEqual(try migrated.mainContext.fetchCount(FetchDescriptor<LibrarySyncAlias>()), 1)
        XCTAssertEqual(try LibrarySyncStore.canonical("episode:other", in: migrated.mainContext), "episode:fixture")
        // Verify the physical upgrade installed a usable index, not just that
        // the model macro declared one. SQLite's query plan is the evidence.
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(database, "EXPLAIN QUERY PLAN SELECT Z_PK FROM ZLIBRARYSYNCFIELD WHERE ZENTITYKEY = 'episode:fixture'", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        let detail = try XCTUnwrap(sqlite3_column_text(statement, 3))
        XCTAssertTrue(String(cString: detail).contains("INDEX"), "Per-episode journal queries must use the migrated index")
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

    func testLargeFeedSaveDoesNotRescanGrowingPendingSyncGraph() async throws {
        let schema = LibrarySchema.current
        let container = try ModelContainer(for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = container.mainContext; context.autosaveEnabled = false
        var feed = ParsedFeed(title: "Large feed")
        feed.items = (0..<1000).map { index in
            ParsedItem(guid: "large-\(index)", title: "Episode \(index)",
                       duration: 100, enclosureURL: "https://example.com/\(index).mp3")
        }
        let start = Date.now
        let podcast = try addPodcast(feed: "https://example.com/large", parsed: feed, context: context)
        let elapsed = Date.now.timeIntervalSince(start)
        print("Large feed first save: \(elapsed) seconds")
        XCTAssertLessThan(elapsed, 5, "Feed saves must stay well below the phone's 10-second watchdog allowance")
        XCTAssertEqual(podcast.episodes.count, 1000)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 1000)
        // Deferred wire records are regenerated from the durable library in
        // bounded batches, including when a save is followed by a relaunch.
        @MainActor final class Heartbeat {
            var finished = false
            var longestPause: TimeInterval = 0
        }
        let probe = Heartbeat()
        let heartbeat = Task { @MainActor in
            var last = Date.now
            while !probe.finished {
                try await Task.sleep(for: .milliseconds(10))
                let now = Date.now
                probe.longestPause = max(probe.longestPause, now.timeIntervalSince(last))
                last = now
            }
        }
        await Task.yield()
        try await LibrarySyncJournal.bootstrap(context)
        probe.finished = true
        try await heartbeat.value
        print("Longest main-actor pause during bootstrap: \(probe.longestPause) seconds")
        XCTAssertLessThan(probe.longestPause, 2, "Journal seeding must yield so scene transitions and input can run")
        let guid = "guid"
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.field == guid })), 1000)
        let revisions = try context.fetch(FetchDescriptor<LibrarySyncOutbox>()).map(\.revision).sorted()
        let refreshStart = Date.now
        _ = try addPodcast(feed: podcast.feedURL, parsed: feed, context: context)
        let refreshElapsed = Date.now.timeIntervalSince(refreshStart)
        print("Large feed unchanged refresh: \(refreshElapsed) seconds")
        XCTAssertLessThan(refreshElapsed, 5)
        XCTAssertEqual(try context.fetch(FetchDescriptor<LibrarySyncOutbox>()).map(\.revision).sorted(), revisions)
        let first = try XCTUnwrap(podcast.episodes.first)
        first.playPosition = 42
        try Persistence.saveRequired(context, operation: "Playback after large feed")
        let progress = try XCTUnwrap(LibrarySyncStore.register(entity: "episode:\(first.episodeID)", field: "progress", in: context)?.selected?.value)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: progress) as? [String: Any])
        XCTAssertEqual(decoded["playPosition"] as? Double, 42)
    }

    func testDeferredJournalSurvivesReopeningAndDoesNotResurrectDeletedEpisode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let schema = LibrarySchema.current
        let url = root.appendingPathComponent("Library.store")
        var deletedKey = ""
        do {
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
            let context = container.mainContext; context.autosaveEnabled = false
            var feed = ParsedFeed(title: "Deferred feed")
            feed.items = (0..<40).map { ParsedItem(guid: "deferred-\($0)", title: "Episode", enclosureURL: "https://example.com/\($0).mp3") }
            let podcast = try addPodcast(feed: "https://example.com/deferred", parsed: feed, context: context)
            let episode = try XCTUnwrap(podcast.episodes.first)
            deletedKey = "episode:\(episode.episodeID)"
            context.delete(episode)
            try Persistence.saveRequired(context, operation: "Delete before journal seed")
        }
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        reopened.mainContext.autosaveEnabled = false
        try await LibrarySyncJournal.bootstrap(reopened.mainContext)
        let guid = "guid"
        XCTAssertEqual(try reopened.mainContext.fetchCount(FetchDescriptor<Episode>()), 39)
        XCTAssertEqual(try reopened.mainContext.fetchCount(FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.field == guid })), 39)
        XCTAssertNil(try LibrarySyncStore.register(entity: deletedKey, field: "membership", in: reopened.mainContext)?.selected?.value)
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
        // Timed ad models only get the measured duration of this same recording.
        episode.duration = 999
        XCTAssertNil(episode.transcriptTimingDuration)
        episode.transcriptAssetDuration = 1234.5
        XCTAssertEqual(episode.transcriptTimingDuration, 1234.5)
        try EpisodeRepository(context: context).evictLocalAudio([episode])
        XCTAssertNil(episode.transcriptTimingDuration)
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
