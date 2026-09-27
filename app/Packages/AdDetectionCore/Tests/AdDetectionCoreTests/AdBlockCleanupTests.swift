import XCTest
@testable import AdDetectionCore

final class AdBlockCleanupTests: XCTestCase {
    private func block(_ start: Double, _ end: Double) -> AdEngineResult.Block {
        AdEngineResult.Block(start: start, end: end, confidence: 90, source: .model, evidence: [])
    }

    func testGapsUnderTenSecondsJoinAndShortMidEpisodeAdsDrop() {
        let result = AdBlockCleanup.apply([
            block(0, 23), block(24, 58), block(59, 86),   // pre-roll pieces, 1 s gaps
            block(600, 605),                              // 5 s mid-episode: dropped
            block(900, 930), block(945, 970),              // 15 s gap: kept apart
            block(3_590, 3_595),                          // 5 s at the end: kept
        ], duration: 3_600)
        XCTAssertEqual(result.map { [$0.start, $0.end] },
                       [[0, 86], [900, 930], [945, 970], [3_590, 3_595]])
        XCTAssertTrue(result[0].evidence.contains("rule:gap-bridged"))
    }

    func testShortPiecesThatJoinAreKept() {
        let result = AdBlockCleanup.apply([block(600, 606), block(610, 616)], duration: 3_600)
        XCTAssertEqual(result.map { [$0.start, $0.end] }, [[600, 616]],
                       "two short pieces 4 s apart form one 16 s ad")
    }
}
