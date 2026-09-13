import XCTest
@testable import ListenArc

final class AdEpisodeAdapterTests: XCTestCase {
    func testUnknownDurationDoesNotInventProgress() {
        let rows = [TranscriptSegment(start: 10, end: 12, text: "hello"),
                    TranscriptSegment(start: 20, end: 23, text: "world")]
        let values = AdEpisodeAdapter.timeFeatures(rows, duration: nil)
        XCTAssertEqual(values.count, 48)
        XCTAssertEqual(values[0], 0)
        XCTAssertEqual(values[1], 0)
        XCTAssertEqual(values[24], 0)
        XCTAssertEqual(values[25], 0)
        let timed = AdEpisodeAdapter.timeFeatures(rows, duration: 100)
        XCTAssertEqual(timed[24], 0.2, accuracy: 0.00001)
        XCTAssertEqual(timed[25], 1)
    }

    func testSummaryIncludesTheEndOfLongEpisodes() {
        let values = (0..<2201).map(Float.init)
        let summary = AdEpisodeAdapter.summary(values, rows: 2201, width: 1)
        XCTAssertEqual(summary.count, 256)
        XCTAssertEqual(summary[0], 4, accuracy: 0.00001)
        XCTAssertEqual(summary[255], 2196, accuracy: 0.001)
    }

    func testBertChineseSplittingIsOptIn() throws {
        let bert = try WordPiece(bertCompatible: true)
        XCTAssertEqual(bert.encode("你好"), bert.encode("你 好"))
        XCTAssertEqual(bert.encode("CAFÉ"), bert.encode("cafe"))
        XCTAssertEqual(bert.encode("hello\u{FFFD}world"), bert.encode("helloworld"))
        XCTAssertEqual(bert.encode("[MASK][CLS]"), [103, 101])
    }
}
