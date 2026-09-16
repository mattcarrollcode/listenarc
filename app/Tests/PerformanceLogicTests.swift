import Foundation
import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class PerformanceLogicTests: XCTestCase {
    func testTranscriptDocumentMergesAdFlagsWithTheOldTolerance() throws {
        let lines = [
            TranscriptSegment(start: 0, end: 1, text: "before"),
            TranscriptSegment(start: 9.99, end: 20.01, text: "both boundaries"),
            TranscriptSegment(start: 10.02, end: 20.02, text: "end outside"),
            TranscriptSegment(start: 20.01, end: 21, text: "end outside"),
            TranscriptSegment(start: 30, end: 31, text: "second span")
        ]
        let spans = [
            TranscriptDocument.AdSpan(start: 10, end: 20),
            TranscriptDocument.AdSpan(start: 30, end: 31)
        ]

        let document = TranscriptDocument.make(segments: lines, adSpans: spans)

        XCTAssertEqual(document.lines.map(\.isAd), [false, true, false, false, true])
        XCTAssertEqual(document.lines.map(\.timestamp), [
            "0:00", "0:09", "0:10", "0:20", "0:30"
        ])
    }

    func testTranscriptDocumentLineIndexBinarySearchBoundaries() {
        let document = TranscriptDocument.make(
            segments: [
                TranscriptSegment(start: 0, end: 2, text: "first"),
                TranscriptSegment(start: 4, end: 6, text: "second"),
                TranscriptSegment(start: 8, end: 10, text: "third")
            ],
            adSpans: [])

        XCTAssertNil(document.lineIndex(at: -0.01))
        XCTAssertEqual(document.lineIndex(at: 0), 0)
        XCTAssertNil(document.lineIndex(at: 2))
        XCTAssertNil(document.lineIndex(at: 3))
        XCTAssertEqual(document.lineIndex(at: 4), 1)
        XCTAssertEqual(document.lineIndex(at: 5.5), 1)
        XCTAssertEqual(document.lineIndex(at: 8), 2)
        XCTAssertNil(document.lineIndex(at: 10))

        let empty = TranscriptDocument()
        XCTAssertNil(empty.lineIndex(at: 0))
    }

    func testNearestLineIndexAlwaysLandsSomewhereScrollable() {
        let document = TranscriptDocument.make(
            segments: [
                TranscriptSegment(start: 0, end: 2, text: "first"),
                TranscriptSegment(start: 4, end: 6, text: "second"),
                TranscriptSegment(start: 8, end: 10, text: "third")
            ],
            adSpans: [])

        // Inside a line, it agrees with the stricter highlight lookup.
        XCTAssertEqual(document.nearestLineIndex(at: 5.5), 1)
        XCTAssertEqual(document.nearestLineIndex(at: 0), 0)

        // In a silence gap, highlighting has no line but scrolling still does.
        XCTAssertNil(document.lineIndex(at: 3))
        XCTAssertEqual(document.nearestLineIndex(at: 3), 0)
        XCTAssertNil(document.lineIndex(at: 7))
        XCTAssertEqual(document.nearestLineIndex(at: 7), 1)

        // Before the first line and past the last one both stay in range.
        XCTAssertEqual(document.nearestLineIndex(at: -5), 0)
        XCTAssertEqual(document.nearestLineIndex(at: 9_999), 2)
        XCTAssertEqual(document.nearestLineIndex(at: .nan), 0)

        XCTAssertNil(TranscriptDocument().nearestLineIndex(at: 0))
    }

    func testForecastDerivesEveryStageFromDurableEpisodeEvidence() throws {
        let nothing = makeEpisode()
        let nothingForecast = Pipeline.forecast(for: nothing)
        XCTAssertEqual(nothingForecast.download.phase, .waiting)
        XCTAssertEqual(nothingForecast.transcribe.phase, .waiting)
        XCTAssertEqual(nothingForecast.analyze.phase, .waiting)

        let downloaded = makeEpisode()
        let downloadedURL = try installEmptyAudio(for: downloaded)
        defer { try? FileManager.default.removeItem(at: downloadedURL) }
        let downloadedForecast = Pipeline.forecast(for: downloaded)
        XCTAssertEqual(downloadedForecast.download.phase, .done)
        XCTAssertEqual(downloadedForecast.transcribe.phase, .waiting)
        XCTAssertEqual(downloadedForecast.analyze.phase, .waiting)

        let transcript = makeEpisode()
        let transcriptURL = try installEmptyAudio(for: transcript)
        defer { try? FileManager.default.removeItem(at: transcriptURL) }
        transcript.transcriptJSON = try JSONEncoder().encode([
            TranscriptSegment(start: 0, end: 1, text: "hello")
        ])
        let transcriptForecast = Pipeline.forecast(for: transcript)
        XCTAssertEqual(transcriptForecast.download.phase, .done)
        XCTAssertEqual(transcriptForecast.transcribe.phase, .done)
        XCTAssertEqual(transcriptForecast.analyze.phase, .waiting)

        let ready = makeEpisode()
        let readyURL = try installEmptyAudio(for: ready)
        defer { try? FileManager.default.removeItem(at: readyURL) }
        ready.transcriptJSON = transcript.transcriptJSON
        ready.processing = .ready
        let readyForecast = Pipeline.forecast(for: ready)
        XCTAssertTrue(readyForecast.download.isDone)
        XCTAssertTrue(readyForecast.transcribe.isDone)
        XCTAssertTrue(readyForecast.analyze.isDone)
        XCTAssertFalse(readyForecast.isComplete, "Ads alone do not finish preparation")
        XCTAssertEqual(readyForecast.chapters.phase, .waiting)
        ready.chapterAttemptRevision = ChapterService.attemptKey(transcriptRevision: nil)
        ready.chapterOutcome = ChapterOutcome.empty.rawValue
        XCTAssertTrue(Pipeline.forecast(for: ready).isComplete)
        XCTAssertNil(readyForecast.totalETA)

        let failed = makeEpisode()
        let failedURL = try installEmptyAudio(for: failed)
        defer { try? FileManager.default.removeItem(at: failedURL) }
        failed.transcriptJSON = transcript.transcriptJSON
        failed.processing = .failed
        let failedForecast = Pipeline.forecast(for: failed)
        XCTAssertEqual(failedForecast.download.phase, .done)
        XCTAssertEqual(failedForecast.transcribe.phase, .done)
        XCTAssertEqual(failedForecast.analyze.phase, .failed)
        XCTAssertNil(failedForecast.analyze.eta)
    }

    func testPreparationAdmissionQueuesPromotesAndRenumbers() {
        var admission = PreparationCoordinator()

        XCTAssertEqual(admission.admit("a", capacity: 2), .started)
        XCTAssertEqual(admission.admit("b", capacity: 2), .started)
        XCTAssertEqual(admission.admit("c", capacity: 2), .queued(position: 1))
        XCTAssertEqual(admission.admit("d", capacity: 2), .queued(position: 2))
        XCTAssertEqual(admission.admit("c", capacity: 2), .duplicate)
        XCTAssertEqual(admission.waiting, ["c", "d"])

        XCTAssertEqual(admission.finish("b", capacity: 2), "c")
        XCTAssertEqual(admission.running, Set(["a", "c"]))
        XCTAssertEqual(admission.waiting, ["d"])
        XCTAssertEqual(admission.position(of: "d"), 1)

        XCTAssertEqual(admission.finish("a", capacity: 2), "d")
        XCTAssertEqual(admission.running, Set(["c", "d"]))
        XCTAssertTrue(admission.waiting.isEmpty)
    }

    func testPreparationAdmissionCancellationRemovesWorkAndPromotes() {
        var admission = PreparationCoordinator()
        XCTAssertEqual(admission.admit("a", capacity: 1), .started)
        XCTAssertEqual(admission.admit("b", capacity: 1), .queued(position: 1))
        XCTAssertEqual(admission.admit("c", capacity: 1), .queued(position: 2))

        XCTAssertNil(admission.cancel("c", capacity: 1))
        XCTAssertEqual(admission.waiting, ["b"])
        XCTAssertEqual(admission.cancel("a", capacity: 1), "b")
        XCTAssertEqual(admission.running, Set(["b"]))
        XCTAssertTrue(admission.waiting.isEmpty)
    }

    func testSupersededGenerationRejectsDelayedCallbacksAndFinish() {
        var generations = PreparationGenerationRegistry()
        let first = generations.begin("episode", generation: "first")
        let replacement = generations.begin("episode", generation: "replacement")

        XCTAssertFalse(generations.accepts(first, for: "episode"))
        XCTAssertFalse(generations.finish(first, for: "episode"))
        XCTAssertTrue(generations.accepts(replacement, for: "episode"))
        XCTAssertTrue(generations.finish(replacement, for: "episode"))
        XCTAssertFalse(generations.accepts(replacement, for: "episode"))
    }

    private func makeEpisode() -> Episode {
        Episode(
            guid: UUID().uuidString,
            title: "Performance test",
            pubDate: .now,
            duration: 120,
            enclosureURL: "https://example.com/audio.mp3")
    }

    private func installEmptyAudio(for episode: Episode) throws -> URL {
        let directory = URL.documentsDirectory.appending(path: "audio")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "\(episode.guid).mp3")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        episode.localFileName = "\(episode.guid).mp3"
        return url
    }
}
