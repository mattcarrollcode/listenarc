import Foundation
import XCTest
import AdDetectionCore
@testable import ListenArc

/// Opt-in: times the real Foundation Models chapter pass on the 82-minute
/// sample transcript. Set LISTENARC_CHAPTER_TIMING=1 (TEST_RUNNER_ prefix for
/// xcodebuild) on a simulator or device with Apple Intelligence.
@MainActor
final class ChapterTimingTests: XCTestCase {
    func testChapterPassOnTheLongSample() async throws {
        guard ProcessInfo.processInfo.environment["LISTENARC_CHAPTER_TIMING"] == "1" else {
            throw XCTSkip("Set LISTENARC_CHAPTER_TIMING=1")
        }
        let sample = try XCTUnwrap(SampleData.load(size: .large))
        let generator = FoundationModelsChapterGenerator()
        if let reason = await generator.unavailableReason() { throw XCTSkip(reason) }
        let ads = AdDetector.detect(sample.segments).map { (start: $0.startSec, end: $0.endSec) }
        let lines = ChapterInput.lines(sample.segments, excluding: ads)
        let ratio = await generator.charactersPerToken(in: ChapterInput.rendered(lines))
        let plan = ChapterService.chunker(charsPerToken: ratio ?? ChapterService.worstCaseCharsPerToken).plan(lines)
        generator.prewarm()
        let started = ContinuousClock.now
        var candidates: [ChapterCandidate] = []
        for chunk in plan {
            if case .produced(let found) = try await ChapterService.process(chunk, segments: lines, generator: generator) {
                candidates += found
            }
        }
        let elapsed = started.duration(to: .now)
        let duration = sample.durationSec
        let chapters = ChapterReducer.reduce(candidates, excluding: ads, duration: duration)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        print(String(format: "CHAPTERTIMING minutes=%.0f segments=%d lines=%d chars_per_token=%@ chunks=%d seconds=%.1f per_chunk=%.1f chapters=%d per_hour=%.1f",
                     duration / 60, sample.segments.count, lines.count, ratio.map { String(format: "%.2f", $0) } ?? "n/a",
                     plan.count, seconds, seconds / Double(max(1, plan.count)), chapters.count,
                     Double(chapters.count) / (duration / 3_600)))
        // Version 3 read every raw line in 3,500-character chunks.
        let before = ChapterChunker(bodyCharBudget: 3_500, overlapChars: 1_200).plan(sample.segments).count
        print("CHAPTERTIMING version3_chunks=\(before)")
        for chapter in chapters { print(String(format: "CHAPTERTIMING %6.0f %@", chapter.start, chapter.title)) }
        XCTAssertFalse(chapters.isEmpty)
    }
}
