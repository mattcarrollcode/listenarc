import XCTest
@testable import ListenArc

/// Proves the test target is wired to the app target. Real coverage lives in
/// the ad-model tests alongside this file.
final class SmokeTests: XCTestCase {
    func testAppTargetIsImportable() {
        XCTAssertEqual(SegmentSource.detector.rawValue, 0)
        XCTAssertEqual(SegmentSource.user.rawValue, 1)
    }
}
