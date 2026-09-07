import XCTest
import AVFoundation
import SwiftData
@testable import ListenArc

@MainActor
final class BackgroundReliabilityTests: XCTestCase {
    func testScopedOwnersAndRefreshCannotAuthorizeUnrelatedCompute() {
        BackgroundRuntime.resetForTesting()
        defer { BackgroundRuntime.resetForTesting() }
        let refresh = BackgroundRuntime.beginSystemTask(compute: false)
        XCTAssertFalse(BackgroundRuntime.permitsCompute(for: "a", foreground: false))
        let a = BackgroundRuntime.beginSystemTask()
        BackgroundRuntime.bind(a, episodes: ["a"])
        let b = BackgroundRuntime.beginSystemTask()
        BackgroundRuntime.bind(b, episodes: ["b"])
        var paused = 0
        let stage = BackgroundRuntime.registerStage(episode: "a") { paused += 1 }
        XCTAssertTrue(BackgroundRuntime.permitsCompute(for: "a", foreground: false))
        XCTAssertFalse(BackgroundRuntime.permitsCompute(for: "c", foreground: false))
        BackgroundRuntime.endSystemTask(a)
        BackgroundRuntime.pauseUnownedStages(foreground: false)
        XCTAssertEqual(paused, 1)
        XCTAssertTrue(BackgroundRuntime.permitsCompute(for: "b", foreground: false))
        BackgroundRuntime.unregisterStage(stage)
        BackgroundRuntime.endSystemTask(b)
        BackgroundRuntime.endSystemTask(refresh)
        XCTAssertFalse(BackgroundRuntime.hasLiveSystemTask)
        XCTAssertTrue(BackgroundRuntime.permitsCompute(for: "a", foreground: true))
    }
    func testBatchProgressIncludesWorkerOtherThanWaitedEpisode() {
        var batch = PreparationBatchProgress(members: ["waiting", "speech"])
        batch.update("waiting", fraction: 1.0 / 3, ready: false)
        let before = batch.completed
        batch.update("speech", fraction: 0.6, ready: false)
        XCTAssertGreaterThan(batch.completed, before)
        let advanced = batch.completed
        batch.update("speech", fraction: 0, ready: false)
        batch.update("new-arrival", fraction: 1, ready: true)
        XCTAssertEqual(batch.completed, advanced)
        XCTAssertEqual(batch.total, 20_000)
        batch.update("waiting", fraction: 1, ready: true)
        batch.update("speech", fraction: 1, ready: true)
        XCTAssertEqual(batch.completed, batch.total - 1, "Only task completion may report 100%")
    }

    func testSpeechInputSeeksLandmarkAndKeepsAbsoluteTime() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "pcm-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
            buffer.frameLength = 32_000
            for i in 0..<32_000 { buffer.floatChannelData![0][i] = i < 16_000 ? 0.1 : 0.7 }
            try file.write(from: buffer)
        }
        let input = try SpeechFileInput(url: url, offset: 1, format: format)
        let first = try await input.next()
        let value = try XCTUnwrap(first)
        XCTAssertEqual(try XCTUnwrap(value.bufferStartTime).seconds, 1, accuracy: 0.0001)
        XCTAssertEqual(value.buffer.floatChannelData![0][0], 0.7, accuracy: 0.001)
        var sourceCount = Int(value.buffer.frameLength)
        while let tail = try await input.next() { sourceCount += Int(tail.buffer.frameLength) }
        XCTAssertEqual(sourceCount, 16_000)
        let convertedFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let converted = try SpeechFileInput(url: url, offset: 1, format: convertedFormat)
        var previous = 1.0
        var count = 0
        while let chunk = try await converted.next() {
            let start = chunk.bufferStartTime?.seconds ?? previous
            XCTAssertGreaterThanOrEqual(start, previous)
            previous = start + Double(chunk.buffer.frameLength) / chunk.buffer.format.sampleRate
            count += Int(chunk.buffer.frameLength)
        }
        XCTAssertGreaterThan(count, 23_000)
        XCTAssertLessThan(count, 25_000)
        let atEnd = try SpeechFileInput(url: url, offset: 2, format: format)
        let empty = try await atEnd.next()
        XCTAssertNil(empty)
        let canceled = Task { try await input.next() }
        canceled.cancel()
        do { _ = try await canceled.value; XCTFail("Canceled input must throw") }
        catch is CancellationError {}
    }

    func testContiguousAudioNeverResubmitsRoundedBufferTimestamps() async throws {
        // The old implementation independently rounded starts to microseconds.
        // At 24 kHz some starts precede the previous buffer's exact end.
        let duration = CMTime(value: 16_384, timescale: 24_000)
        let oldStarts = (0..<8).map {
            CMTime(seconds: Double($0) * duration.seconds, preferredTimescale: 1_000_000).seconds
        }
        XCTAssertTrue(zip(oldStarts, oldStarts.dropFirst()).contains {
            $0.1 < $0.0 + duration.seconds
        }, "Independently rounded timestamps can overlap even when starts strictly increase")

        let url = FileManager.default.temporaryDirectory.appending(path: "contiguous-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let sourceFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: url, settings: sourceFormat.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: 44_100))
            buffer.frameLength = 44_100
            for i in 0..<44_100 { buffer.floatChannelData![0][i] = 0.25 }
            for _ in 0..<5 { try file.write(from: buffer) }
        }
        for rate in [16_000.0, 24_000, 44_100, 48_000] {
            for offset in [0.0, 0.137] {
                let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
                let input = try SpeechFileInput(url: url, offset: offset, format: format)
                var buffers = 0
                var end = CMTime.zero
                while let chunk = try await input.next() {
                    if buffers == 0 {
                        let expected = CMTime(value: Int64((offset * 44_100).rounded(.down)), timescale: 44_100)
                        let anchor = try XCTUnwrap(chunk.bufferStartTime)
                        XCTAssertEqual(CMTimeCompare(anchor, expected), 0)
                        end = anchor
                    } else {
                        XCTAssertNil(chunk.bufferStartTime, "Every subsequent buffer, including conversion tail, must append contiguously")
                    }
                    end = CMTimeAdd(end, CMTime(value: Int64(chunk.buffer.frameLength), timescale: CMTimeScale(rate)))
                    buffers += 1
                }
                XCTAssertGreaterThan(buffers, 3)
                XCTAssertEqual(end.seconds, 5, accuracy: 0.02)
            }
        }
    }

    func testCheckpointRecordsTimebaseAndAudioIdentity() throws {
        let container = try ModelContainer(for: Episode.self, Podcast.self, AdSegment.self, Chapter.self, Annotation.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let episode = Episode(guid: "fixture", title: "Fixture", pubDate: .now, duration: 100,
                              enclosureURL: "https://example.invalid/audio")
        container.mainContext.insert(episode)
        try EpisodeRepository(context: container.mainContext).commitTranscriptCheckpoint(episode, data: Data("[]".utf8), completeThrough: 60)
        XCTAssertEqual(episode.transcriptTimebaseVersion, 2)
        XCTAssertEqual(episode.transcriptCheckpointAsset, episode.currentAssetIdentity)
    }

    func testDegradedRetryIsBoundedAndDoesNotBlockPlaybackReadiness() {
        let episode = Episode(guid: "fixture", title: "Fixture", pubDate: .now, duration: 100,
                              enclosureURL: "https://example.invalid/audio")
        episode.processing = .ready
        episode.analysisDegradation = "inference_failed"
        episode.analysisRetryAfter = .distantPast
        episode.analysisRetryCount = 1
        XCTAssertTrue(episode.needsPreparation())
        XCTAssertEqual(episode.processing, .ready)
        episode.analysisRetryCount = 3
        XCTAssertFalse(episode.needsPreparation())
    }

    func testAssetDeferralDoesNotConsumeFailureBudget() {
        let episode = Episode(guid: "fixture", title: "Fixture", pubDate: .now, duration: 60,
                              enclosureURL: "https://example.invalid/audio.mp3")
        episode.processing = .paused
        episode.preparationRetryNotBefore = Date(timeIntervalSinceNow: 600)
        XCTAssertFalse(episode.needsPreparation())
        XCTAssertEqual(episode.preparationFailureCount ?? 0, 0)
        XCTAssertTrue(episode.needsPreparation(now: Date(timeIntervalSinceNow: 601)))
    }
}
