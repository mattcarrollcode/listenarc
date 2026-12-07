import Foundation
import XCTest
@testable import ListenArc

/// Core ML predictions run through this; an exception that escapes it
/// terminates the app.
final class ObjCExceptionsTests: XCTestCase {
    func testExceptionBecomesError() {
        XCTAssertThrowsError(try LAObjCExceptions.catchException {
            NSException(name: .invalidArgumentException, reason: "bad backing", userInfo: nil).raise()
        }) { error in
            let error = error as NSError
            XCTAssertEqual(error.domain, LAObjCExceptionErrorDomain)
            XCTAssertEqual(error.localizedDescription, "NSInvalidArgumentException: bad backing")
        }
    }

    func testBlockRunsWithoutException() throws {
        var ran = false
        try LAObjCExceptions.catchException { ran = true }
        XCTAssertTrue(ran)
    }
}
