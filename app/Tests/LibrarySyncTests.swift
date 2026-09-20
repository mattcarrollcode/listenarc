import Foundation
import SwiftData
import XCTest
import LibraryTransferCore
#if canImport(ListenArc)
@testable import ListenArc
#else
@testable import ListenArcTransferHarness
#endif

@MainActor final class LibrarySyncTests: XCTestCase {
    private var previousAuthor: String?
    override func setUp() async throws { previousAuthor = UserDefaults.standard.string(forKey: "librarySyncInstallationID") }
    override func tearDown() async throws { UserDefaults.standard.set(previousAuthor, forKey: "librarySyncInstallationID"); Persistence.requiredSaveOverride = nil }

    private func library(author: String, populated: Bool = true) throws -> ModelContainer {
        let schema = LibrarySchema.current
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = container.mainContext; context.autosaveEnabled = false
        UserDefaults.standard.set(author, forKey: "librarySyncInstallationID")
        if populated {
            let podcast = Podcast(feedURL: "https://example.com/feed?secret=keep", title: "Show")
            let episode = Episode(guid: "same-guid", title: "Episode", pubDate: Date(timeIntervalSince1970: 100), duration: 100, enclosureURL: "https://example.com/audio.mp3")
            context.insert(podcast); context.insert(episode); episode.podcast = podcast; episode.addedToQueueAt = Date(timeIntervalSince1970: 200)
        }
        try Persistence.saveRequired(context, operation: "Seed sync fixture")
        return container
    }
    private func records(_ context: ModelContext) throws -> [LibrarySyncRecord] {
        var result: [LibrarySyncRecord] = [], cursor = ""
        while true {
            let page = try LibrarySyncStore.records(in: context, after: cursor, limit: 128)
            if page.isEmpty { return result }; result += page; cursor = page.last!.key
        }
    }
    private func deliver(_ records: [LibrarySyncRecord], to context: ModelContext) throws {
        for offset in stride(from: 0, to: records.count, by: 128) {
            try LibrarySyncStore.receive(Array(records.dropFirst(offset).prefix(128)), in: context)
        }
        for _ in 0..<100 {
            if try LibrarySyncStore.materialize(in: context, requireAudio: false) == 0 { break }
        }
    }
    private func episode(_ context: ModelContext) throws -> Episode { try XCTUnwrap(context.fetch(FetchDescriptor<Episode>()).first) }

    func testThreeIndependentLibrariesConvergeWithoutDuplicatesOrEchoWrites() throws {
        let a = try library(author: "a"), b = try library(author: "b"), c = try library(author: "c")
        let contexts = [a.mainContext, b.mainContext, c.mainContext]
        for source in contexts { for destination in contexts where source !== destination { try deliver(records(source).reversed(), to: destination) } }
        for source in contexts { for destination in contexts where source !== destination { try deliver(records(source), to: destination) } }
        for context in contexts {
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 1)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 1)
        }
        let first = try records(contexts[0]).map { ($0.key, $0.register) }
        for context in contexts.dropFirst() {
            XCTAssertEqual(try records(context).map(\.key), first.map(\.0))
            XCTAssertEqual(try records(context).map(\.register), first.map(\.1))
        }
        let before = try records(contexts[0]).map(\.revision)
        try Persistence.saveRequired(contexts[0], operation: "Unrelated save")
        XCTAssertEqual(try records(contexts[0]).map(\.revision), before)
    }

    func testConcurrentQueueRemovalBeatsMoveAndExplicitReaddWorks() throws {
        let a = try library(author: "a"), b = try library(author: "b", populated: false)
        try deliver(records(a.mainContext), to: b.mainContext)
        let left = try episode(a.mainContext), right = try episode(b.mainContext)
        UserDefaults.standard.set("a", forKey: "librarySyncInstallationID")
        try Persistence.transaction(a.mainContext, operation: "Remove") { left.addedToQueueAt = nil }
        UserDefaults.standard.set("b", forKey: "librarySyncInstallationID")
        try Persistence.transaction(b.mainContext, operation: "Move") { right.addedToQueueAt = Date(timeIntervalSince1970: 10) }
        let removal = try records(a.mainContext), move = try records(b.mainContext)
        try deliver(move, to: a.mainContext); try deliver(removal, to: b.mainContext)
        XCTAssertNil(left.addedToQueueAt); XCTAssertNil(right.addedToQueueAt)
        try Persistence.transaction(b.mainContext, operation: "Explicit re-add") { right.addedToQueueAt = .now }
        try deliver(records(b.mainContext), to: a.mainContext)
        XCTAssertNotNil(left.addedToQueueAt)
        try deliver(removal, to: a.mainContext)
        XCTAssertNotNil(left.addedToQueueAt, "A delayed pre-readd snapshot cannot remove the new membership")
    }

    func testRemoteDeleteAndOldSnapshotCannotResurrectTheLibrary() throws {
        let a = try library(author: "a"), b = try library(author: "b", populated: false)
        let old = try records(a.mainContext)
        try deliver(old, to: b.mainContext)
        UserDefaults.standard.set("a", forKey: "librarySyncInstallationID")
        let podcast = try XCTUnwrap(a.mainContext.fetch(FetchDescriptor<Podcast>()).first)
        try Persistence.transaction(a.mainContext, operation: "Delete") { a.mainContext.delete(podcast) }
        try deliver(records(a.mainContext), to: b.mainContext)
        try deliver(old, to: b.mainContext)
        XCTAssertEqual(try b.mainContext.fetchCount(FetchDescriptor<Podcast>()), 0)
        XCTAssertEqual(try b.mainContext.fetchCount(FetchDescriptor<Episode>()), 0)
    }

    func testFailedReceiveLeavesNoAcknowledgableStateOrLaterSaveLeak() throws {
        let a = try library(author: "a"), b = try library(author: "b", populated: false)
        let incoming = try records(a.mainContext)
        let before = try records(b.mainContext)
        Persistence.requiredSaveOverride = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertThrowsError(try LibrarySyncStore.receive(incoming, in: b.mainContext))
        Persistence.requiredSaveOverride = nil
        try Persistence.saveRequired(b.mainContext, operation: "Unrelated save")
        XCTAssertEqual(try records(b.mainContext), before)
        XCTAssertEqual(try b.mainContext.fetchCount(FetchDescriptor<Episode>()), 0)
        try deliver(incoming, to: b.mainContext)
        XCTAssertEqual(try b.mainContext.fetchCount(FetchDescriptor<Episode>()), 1)
    }

    func testPendingRemoteArtifactsAreNotOverwrittenByLocalPlaybackCheckpoint() throws {
        let a = try library(author: "a"), b = try library(author: "b", populated: false)
        try deliver(records(a.mainContext), to: b.mainContext)
        let left = try episode(a.mainContext), right = try episode(b.mainContext)
        UserDefaults.standard.set("b", forKey: "librarySyncInstallationID")
        try Persistence.transaction(b.mainContext, operation: "Keep different local download") {
            right.localFileName = "different.mp3"
            right.audioSHA256 = String(repeating: "b", count: 64)
        }
        try deliver(records(b.mainContext), to: a.mainContext)
        UserDefaults.standard.set("a", forKey: "librarySyncInstallationID")
        try Persistence.transaction(a.mainContext, operation: "Prepare") {
            left.audioSHA256 = String(repeating: "a", count: 64)
            left.transcriptJSON = Data("complete transcript".utf8)
            left.transcriptCheckpointAsset = "sha256:" + String(repeating: "a", count: 64)
        }
        try LibrarySyncStore.receive(records(a.mainContext), in: b.mainContext)
        _ = try LibrarySyncStore.materialize(in: b.mainContext, requireAudio: true)
        XCTAssertNil(right.transcriptJSON)
        UserDefaults.standard.set("b", forKey: "librarySyncInstallationID")
        try Persistence.transaction(b.mainContext, operation: "Playback") { right.playPosition = 15 }
        let prepared = try XCTUnwrap(records(b.mainContext).first { $0.field == "prepared" })
        XCTAssertEqual(prepared.register, try records(a.mainContext).first { $0.field == "prepared" }?.register)
        try deliver(records(b.mainContext), to: a.mainContext)
        XCTAssertEqual(left.transcriptJSON, Data("complete transcript".utf8))
    }

    func testActiveEpisodeDefersIncomingApplication() throws {
        let a = try library(author: "a"), b = try library(author: "b", populated: false)
        try deliver(records(a.mainContext), to: b.mainContext)
        let left = try episode(a.mainContext), right = try episode(b.mainContext)
        UserDefaults.standard.set("a", forKey: "librarySyncInstallationID")
        try Persistence.transaction(a.mainContext, operation: "Rename") { left.title = "Remote" }
        try LibrarySyncStore.receive(records(a.mainContext), in: b.mainContext)
        _ = try LibrarySyncStore.materialize(in: b.mainContext, requireAudio: false, protecting: [right.episodeID])
        XCTAssertEqual(right.title, "Episode")
        XCTAssertFalse(try LibrarySyncStore.pending(in: b.mainContext).isEmpty)
        _ = try LibrarySyncStore.materialize(in: b.mainContext, requireAudio: false)
        XCTAssertEqual(right.title, "Remote")
    }

    func testPlaybackOnAProtectedDeletedEpisodeDoesNotResurrectMembership() throws {
        let a = try library(author: "a"), b = try library(author: "b", populated: false)
        try deliver(records(a.mainContext), to: b.mainContext)
        let right = try episode(b.mainContext)
        UserDefaults.standard.set("a", forKey: "librarySyncInstallationID")
        let show = try XCTUnwrap(a.mainContext.fetch(FetchDescriptor<Podcast>()).first)
        try Persistence.transaction(a.mainContext, operation: "Delete playing show elsewhere") { a.mainContext.delete(show) }
        try LibrarySyncStore.receive(records(a.mainContext), in: b.mainContext)
        _ = try LibrarySyncStore.materialize(in: b.mainContext, requireAudio: false, protecting: [right.episodeID])
        UserDefaults.standard.set("b", forKey: "librarySyncInstallationID")
        try Persistence.transaction(b.mainContext, operation: "Checkpoint protected playback") { right.playPosition = 29 }
        let membership = try LibrarySyncStore.register(entity: "podcast:\(right.podcast!.podcastID)", field: "membership", in: b.mainContext)
        XCTAssertNil(membership?.selected?.value)
        try deliver(records(b.mainContext), to: a.mainContext)
        XCTAssertEqual(try a.mainContext.fetchCount(FetchDescriptor<Podcast>()), 0)
        _ = try LibrarySyncStore.materialize(in: b.mainContext, requireAudio: false)
        XCTAssertEqual(try b.mainContext.fetchCount(FetchDescriptor<Episode>()), 0)
        XCTAssertTrue(try LibrarySyncStore.pending(in: b.mainContext).isEmpty)
    }

    func testPagedInventoryVisitsEveryRecordOnceInLexicalOrder() throws {
        let library = try library(author: "paging")
        let context = library.mainContext
        try Persistence.transaction(context, operation: "Create paging fixtures") {
            for index in 0..<24 {
                context.insert(Podcast(feedURL: "https://example.com/\(index)", title: "Show \(index)"))
            }
        }
        var seen: [String] = [], cursor = ""
        while true {
            let page = try LibrarySyncStore.records(in: context, after: cursor, limit: 7)
            if page.isEmpty { break }
            XCTAssertEqual(page.map(\.key), page.map(\.key).sorted())
            XCTAssertTrue(page.allSatisfy { $0.key > cursor })
            seen += page.map(\.key); cursor = page.last!.key
        }
        XCTAssertEqual(Set(seen).count, seen.count)
        XCTAssertEqual(seen.count, try context.fetchCount(FetchDescriptor<LibrarySyncField>()))
    }

    func testJournalV2MigratesToV3WithoutLosingUnsentChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Library.store")
        do {
            let record = LibrarySyncOutbox(key: "unsent", revision: "keep-me")
            let schema = LibrarySchemaV2.schema
            let old = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
            old.mainContext.insert(record); try old.mainContext.save()
        }
        let schema = LibrarySchema.current
        let migrated = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        XCTAssertEqual(try migrated.mainContext.fetch(FetchDescriptor<LibrarySyncOutbox>()).first?.revision, "keep-me")
        try LibrarySyncStore.transaction(migrated.mainContext, operation: "Create v3 checkpoint") {
            try LibrarySyncStore.setLocalData(Data([1]), key: "checkpoint", in: migrated.mainContext)
        }
        XCTAssertEqual(try LibrarySyncStore.localData("checkpoint", in: migrated.mainContext), Data([1]))
    }

    func testPayloadRevisionMismatchIsRejectedBeforeCommit() async throws {
        let a = try library(author: "a"), b = try library(author: "b", populated: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = LibrarySyncSession(context: b.mainContext, files: .init(root: root))
        let record = try XCTUnwrap(records(a.mainContext).first { $0.entity.hasPrefix("episode:") })
        let payload = try await session.files.payload(TransferFiles.encoder().encode(record))
        let before = try records(b.mainContext)
        do { _ = try await session.receive(payload, key: record.key, revision: String(repeating: "f", count: 64)); XCTFail("Corrupt receipt must fail") }
        catch { }
        XCTAssertEqual(try records(b.mainContext), before)
    }

    func testNewlyFetchedUnplayedEpisodeCannotResetAnotherDevicesProgress() throws {
        let a = try library(author: "a")
        let left = try episode(a.mainContext)
        UserDefaults.standard.set("a", forKey: "librarySyncInstallationID")
        try Persistence.transaction(a.mainContext, operation: "Listen") {
            left.audioSHA256 = String(repeating: "a", count: 64); left.playPosition = 47
        }
        let b = try library(author: "b") // Fetched later, but never listened to.
        let right = try episode(b.mainContext)
        try Persistence.transaction(b.mainContext, operation: "Hash untouched download") {
            right.audioSHA256 = String(repeating: "a", count: 64)
        }
        let older = try records(a.mainContext), newer = try records(b.mainContext)
        try deliver(newer, to: a.mainContext); try deliver(older, to: b.mainContext)
        XCTAssertEqual(left.playPosition, 47); XCTAssertEqual(right.playPosition, 47)
        UserDefaults.standard.set("b", forKey: "librarySyncInstallationID")
        try Persistence.transaction(b.mainContext, operation: "Intentionally rewind to zero") { right.playPosition = 0 }
        try deliver(records(b.mainContext), to: a.mainContext)
        XCTAssertEqual(left.playPosition, 0, "An explicit rewind must still beat the older position")
    }

    func testFreshDefaultPreferencesDoNotOverrideAnExistingChoice() throws {
        let defaults = UserDefaults.standard, old = UserDefaults.standard.object(forKey: "defaultRate")
        defer { defaults.set(old, forKey: "defaultRate") }
        defaults.removeObject(forKey: "defaultRate")
        let a = try library(author: "a")
        defaults.set(1.5, forKey: "defaultRate")
        try Persistence.saveRequired(a.mainContext, operation: "Choose playback speed")
        defaults.removeObject(forKey: "defaultRate")
        let b = try library(author: "b", populated: false)
        try deliver(records(b.mainContext), to: a.mainContext)
        let chosen: Double? = try LibrarySyncStore.decode("defaultRate", from: LibrarySyncStore.values("preferences", in: a.mainContext))
        XCTAssertEqual(chosen, 1.5)
    }
}
