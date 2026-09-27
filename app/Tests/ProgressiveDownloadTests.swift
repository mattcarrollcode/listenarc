import AVFoundation
import Foundation
import XCTest
@testable import ListenArc

/// Opt-in: plays an episode from its own download while the download arrives.
/// Set LISTENARC_PROGRESSIVE_URL to an audio URL served slowly (with a
/// Content-Length), for example from a local test server.
@MainActor
final class ProgressiveDownloadTests: XCTestCase {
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
