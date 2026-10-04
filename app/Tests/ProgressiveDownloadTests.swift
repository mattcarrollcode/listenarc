import AVFoundation
import Foundation
import XCTest
@testable import ListenArc

/// Opt-in: plays an episode from its own download while the download arrives.
/// Set LISTENARC_PROGRESSIVE_URL to an audio URL served slowly (with a
/// Content-Length), for example from a local test server.
@MainActor
final class ProgressiveDownloadTests: XCTestCase {
    func testRestartIgnoresOldProgressAndCompletionForTheSameEpisode() async throws {
        let downloads = ProgressiveDownloads(startLoader: { _ in }, inFlight: { [] })
        let url = try XCTUnwrap(URL(string: "https://example.com/episode.mp3"))
        let old = try XCTUnwrap(downloads.begin(episodeID: "episode", legacyGUID: "guid", remoteURL: url))
        downloads.cancel()
        let replacement = try XCTUnwrap(downloads.begin(episodeID: "episode", legacyGUID: "guid", remoteURL: url))
        XCTAssertNotEqual(old.fileName, replacement.fileName,
                          "restarting must not reuse bytes from an earlier dynamic-ad response")
        old.onProgress?(90, 100)
        old.onFinish?(.success("old.mp3"))
        await drainCallbacks()
        XCTAssertTrue(downloads.isActive(for: "episode"))
        XCTAssertEqual(downloads.fraction, 0)
        XCTAssertNil(downloads.completedFiles["episode"])
        replacement.onProgress?(20, 100)
        await drainCallbacks()
        XCTAssertEqual(downloads.fraction, 0.2)
        replacement.onFinish?(.success("new.mp3"))
        await drainCallbacks()
        XCTAssertFalse(downloads.isActive(for: "episode"))
        XCTAssertEqual(downloads.completedFiles["episode"], "new.mp3")
    }

    func testChangedEnclosureStartsANewTransfer() throws {
        let downloads = ProgressiveDownloads(startLoader: { _ in }, inFlight: { [] })
        defer { downloads.cancel() }
        let firstURL = try XCTUnwrap(URL(string: "https://example.com/first.mp3"))
        let secondURL = try XCTUnwrap(URL(string: "https://example.com/second.mp3"))
        let first = try XCTUnwrap(downloads.begin(episodeID: "episode", legacyGUID: "guid", remoteURL: firstURL))
        XCTAssertTrue(downloads.begin(episodeID: "episode", legacyGUID: "guid", remoteURL: firstURL) === first)
        let second = try XCTUnwrap(downloads.begin(episodeID: "episode", legacyGUID: "guid", remoteURL: secondURL))
        XCTAssertFalse(first === second)
        XCTAssertEqual(second.remoteURL, secondURL)
    }

    func testActiveTransferIsReusedAndCompletionKeepsRecoveryTracking() async throws {
        var tracked: [String] = []
        var completed = false
        let downloads = ProgressiveDownloads(startLoader: { tracked.append($0.episodeID) },
            inFlight: { tracked }, stopTracking: { id in tracked.removeAll { $0 == id } },
            completed: { completed = true })
        let url = try XCTUnwrap(URL(string: "https://example.com/episode.mp3"))
        let loader = try XCTUnwrap(downloads.begin(episodeID: "episode", legacyGUID: "guid", remoteURL: url))
        XCTAssertTrue(downloads.begin(episodeID: "episode", legacyGUID: "guid", remoteURL: url) === loader)
        loader.onFinish?(.success(loader.fileName))
        await drainCallbacks()
        XCTAssertTrue(completed)
        XCTAssertEqual(tracked, ["episode"], "save/recovery owns clearing a completed transfer")
    }

    func testCancellationClearsRecoveryTracking() throws {
        var tracked: [String] = []
        let downloads = ProgressiveDownloads(startLoader: { tracked.append($0.episodeID) },
            inFlight: { tracked }, stopTracking: { id in tracked.removeAll { $0 == id } })
        let url = try XCTUnwrap(URL(string: "https://example.com/episode.mp3"))
        _ = downloads.begin(episodeID: "episode", legacyGUID: "guid", remoteURL: url)
        downloads.cancel()
        XCTAssertTrue(tracked.isEmpty)
    }

    func testCancellingPreparationWaitDoesNotCancelThePlaybackDownload() async throws {
        let downloads = ProgressiveDownloads(startLoader: { _ in }, inFlight: { [] })
        defer { downloads.cancel() }
        let url = try XCTUnwrap(URL(string: "https://example.com/episode.mp3"))
        let loader = try XCTUnwrap(downloads.begin(episodeID: "episode", legacyGUID: "guid", remoteURL: url))
        let waiting = expectation(description: "preparation waiting")
        let cancelled = expectation(description: "preparation cancelled")
        let task = Task { @MainActor in
            waiting.fulfill()
            do {
                _ = try await downloads.awaitCompletion(of: "episode")
                XCTFail("Cancelled preparation should throw")
            } catch is CancellationError { cancelled.fulfill() }
            catch { XCTFail("Unexpected error: \(error)") }
        }
        await fulfillment(of: [waiting], timeout: 2)
        task.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertTrue(downloads.isActive(for: "episode"))
        loader.onFinish?(.success("episode.mp3"))
        await drainCallbacks()
        XCTAssertEqual(downloads.completedFiles["episode"], "episode.mp3")
    }

    private func drainCallbacks() async {
        // Delegate callbacks hop onto the main actor before updating state.
        let drained = expectation(description: "delegate callbacks drained")
        Task { @MainActor in drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
    }

    func testPlaybackStartsBeforeTheDownloadEndsAndTheFileBecomesTheDownload() async throws {
        guard let raw = ProcessInfo.processInfo.environment["LISTENARC_PROGRESSIVE_URL"],
              let url = URL(string: raw) else {
            throw XCTSkip("Set LISTENARC_PROGRESSIVE_URL")
        }
        let episodeID = "progressive-\(UUID().uuidString)"
        let loader = ProgressiveAudioLoader(episodeID: episodeID, remoteURL: url)
        let destination = BackgroundDownloader.audioDirectory.appending(path: loader.fileName)
        defer { try? FileManager.default.removeItem(at: destination) }
        let finished = expectation(description: "download finished")
        nonisolated(unsafe) var outcome: Result<String, Error>?
        loader.onFinish = { outcome = $0; finished.fulfill() }
        loader.start()

        let asset = AVURLAsset(url: loader.assetURL)
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.volume = 0
        player.play()

        let deadline = ContinuousClock.now + .seconds(20)
        while player.currentTime().seconds < 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThanOrEqual(player.currentTime().seconds, 1, "playback started")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path),
                       "playback started before the download finished")

        await fulfillment(of: [finished], timeout: 60)
        XCTAssertEqual(try outcome?.get(), loader.fileName)
        let size = try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int
        let expected = try await URLSession.shared.data(from: url).0.count
        XCTAssertEqual(size, expected, "the committed file is the whole download")
        XCTAssertGreaterThan(player.currentTime().seconds, 1)
        XCTAssertNil(player.currentItem?.error)
        player.pause()
    }
}
