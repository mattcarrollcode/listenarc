import Foundation
import Testing
@testable import LibraryTransferCore

struct ArchiveTests {
    func fixture(at directory: URL) throws -> (LibraryManifest, [String: URL], Data) {
        var podcast = PortablePodcast(feedURL: "https://example.com/feed?secret=keep", isFollowed: true,
                                      title: "Show", author: "Author", summary: "Summary", addedAt: .now)
        podcast.stableID = UUID().uuidString
        var episode = PortableEpisode(guid: "publisher-guid", title: "Episode", subtitle: "", pubDate: .now,
                                      duration: 300, enclosureURL: "https://example.com/dynamic.mp3",
                                      playPosition: 42, isPlayed: false, processingRaw: 5)
        episode.internalID = UUID().uuidString; episode.podcastID = podcast.stableID
        episode.localFileName = "original.mp3"; episode.transcriptJSON = Data("[{\"text\":\"hello\"}]".utf8)
        episode.analysisAssetIdentity = "file:original.mp3:https://example.com/dynamic.mp3"
        var ad = PortableAdSegment(start: 10, end: 20, evidence: ["sponsor"], sourceRaw: 2, overrideRaw: 1)
        ad.transferID = UUID().uuidString; episode.adSegments = [ad]
        var annotation = PortableAnnotation(start: 10, end: 20, kind: "not_an_ad", category: "unknown", sourceKind: "quickMark", needsReview: false, createdAt: .now)
        annotation.transferID = UUID().uuidString; episode.annotations = [annotation]
        var preferences = PortablePreferences(); preferences.booleans["skipAds"] = false
        preferences.skippedSecondsByDay["2026-09-19"] = 123
        let manifest = LibraryManifest(libraryID: UUID(), podcasts: [podcast], episodes: [episode], preferences: preferences)
        let bytes = Data(repeating: 0x31, count: TransferFiles.chunkSize + 123)
        let audio = directory.appendingPathComponent("source.mp3")
        try bytes.write(to: audio)
        return (manifest, [episode.internalID!: audio], bytes)
    }
    func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    @Test func encryptedRoundTripPreservesEverythingAndRebindsProvenance() throws {
        let root = try workspace(); defer { try? FileManager.default.removeItem(at: root) }
        let (snapshot, sources, bytes) = try fixture(at: root)
        let chunks = root.appendingPathComponent("chunks")
        let manifest = try LibraryArchive.prepare(snapshot, sources: sources, chunksAt: chunks)
        #expect(manifest.audio[0].chunks.count == 2)
        #expect(manifest.episodes[0].analysisAssetIdentity == "sha256:" + TransferFiles.digest(bytes))
        let archive = root.appendingPathComponent("backup.listenarcbackup")
        let key = LibraryArchive.recoveryKey()
        try LibraryArchive.write(manifest, chunksAt: chunks, to: archive, recoveryKey: key)
        let encrypted = try Data(contentsOf: archive)
        #expect(encrypted.range(of: Data("secret=keep".utf8)) == nil)
        let decoded = try LibraryArchive.read(from: archive, recoveryKey: key, stagingRoot: root.appendingPathComponent("import"))
        #expect(decoded.manifest == manifest)
        let restored = root.appendingPathComponent("restored.mp3")
        try LibraryArchive.assemble(decoded.manifest.audio[0], chunksAt: decoded.chunksDirectory, to: restored)
        #expect(try Data(contentsOf: restored) == bytes)
        // Reusing the staging directory is idempotent, and revalidates the stream.
        #expect(try LibraryArchive.read(from: archive, recoveryKey: key, stagingRoot: root.appendingPathComponent("import")).manifest == manifest)
        #expect(throws: (any Error).self) {
            try LibraryArchive.read(from: archive, recoveryKey: LibraryArchive.recoveryKey(), stagingRoot: root.appendingPathComponent("wrong"))
        }
        var truncated = encrypted; truncated.removeLast(80)
        let broken = root.appendingPathComponent("broken"); try truncated.write(to: broken)
        #expect(throws: (any Error).self) {
            try LibraryArchive.read(from: broken, recoveryKey: key, stagingRoot: root.appendingPathComponent("broken-import"))
        }
    }
    @Test func rejectsMissingAudioFutureVersionsAndDuplicateIdentities() throws {
        let root = try workspace(); defer { try? FileManager.default.removeItem(at: root) }
        let (snapshot, _, _) = try fixture(at: root)
        #expect(throws: TransferError.missingAudio) { try LibraryArchive.prepare(snapshot, sources: [:], chunksAt: root) }
        var future = snapshot; future.version = 2
        #expect(throws: TransferError.unsupportedVersion(2)) { try future.validate() }
        var duplicates = snapshot; duplicates.episodes.append(snapshot.episodes[0])
        #expect(throws: (any Error).self) { try duplicates.validate() }
        var preferences = PortablePreferences(); preferences.strings["playbackHandoffDeviceID"] = "cloned"
        #expect(throws: (any Error).self) { try preferences.validate() }
    }
    @Test func rejectsMutatedChunksAndUnsafeExtensions() throws {
        let root = try workspace(); defer { try? FileManager.default.removeItem(at: root) }
        let (snapshot, sources, _) = try fixture(at: root)
        let chunks = root.appendingPathComponent("chunks")
        var manifest = try LibraryArchive.prepare(snapshot, sources: sources, chunksAt: chunks)
        manifest.audio[0].fileExtension = "../../escape"
        #expect(throws: (any Error).self) { try manifest.validate() }
        manifest.audio[0].fileExtension = "mp3"
        try Data("corrupt".utf8).write(to: chunks.appendingPathComponent(manifest.audio[0].chunks[0].sha256))
        let destination = root.appendingPathComponent("backup")
        #expect(throws: (any Error).self) { try LibraryArchive.write(manifest, chunksAt: chunks, to: destination, recoveryKey: LibraryArchive.recoveryKey()) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }
}
