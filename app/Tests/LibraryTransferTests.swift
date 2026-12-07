import Foundation
import SwiftData
import XCTest
import LibraryTransferCore
#if canImport(ListenArc)
@testable import ListenArc
#else
@testable import ListenArcTransferHarness
#endif

@MainActor final class LibraryTransferTests: XCTestCase {
    func testKnownDifferentAudioCannotReuseOldAdTiming() throws {
        let episode = Episode(guid: "dynamic", title: "Dynamic", pubDate: .now, duration: 100,
                              enclosureURL: "https://example.com/same-url.mp3")
        episode.localFileName = "new.mp3"
        episode.audioSHA256 = String(repeating: "a", count: 64)
        episode.analysisAssetIdentity = "sha256:" + String(repeating: "b", count: 64)
        episode.adSegments = [AdSegment(start: 10, end: 20)]
        XCTAssertEqual(episode.activeAdCount, 0)
        XCTAssertTrue(episode.activeAdSegments.isEmpty)
        episode.analysisAssetIdentity = episode.currentAssetIdentity
        XCTAssertEqual(episode.activeAdCount, 1)
    }
    func testEveryStoredAttributeHasAnExplicitPortableMapping() throws {
        let schema = Schema([Podcast.self, Episode.self, AdSegment.self, Chapter.self, Annotation.self])
        let manifest = fixture()
        let values: [(String, Any)] = [("Podcast", manifest.podcasts[0]), ("Episode", manifest.episodes[0]),
            ("AdSegment", manifest.episodes[0].adSegments[0]), ("Chapter", manifest.episodes[0].chapters[0]),
            ("Annotation", manifest.episodes[0].annotations[0])]
        for (name, portable) in values {
            let entity = try XCTUnwrap(schema.entities.first { $0.name == name })
            let attributes = Set(entity.properties.compactMap { ($0 as? Schema.Attribute)?.name })
            let mapped = Set(Mirror(reflecting: portable).children.compactMap(\.label))
            XCTAssertTrue(attributes.isSubset(of: mapped), "Unclassified durable fields on \(name): \(attributes.subtracting(mapped))")
        }
    }

    func testShippedOnDiskLibraryMigratesWithoutLosingArtifacts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.store")
        do {
            let schema = Schema([PreTransferLibrarySchema.Podcast.self, PreTransferLibrarySchema.Episode.self,
                PreTransferLibrarySchema.AdSegment.self, PreTransferLibrarySchema.Chapter.self, PreTransferLibrarySchema.Annotation.self])
            let old = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
            let podcast = PreTransferLibrarySchema.Podcast(); podcast.feedURL = "https://example.com/feed"
            podcast.stableID = "existing-show"
            let episode = PreTransferLibrarySchema.Episode(); episode.internalID = "existing-episode"
            episode.guid = "rss-guid"; episode.podcast = podcast; episode.localFileName = "old.mp3"
            episode.transcriptJSON = Data("preserve bytes".utf8); episode.playPosition = 70; episode.processingRaw = 5
            episode.analysisAssetIdentity = "file:old.mp3:https://example.com/audio"
            let annotation = PreTransferLibrarySchema.Annotation(); annotation.kind = "missed_ad"
            annotation.start = 10; annotation.end = 20; annotation.episode = episode
            old.mainContext.insert(podcast); old.mainContext.insert(episode); old.mainContext.insert(annotation)
            try old.mainContext.save()
        }
        let migrated = try container(at: url)
        let episode = try XCTUnwrap(migrated.mainContext.fetch(FetchDescriptor<Episode>()).first)
        XCTAssertEqual(episode.episodeID, "existing-episode")
        XCTAssertEqual(episode.podcast?.podcastID, "existing-show")
        XCTAssertEqual(episode.localFileName, "old.mp3")
        XCTAssertEqual(episode.transcriptJSON, Data("preserve bytes".utf8))
        XCTAssertEqual(episode.playPosition, 70)
        XCTAssertEqual(episode.annotations.count, 1)
        XCTAssertNil(episode.audioSHA256)
        XCTAssertNil(episode.annotations.first?.transferID)
        // Structure-model fields arrive empty: no record, and the app's skip choices.
        XCTAssertNil(episode.structureJSON)
        XCTAssertNil(episode.skipTypesRaw)
        XCTAssertEqual(episode.skipTypes, .app)
    }
    private func container(at url: URL? = nil) throws -> ModelContainer {
        let schema = LibrarySchema.current
        let configuration = url.map { ModelConfiguration(schema: schema, url: $0, cloudKitDatabase: .none) }
            ?? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: configuration)
    }
    private func fixture() -> LibraryManifest {
        var podcast = PortablePodcast(feedURL: "https://example.com/feed", isFollowed: true, title: "Show", author: "Author", summary: "Summary", addedAt: .now)
        podcast.stableID = "source-show"; podcast.playbackRate = 1.2
        var episode = PortableEpisode(guid: "rss-guid", title: "Episode", subtitle: "Subtitle", pubDate: .now,
                                      duration: 300, enclosureURL: "https://example.com/episode.mp3", playPosition: 40, isPlayed: false, processingRaw: 3)
        episode.internalID = "source-episode"; episode.podcastID = podcast.stableID
        episode.addedToQueueAt = .now; episode.preparationRequestedAt = .now
        episode.transcriptJSON = Data("[{\"start\":0,\"end\":10,\"text\":\"hello\"}]".utf8)
        episode.transcriptCompleteThrough = 10; episode.transcriptTimebaseVersion = 2
        episode.chapterLedgerJSON = Data("{\"checkpoint\":true}".utf8)
        episode.chapterOutcome = "unavailable"; episode.chapterRetryAfter = .distantFuture
        episode.preparationGeneration = "do-not-copy-worker"
        episode.analysisPolicyVersion = "policy-1"; episode.analysisReleaseIdentity = "release-1"
        var ad = PortableAdSegment(start: 3, end: 6, evidence: ["sponsor"], sourceRaw: 2, overrideRaw: 1)
        ad.transferID = "ad-1"; episode.adSegments = [ad]
        var chapter = PortableChapter(start: 0, title: "Introduction"); chapter.transferID = "chapter-1"; chapter.sourceRaw = 1
        episode.chapters = [chapter]
        var annotation = PortableAnnotation(start: 3, end: 6, kind: "not_an_ad", category: "host_read", sourceKind: "quickMark", needsReview: true, createdAt: .now)
        annotation.transferID = "annotation-1"; annotation.previousEnd = 8
        annotation.capturedTranscriptRevision = "transcript-1"; episode.annotations = [annotation]
        var preferences = PortablePreferences(); preferences.booleans["skipAds"] = false
        preferences.watchDeclinedEpisodeIDs = ["source-episode"]
        preferences.skippedSecondsByDay["2026-09-20"] = 80
        return LibraryManifest(libraryID: UUID(), podcasts: [podcast], episodes: [episode], preferences: preferences)
    }

    func testAllDurableFieldsMapAndImportedWorkersAreNotRunning() throws {
        let store = try container(); let context = store.mainContext
        let manifest = fixture()
        let result = try LibraryTransferStore.apply(manifest, audioFiles: [:], context: context, policy: .keepExisting, restorePreferences: false)
        XCTAssertEqual(result.episodesAdded, 1)
        let episode = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>()).first)
        XCTAssertEqual(episode.processing, .paused)
        XCTAssertNotEqual(episode.preparationGeneration, "do-not-copy-worker")
        XCTAssertEqual(episode.transcriptJSON, manifest.episodes[0].transcriptJSON)
        XCTAssertEqual(episode.chapterLedgerJSON, manifest.episodes[0].chapterLedgerJSON)
        XCTAssertNil(episode.chapterRetryAfter)
        XCTAssertEqual(episode.adSegments.count, 1)
        XCTAssertEqual(episode.adSegments.first?.override, .notAnAd)
        XCTAssertEqual(episode.chapters.first?.source, .publisher)
        XCTAssertEqual(episode.annotations.first?.category, "host_read")
        XCTAssertEqual(episode.annotations.first?.previousEnd, 8)
        XCTAssertEqual(episode.podcast?.stableID, "source-show")
        XCTAssertTrue(try LibraryTransferStore.apply(manifest, audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false).alreadyImported)
    }

    func testMergeMatchesFeedAndGUIDWithoutReplacingLocalIDsOrLosingAnnotations() throws {
        let store = try container(); let context = store.mainContext
        let podcast = Podcast(feedURL: "https://example.com/feed", title: "Local")
        let episode = Episode(guid: "rss-guid", title: "Local episode", pubDate: .now, duration: 300, enclosureURL: "https://example.com/audio")
        context.insert(podcast); context.insert(episode); episode.podcast = podcast
        episode.ensureIdentity(); episode.playPosition = 100
        let localID = episode.episodeID; let podcastID = podcast.podcastID
        let annotation = Annotation(start: 20, end: 25, kind: "missed_ad"); annotation.transferID = "local-note"
        annotation.episode = episode; context.insert(annotation)
        try context.save()
        var manifest = fixture()
        XCTAssertEqual(try LibraryTransferStore.conflictCount(manifest, context: context), 1)
        let kept = try LibraryTransferStore.apply(manifest, audioFiles: [:], context: context, policy: .keepExisting, restorePreferences: false)
        XCTAssertEqual(kept.episodesKept, 1); XCTAssertEqual(episode.playPosition, 100)
        manifest.snapshotID = UUID()
        _ = try LibraryTransferStore.apply(manifest, audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 1)
        XCTAssertEqual(episode.episodeID, localID); XCTAssertEqual(podcast.podcastID, podcastID)
        XCTAssertEqual(episode.playPosition, 40) // deliberate rewind, not max progress
        XCTAssertEqual(episode.annotations.count, 2)
    }

    func testSameGUIDInDifferentFeedsRemainsDistinct() throws {
        let store = try container(); let context = store.mainContext
        var first = fixture(); var second = fixture()
        first.podcasts[0].feedURL = "https://example.com/a"
        second.podcasts[0].stableID = "other-show"; second.podcasts[0].feedURL = "https://example.com/b"
        second.episodes[0].internalID = "other-episode"; second.episodes[0].podcastID = "other-show"
        _ = try LibraryTransferStore.apply(first, audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false)
        _ = try LibraryTransferStore.apply(second, audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 2)
    }

    func testConflictingPodcastAliasesCannotOverwriteAnotherShow() throws {
        for policy: LibraryTransferStore.ConflictPolicy in [.keepExisting, .useBackup] {
            let store = try container(); let context = store.mainContext
            let byFeed = Podcast(feedURL: "https://example.com/feed", title: "Feed owner")
            let byID = Podcast(feedURL: "https://example.com/other", title: "ID owner")
            byID.stableID = "source-show"
            context.insert(byFeed); context.insert(byID); try context.save()
            XCTAssertThrowsError(try LibraryTransferStore.conflictCount(fixture(), context: context))
            XCTAssertThrowsError(try LibraryTransferStore.apply(fixture(), audioFiles: [:], context: context, policy: policy, restorePreferences: false))
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 2)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 0)
            XCTAssertEqual(byFeed.title, "Feed owner")
            XCTAssertEqual(byID.title, "ID owner")
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<LibraryTransferReceipt>()), 0)
        }
    }

    func testConflictingEpisodeAliasesCannotOverwriteAnotherEpisode() throws {
        for policy: LibraryTransferStore.ConflictPolicy in [.keepExisting, .useBackup] {
            let store = try container(); let context = store.mainContext
            let podcast = Podcast(feedURL: "https://example.com/feed", title: "Local")
            context.insert(podcast)
            let byGUID = Episode(guid: "rss-guid", title: "GUID owner", pubDate: .now, duration: 30, enclosureURL: "https://example.com/a.mp3")
            let byID = Episode(guid: "other-guid", title: "ID owner", pubDate: .now, duration: 30, enclosureURL: "https://example.com/b.mp3")
            for episode in [byGUID, byID] {
                context.insert(episode); episode.podcast = podcast; episode.ensureIdentity()
            }
            byID.internalID = "source-episode"
            try context.save()
            XCTAssertThrowsError(try LibraryTransferStore.conflictCount(fixture(), context: context))
            XCTAssertThrowsError(try LibraryTransferStore.apply(fixture(), audioFiles: [:], context: context, policy: policy, restorePreferences: false))
            XCTAssertEqual(byGUID.title, "GUID owner")
            XCTAssertEqual(byID.title, "ID owner")
            XCTAssertEqual(byID.guid, "other-guid")
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 2)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<LibraryTransferReceipt>()), 0)
        }
    }

    func testChangingPublisherGUIDDoesNotOverwriteTheSameEpisodeTwice() throws {
        let store = try container(); let context = store.mainContext
        let podcast = Podcast(feedURL: "https://example.com/feed", title: "Local")
        context.insert(podcast)
        let episode = Episode(guid: "old-guid", title: "Original", pubDate: .now, duration: 30, enclosureURL: "https://example.com/audio")
        context.insert(episode); episode.podcast = podcast; episode.ensureIdentity()
        episode.internalID = "source-episode"; try context.save()
        var manifest = fixture()
        var another = manifest.episodes[0]
        another.internalID = "new-episode"; another.guid = "old-guid"; another.title = "Another episode"
        another.adSegments = []; another.chapters = []; another.annotations = []
        manifest.episodes.append(another)
        _ = try LibraryTransferStore.apply(manifest, audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false)
        let result = try context.fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first { $0.episodeID == "source-episode" }?.guid, "rss-guid")
        XCTAssertEqual(result.first { $0.episodeID == "new-episode" }?.guid, "old-guid")
    }

    func testDuplicateLocalIdentitiesReportAnErrorInsteadOfTrapping() throws {
        let store = try container(); let context = store.mainContext
        for index in 0..<2 {
            let podcast = Podcast(feedURL: "https://example.com/\(index)", title: "Show")
            podcast.stableID = "duplicate"
            context.insert(podcast)
        }
        try context.save()
        XCTAssertThrowsError(try LibraryTransferStore.conflictCount(fixture(), context: context))
        XCTAssertThrowsError(try LibraryTransferStore.apply(fixture(), audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 2)
    }

    func testReplacingExistingArtifactsDoesNotLeaveDuplicateChildren() throws {
        let store = try container(); let context = store.mainContext
        var manifest = fixture()
        _ = try LibraryTransferStore.apply(manifest, audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false)
        manifest.snapshotID = UUID()
        manifest.episodes[0].adSegments[0].end = 9
        manifest.episodes[0].chapters[0].title = "Updated chapter"
        _ = try LibraryTransferStore.apply(manifest, audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false)
        let episode = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>()).first)
        XCTAssertEqual(episode.adSegments.count, 1)
        XCTAssertEqual(episode.adSegments.first?.end, 9)
        XCTAssertEqual(episode.chapters.first?.title, "Updated chapter")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<AdSegment>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Chapter>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Annotation>()), 1)
    }

    func testReusedSnapshotIdentityCannotHideDifferentContents() throws {
        let store = try container(); let context = store.mainContext
        var manifest = fixture()
        _ = try LibraryTransferStore.apply(manifest, audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false)
        manifest.episodes[0].title = "Changed under the same snapshot ID"
        XCTAssertThrowsError(try LibraryTransferStore.apply(manifest, audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false))
        XCTAssertEqual(try context.fetch(FetchDescriptor<Episode>()).first?.title, "Episode")
    }

    func testDeviceSpecificDetectionFailureCanRetryAfterImport() throws {
        let store = try container(); let context = store.mainContext
        var manifest = fixture()
        manifest.episodes[0].analysisDegradation = "inference_failed"
        manifest.episodes[0].analysisRetryAfter = .distantFuture
        manifest.episodes[0].analysisRetryCount = 3
        _ = try LibraryTransferStore.apply(manifest, audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false)
        let episode = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>()).first)
        XCTAssertNil(episode.analysisRetryCount)
        XCTAssertLessThanOrEqual(try XCTUnwrap(episode.analysisRetryAfter), Date.now)
    }

    func testFinalCommitFailureRollsBackGraphAndReceipt() throws {
        let store = try container(); let context = store.mainContext
        let podcast = Podcast(feedURL: "https://example.com/keep", title: "Keep me"); context.insert(podcast); try context.save()
        var writes = 0
        Persistence.requiredSaveOverride = { context in
            writes += 1
            if writes == 2 { throw CocoaError(.fileWriteOutOfSpace) }
            try context.save()
        }
        defer { Persistence.requiredSaveOverride = nil }
        XCTAssertThrowsError(try LibraryTransferStore.apply(fixture(), audioFiles: [:], context: context, policy: .useBackup, restorePreferences: false))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LibraryTransferReceipt>()), 0)
    }

    func testPreferencesAreAllowlistedAndReplayIsIdempotent() throws {
        let store = try container(); let context = store.mainContext
        let suite = "transfer-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("local-device", forKey: "playbackHandoffDeviceID")
        let value = fixture().preferences
        context.insert(LibraryTransferReceipt(snapshotID: UUID().uuidString, preferencesJSON: try JSONEncoder().encode(value)))
        try context.save()
        try LibraryTransferStore.replayPreferences(context: context, defaults: defaults)
        try LibraryTransferStore.replayPreferences(context: context, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "playbackHandoffDeviceID"), "local-device")
        XCTAssertEqual(defaults.dictionary(forKey: PlaybackStats.key)?["2026-09-20"] as? Double, 80)
        XCTAssertFalse(defaults.bool(forKey: "skipAds"))
    }
}
