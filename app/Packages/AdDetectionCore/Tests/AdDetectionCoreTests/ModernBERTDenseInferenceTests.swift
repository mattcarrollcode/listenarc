import XCTest
@testable import AdDetectionCore

final class ModernBERTDenseInferenceTests: XCTestCase {
    func testFinalWindowAnchorsAtEpisodeEndAndPaddingPositionsAreZero() throws {
        let windows = try ModernBERTDenseInference.windows(tokenCount: 12, size: 8, overlap: 2)
        XCTAssertEqual(windows.map(\.start), [0, 4])
        XCTAssertEqual(windows[1].positionIDs, [4, 5, 6, 7, 8, 9, 10, 11])
        let short = try XCTUnwrap(ModernBERTDenseInference.windows(tokenCount: 3, size: 8, overlap: 2).first)
        XCTAssertEqual(short.attentionMask, [1, 1, 1, 0, 0, 0, 0, 0])
        XCTAssertEqual(short.positionIDs, [0, 1, 2, 0, 0, 0, 0, 0])
        XCTAssertThrowsError(try ModernBERTDenseInference.windows(tokenCount: 5, size: 4, overlap: 4))
    }

    func testOverlapAveragesLogitsBeforeSubwordsAndTemperature() throws {
        let windows = try ModernBERTDenseInference.windows(tokenCount: 6, size: 4, overlap: 2)
        let output = try ModernBERTDenseInference.reconcile(windows: windows, outputs: [
            .init(adness: [99, 1, 2, 3], starts: [99, 1, 2, 3], ends: [99, 1, 2, 3]),
            .init(adness: [10, 11, 12, 99], starts: [10, 11, 12, 99], ends: [10, 11, 12, 99])
        ], tokenCount: 6, alignment: [nil, 0, 0, 1, 1, nil], wordCount: 2)
        // Python reconcile_window_logits -> [99,1,5,8,12,99]; word means [3,10].
        XCTAssertEqual(output.adness, [3, 10])
        let calibrated = try ModernBERTDenseInference.calibratedAdness(output.adness, temperature: 2)
        XCTAssertEqual(calibrated[0], 0.8175744761936437, accuracy: 1e-14)
        XCTAssertEqual(output.starts, [3, 10])
        XCTAssertThrowsError(try ModernBERTDenseInference.reconcile(windows: windows, outputs: [],
            tokenCount: 6, alignment: [nil, 0, 0, 1, 1, nil], wordCount: 2))
    }

    func testAlignmentUsesScalarOffsetsAndEarliestGreatestOverlap() throws {
        let words = [word(0, text: "💖", chars: 0..<1), word(1, text: "café", chars: 2..<6)]
        let tokens = [ModernBERTToken(id: 1, start: 0, end: 0, special: true),
                      ModernBERTToken(id: 2, start: 0, end: 1),
                      ModernBERTToken(id: 3, start: 0, end: 1),
                      ModernBERTToken(id: 4, start: 1, end: 4),
                      ModernBERTToken(id: 5, start: 1, end: 2)]
        XCTAssertEqual(try ModernBERTDenseInference.align(tokens: tokens, words: words, textLength: 6), [nil, 0, 0, 1, nil])
    }

    func testShortAdUnknownGapAndBoundaryTiesMatchPython() throws {
        let words = (0..<5).map { word($0) }
        let intervals = try ModernBERTDenseInference.decode(words: words,
            adness: [0.9, 0.8, 0.1, 0.85, 0.9], starts: [0.5, 0.5, 0, 0.5, 0.5],
            ends: [0.5, 0.5, 0, 0.5, 0.5], known: [true, true, false, true, true])
        XCTAssertEqual(intervals.map(\.start), [0, 3])
        XCTAssertEqual(intervals.map(\.end), [1.5, 4.5])
        let tiny = try ModernBERTDenseInference.decode(words: [word(0)], adness: [0.9], starts: [0.2], ends: [-2])
        XCTAssertEqual(tiny[0].end, 0.5) // no legacy minimum-ad-duration filter
        XCTAssertEqual(tiny[0].startScore, 0.2) // in-range boundary input is already a probability
        XCTAssertEqual(tiny[0].endScore, 0.11920292202211755, accuracy: 1e-14)
    }

    func testCrossedBoundaryPeaksFallBackToFullRunButKeepScores() throws {
        let intervals = try ModernBERTDenseInference.decode(words: (0..<3).map { word($0) },
            adness: [0.8, 0.8, 0.8], starts: [0.1, 0.2, 0.9], ends: [0.9, 0.2, 0.1])
        XCTAssertEqual(intervals[0].start, 0)
        XCTAssertEqual(intervals[0].end, 2.5)
        XCTAssertEqual(intervals[0].startScore, 0.9)
        XCTAssertThrowsError(try ModernBERTDenseInference.decode(words: [word(0)], adness: [.nan], starts: [0], ends: [0]))
        XCTAssertThrowsError(try ModernBERTDenseInference.decode(words: [word(0)], adness: [0.8], starts: [0], ends: [0], duration: 0.1))
    }

    private func word(_ index: Int, text: String = "word", chars: Range<Int>? = nil) -> ModernBERTWord {
        let range = chars ?? (index * 5)..<(index * 5 + 4)
        return .init(text: text, start: Double(index), end: Double(index) + 0.5, charStart: range.lowerBound,
                     charEnd: range.upperBound, wordID: "w\(index)", segmentIndex: 0)
    }
}
