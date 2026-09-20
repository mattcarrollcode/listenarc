// WatchLibrary belongs to the Watch app, not the hosted iPhone test target.
// The native harness compiles its actual source with audio/transport shims.
#if canImport(ListenArcSharedHarness)
import XCTest
@testable import ListenArcSharedHarness

@MainActor
final class WatchLibraryStorageTests: XCTestCase {
    private func fixture(_ run: (WatchLibrary, URL, WatchEpisode) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let episode = WatchEpisode(id: UUID().uuidString, title: "Original", show: "Show", duration: 120,
            published: .now, ads: [.init(start: 10, end: 20)], chapters: [],
            position: 30, played: false, managed: true, fileName: "episode.mp3", assetIdentity: "original")
        let library = WatchLibrary(directory: directory)
        library.add(episode, from: try staged("original audio", in: directory))
        XCTAssertEqual(library.episodes.count, 1)
        try run(library, directory, episode)
    }

    private func staged(_ text: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(UUID().uuidString + ".staged")
        try Data(text.utf8).write(to: url)
        return url
    }

    private func obstructIndex(in directory: URL) throws -> URL {
        let index = directory.appendingPathComponent("Library.json")
        try FileManager.default.moveItem(at: index, to: directory.appendingPathComponent("previous-index.json"))
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        return index
    }

    func testFailedReplacementPreservesOldAudioMetadataAndAcknowledgment() throws {
        try fixture { library, directory, original in
            let saved = try XCTUnwrap(library.episodes.first)
            let oldFile = library.fileURL(for: saved)
            let index = try obstructIndex(in: directory)
            let publications = WatchSession.shared.publications
            var replacement = original
            replacement.title = "Replacement"; replacement.assetIdentity = "replacement"
            replacement.ads = [.init(start: 50, end: 60)]
            library.add(replacement, from: try staged("replacement audio", in: directory))
            XCTAssertEqual(library.episodes, [saved])
            XCTAssertEqual(try Data(contentsOf: oldFile), Data("original audio".utf8))
            XCTAssertEqual(WatchSession.shared.publications, publications)
            XCTAssertNotNil(library.storageError)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 4,
                "The failed incoming file stays available for retry")
            try FileManager.default.removeItem(at: index)
            try FileManager.default.moveItem(at: directory.appendingPathComponent("previous-index.json"), to: index)
            XCTAssertEqual(WatchLibrary(directory: directory).episodes, [saved])
        }
    }

    func testSuccessfulReplacementPublishesOnlyNewMetadataAndRemovesOldFile() throws {
        try fixture { library, directory, original in
            let oldFile = library.fileURL(for: try XCTUnwrap(library.episodes.first))
            var replacement = original; replacement.assetIdentity = "replacement"
            library.add(replacement, from: try staged("replacement audio", in: directory))
            let saved = try XCTUnwrap(library.episodes.first)
            XCTAssertEqual(saved.assetIdentity, "replacement")
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
            XCTAssertEqual(try Data(contentsOf: library.fileURL(for: saved)), Data("replacement audio".utf8))
            XCTAssertEqual(WatchLibrary(directory: directory).episodes, [saved])
        }
    }

    func testFailedDeletionAndCorrectionDoNotChangeTheSavedLibrary() throws {
        try fixture { library, directory, original in
            let saved = try XCTUnwrap(library.episodes.first)
            _ = try obstructIndex(in: directory)
            let deletions = WatchSession.shared.deletions
            library.delete([original.id])
            XCTAssertEqual(WatchSession.shared.deletions, deletions)
            XCTAssertTrue(FileManager.default.fileExists(atPath: library.fileURL(for: saved).path))
            library.updateAds([WatchAdCorrection(episodeID: original.id, assetIdentity: "original", ads: [])])
            XCTAssertEqual(library.episodes, [saved])
            XCTAssertNotNil(library.storageError)
        }
    }

    func testDeletionSurvivesRestartAndRejectsRetryUntilReselected() throws {
        try fixture { library, directory, original in
            library.delete([original.id])
            let restarted = WatchLibrary(directory: directory)
            XCTAssertNotNil(restarted.deletions[original.id])
            XCTAssertTrue(restarted.add(original, from: try staged("stale", in: directory)))
            XCTAssertTrue(restarted.episodes.isEmpty)
            var reselected = original; reselected.selection = 43
            XCTAssertTrue(restarted.add(reselected, from: try staged("new", in: directory)))
            XCTAssertNil(restarted.deletions[original.id])
            XCTAssertTrue(restarted.applyRemoval(WatchRemoval(episodeID: original.id, assetIdentity: original.assetIdentity, selection: nil)))
            XCTAssertEqual(restarted.episodes.count, 1, "Delayed removal belongs to the old selection")
        }
    }

    func testOrphanCleanupIsBoundedAndPreservesReferencedAndRecentFiles() throws {
        try fixture { library, directory, _ in
            let saved = try XCTUnwrap(library.episodes.first)
            let old = Date(timeIntervalSinceNow: -172_800)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: library.fileURL(for: saved).path)
            for index in 0..<3 {
                let file = directory.appendingPathComponent(WatchEpisode.fileName(for: "orphan-\(index)", extension: "mp3"))
                try Data("orphan".utf8).write(to: file)
                if index < 2 { try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path) }
            }
            library.cleanupOrphans(limit: 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: library.fileURL(for: saved).path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 4)
        }
    }

    func testDelayedFileDoesNotRevertANewerCorrection() throws {
        try fixture { library, directory, original in
            let author = UUID().uuidString
            var first = original; first.metadataVersion = WatchFieldVersion(author: author, sequence: 1)
            XCTAssertTrue(library.add(first, from: try staged("same audio", in: directory)))
            let correction = WatchAdCorrection(episodeID: first.id, assetIdentity: "original", ads: [.init(start: 40, end: 50)])
            XCTAssertTrue(library.updateAds([correction], version: WatchFieldVersion(author: author, sequence: 3)))
            var delayed = first; delayed.metadataVersion = WatchFieldVersion(author: author, sequence: 2)
            XCTAssertTrue(library.add(delayed, from: try staged("same audio", in: directory)))
            XCTAssertEqual(library.episodes.first?.ads, correction.ads)
            let newer = WatchAdCorrection(episodeID: first.id, assetIdentity: "original", ads: [])
            XCTAssertTrue(library.updateAds([newer], version: WatchFieldVersion(author: author, sequence: 4)))
            XCTAssertTrue(library.updateAds([correction], version: WatchFieldVersion(author: author, sequence: 3)))
            XCTAssertEqual(library.episodes.first?.ads, [])
        }
    }
}
#endif
