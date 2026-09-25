import XCTest
@testable import AdDetectionCore

final class ModernBERTIntervalsTests: XCTestCase {
    private let timings = [
        ModernBERTTokenTiming(index: 0, start: 0, end: 0.5),
        ModernBERTTokenTiming(index: 1, start: 0.5, end: 1.0),
        ModernBERTTokenTiming(index: 2, start: 1.0, end: 2.0),
        ModernBERTTokenTiming(index: 3, start: 2.0, end: 3.0)
    ]

    func testTokenRangeConvertsToHalfOpenTimeInterval() throws {
        XCTAssertEqual(
            try ModernBERTIntervalConverter.timeInterval(
                for: .init(start: 1, end: 3), in: timings),
            .init(start: 0.5, end: 2.0))
    }

    func testTimeIntervalSelectsOverlappingTokens() throws {
        XCTAssertEqual(
            try ModernBERTIntervalConverter.tokenRange(
                for: .init(start: 0.75, end: 2.1), in: timings),
            .init(start: 1, end: 4))
        XCTAssertEqual(
            try ModernBERTIntervalConverter.tokenRange(
                for: .init(start: 0.75, end: 2.1), in: timings, minimumOverlap: 0.5),
            .init(start: 1, end: 3))
    }

    func testMalformedTimingAndNonOverlappingIntervalFailClosed() {
        XCTAssertThrowsError(try ModernBERTIntervalConverter.timeInterval(
            for: .init(start: 0, end: 1),
            in: [ModernBERTTokenTiming(index: 1, start: 0, end: 1)]))
        XCTAssertThrowsError(try ModernBERTIntervalConverter.tokenRange(
            for: .init(start: 5, end: 6), in: timings)) {
            XCTAssertEqual($0 as? ModernBERTIntervalConversionError, .noOverlappingTokens)
        }
    }
}
