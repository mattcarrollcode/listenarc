import Foundation
import XCTest
@testable import ListenArc

/// Build identity is three Info.plist keys fed by `scripts/build-number.sh`.
/// Nothing fails at build time if a key goes missing from `project.yml` — the
/// substitution just resolves to nothing and Settings quietly shows a blank —
/// so the wiring is asserted here instead.
final class BuildIdentityTests: XCTestCase {
    private func infoValue(_ key: String) -> String? {
        Bundle.main.infoDictionary?[key] as? String
    }

    func testTheBundleCarriesCommitAndSourceIdentity() throws {
        for key in ["ListenArcGitCommit", "ListenArcSourceHash"] {
            let value = try XCTUnwrap(infoValue(key), "\(key) is missing")
            XCTAssertFalse(value.isEmpty,
                           "\(key) resolved to nothing; its build setting is gone")
            XCTAssertFalse(value.hasPrefix("$("),
                           "\(key) kept its unresolved substitution: \(value)")
        }
        XCTAssertEqual(AppVersion.commit, infoValue("ListenArcGitCommit"))
        XCTAssertEqual(AppVersion.sourceHash, infoValue("ListenArcSourceHash"))
    }

    /// CFBundleVersion is `<commits>.<9 digits of the source digest>`. App
    /// Store Connect takes at most three period-separated integers, each below
    /// 4294967295, and rejects the upload outright for anything else — a
    /// rejection that arrives minutes into an archive-and-upload run.
    func testTheBuildNumberIsShapedTheWayAppStoreConnectRequires() throws {
        let build = try XCTUnwrap(infoValue("CFBundleVersion"))
        let fields = build.split(separator: ".", omittingEmptySubsequences: false)

        XCTAssertLessThanOrEqual(build.count, 18)
        XCTAssertLessThanOrEqual(fields.count, 3, "at most three fields: \(build)")
        for field in fields {
            let value = try XCTUnwrap(UInt64(field),
                                      "\(field) in \(build) is not an integer")
            XCTAssertLessThan(value, 4_294_967_295)
        }
    }
}
