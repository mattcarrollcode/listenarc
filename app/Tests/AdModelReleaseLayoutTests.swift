import Foundation
import XCTest
@testable import ListenArc

/// Activation, recovery and rollback transactions of the installed ModernBERT
/// release directory (`models`, `models.previous`, rollback staging).
final class AdModelReleaseLayoutTests: XCTestCase {
    private var parent: URL!

    override func setUpWithError() throws {
        parent = FileManager.default.temporaryDirectory.appending(path: "AdModelReleaseTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: parent)
    }

    private func release(_ name: String, bytes: String) throws -> URL {
        try ModernBERTTestArtifacts.make(qualified: true, artifactID: "modernbert-\(bytes)", modelBytes: bytes,
                                         at: parent.appending(path: name), withPolicy: true)
    }

    private func identity(_ directory: URL) throws -> String {
        try AdModelReleaseLayout.validateInstalled(at: directory).identity
    }

    func testInvalidActivationPreservesLastWorkingRelease() throws {
        let active = try release("models", bytes: "working")
        let invalid = parent.appending(path: "invalid")
        try FileManager.default.createDirectory(at: invalid, withIntermediateDirectories: true)
        let original = try identity(active)

        XCTAssertThrowsError(try AdModelReleaseLayout.activate(stagedDirectory: invalid, activeDirectory: active))
        XCTAssertEqual(try identity(active), original)
    }

    func testUnusableModelActivationPreservesLastWorkingRelease() throws {
        enum ProbeFailure: Error { case corruptModel }
        let active = try release("models", bytes: "working")
        let staged = try release("staged", bytes: "hash-valid-but-corrupt")
        let original = try identity(active)

        XCTAssertThrowsError(try AdModelReleaseLayout.activate(
            stagedDirectory: staged, activeDirectory: active,
            validateUsability: { _ in throw ProbeFailure.corruptModel }))
        XCTAssertEqual(try identity(active), original)
    }

    func testInterruptedActivationRecoversPreviousRelease() throws {
        let active = try release("models", bytes: "working")
        let previous = parent.appending(path: "models.previous")
        let original = try identity(active)

        // The only crash-sensitive window in activation: the old release has
        // moved aside and the new candidate is not yet active.
        try FileManager.default.moveItem(at: active, to: previous)
        try AdModelReleaseLayout.recoverInterruptedActivation(activeDirectory: active)

        XCTAssertEqual(try identity(active), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
    }

    func testExplicitRollbackSwapsOnlyValidatedReleasesAndSupportsRetry() throws {
        enum ProbeFailure: Error { case unusable }
        let active = try release("models", bytes: "active")
        let previous = try release("models.previous", bytes: "previous")
        let activeIdentity = try identity(active)
        let previousIdentity = try identity(previous)

        XCTAssertThrowsError(try AdModelReleaseLayout.rollback(
            activeDirectory: active, validateUsability: { _ in throw ProbeFailure.unusable }))
        XCTAssertEqual(try identity(active), activeIdentity)
        XCTAssertEqual(try identity(previous), previousIdentity)

        let restored = try AdModelReleaseLayout.rollback(activeDirectory: active)
        XCTAssertEqual(restored.identity, previousIdentity)
        XCTAssertEqual(try identity(active), previousIdentity)
        XCTAssertEqual(try identity(previous), activeIdentity)
    }

    func testInterruptedRollbackReconstitutesActiveAndPreviousPair() throws {
        let active = try release("models", bytes: "active")
        let previous = try release("models.previous", bytes: "previous")
        let staging = parent.appending(path: ".models-rollback-in-progress")
        let oldActive = try identity(active)
        let rollbackTarget = try identity(previous)
        try FileManager.default.moveItem(at: active, to: staging)
        try FileManager.default.moveItem(at: previous, to: active)

        try AdModelReleaseLayout.recoverInterruptedActivation(activeDirectory: active)

        XCTAssertEqual(try identity(active), rollbackTarget)
        XCTAssertEqual(try identity(previous), oldActive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testOnlyModernBERTReleasesValidate() throws {
        let legacy = parent.appending(path: "legacy")
        try FileManager.default.createDirectory(at: legacy.appending(path: "AdClassifier.mlpackage"),
                                                withIntermediateDirectories: true)
        XCTAssertThrowsError(try AdModelReleaseLayout.validateInstalled(at: legacy))
    }
}
