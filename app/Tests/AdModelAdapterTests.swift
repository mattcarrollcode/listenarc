import Foundation
import XCTest
@testable import ListenArc

final class AdModelAdapterTests: XCTestCase {
    func testContextualVerifierFeaturesPreserveBeforeInsideAndAfter() throws {
        let context = AdVerificationContext(release: "test", rows: [
            .init(start: 0, end: 5, text: "before"), .init(start: 5, end: 10, text: "ad"),
            .init(start: 10, end: 15, text: "after")], embeddings: [1, 2, 3, 4, 5, 6],
            rawProbabilities: [0.1, 0.9, 0.2], width: 2)
        let values = try context.features(for: .init(start: 5, end: 10))
        XCTAssertEqual(Array(values.prefix(6)), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(values.count, 14)
        for i in 6...10 { XCTAssertEqual(values[i], 0.9, accuracy: 0.000001) }
        XCTAssertEqual(values[11], Float(log(6.0) / 10), accuracy: 0.000001)
        XCTAssertThrowsError(try context.features(for: .init(start: 20, end: 25)))
    }

    func testContextualVerifierTreatsLexicalAndModelProposalsEqually() throws {
        let result = AdEngineResult(blocks: [
            .init(start: 0, end: 5, confidence: 99, source: .detector, evidence: []),
            .init(start: 10, end: 15, confidence: 99, source: .model, evidence: [])])
        let verified = try result.applyingVerification([0.1, 0.9], threshold: 0.8)
        XCTAssertEqual(verified.blocks.map(\.start), [10])
        XCTAssertEqual(verified.rejected.count, 1)
        XCTAssertThrowsError(try result.applyingVerification([0.9], threshold: 0.8))
        XCTAssertThrowsError(try result.applyingVerification([.nan, 0.9], threshold: 0.8))
    }

    func testBoundaryCalibrationSurvivesVersionedConfigRoundTrip() throws {
        let calibration = try AdModelCalibration(method: "isotonic", knots: [[0, 0], [1, 1]])
        let config = AdModelConfig(schemaVersion: 5, modelVersion: "boundary-test", experimental: true,
            gatePassed: false, failedCriteria: ["gold"], windowTokens: 512, strideTokens: 384,
            calibration: calibration, startCalibration: calibration, endCalibration: calibration,
            episodeModelSHA256: String(repeating: "a", count: 64))
        let decoded = try JSONDecoder().decode(AdModelConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.startCalibration, calibration)
        XCTAssertEqual(decoded.endCalibration, calibration)
        XCTAssertEqual(decoded.schemaVersion, 5)
    }

    func testCalibrationInterpolatesAndClampsIsotonicKnots() throws {
        let calibration = try AdModelCalibration(
            method: "isotonic",
            knots: [[0.20, 0.10], [0.60, 0.50], [1.0, 0.90]])

        XCTAssertEqual(calibration.calibratedProbability(for: 0.0), 0.10, accuracy: 0.000001)
        XCTAssertEqual(calibration.calibratedProbability(for: 0.20), 0.10, accuracy: 0.000001)
        XCTAssertEqual(calibration.calibratedProbability(for: 0.40), 0.30, accuracy: 0.000001)
        XCTAssertEqual(calibration.calibratedProbability(for: 0.80), 0.70, accuracy: 0.000001)
        XCTAssertEqual(calibration.calibratedProbability(for: 1.2), 0.90, accuracy: 0.000001)
        XCTAssertEqual(calibration.calibratedProbability(for: .nan), 0.10, accuracy: 0.000001)
    }

    func testCalibrationRejectsMalformedOrNonMonotonicIsotonicRelease() {
        XCTAssertThrowsError(try AdModelCalibration(
            method: "isotonic", knots: [[0.0, 0.2], [0.0, 0.3]]))
        XCTAssertThrowsError(try AdModelCalibration(
            method: "isotonic", knots: [[0.0, 0.4], [1.0, 0.3]]))
        XCTAssertThrowsError(try AdModelCalibration(
            method: "isotonic", knots: [[-0.1, 0.2], [1.0, 0.3]]))
        XCTAssertThrowsError(try AdModelCalibration(
            method: "unknown", knots: [[0.0, 0.2], [1.0, 0.3]]))
    }

    func testCalibrationDecodesPlattParameters() throws {
        let data = Data(#"{"method":"platt","a":2.0,"b":-1.0}"#.utf8)
        let calibration = try JSONDecoder().decode(AdModelCalibration.self, from: data)

        XCTAssertEqual(calibration.method, "platt")
        XCTAssertEqual(calibration.plattA, 2.0)
        XCTAssertEqual(calibration.plattB, -1.0)
        XCTAssertEqual(
            calibration.calibratedProbability(for: 0.5),
            0.5,
            accuracy: 0.000001)
    }

    func testLegacyV2ConfigWithoutCalibrationRemainsUncalibrated() throws {
        let data = Data(#"""
            {
            "schemaVersion": 2,
            "modelVersion": "v2",
            "experimental": true,
            "gatePassed": false,
            "failedCriteria": [],
            "windowTokens": 512,
            "strideTokens": 256,
            "threshold": 0.96,
            "mergeGapLines": 3,
            "minBlockSec": 8.0
            }
        """#.utf8)

        let config = try JSONDecoder().decode(AdModelConfig.self, from: data)
        XCTAssertNil(config.calibration)
    }

    func testIncompleteInstalledReleaseCannotContributeAStrayVocabulary() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory.appending(path: "tokenizer"),
            withIntermediateDirectories: true)
        try Data("stray-token\n".utf8).write(
            to: directory.appending(path: "tokenizer/vocab.txt"))

        XCTAssertThrowsError(try AdModelReleaseLayout.validateInstalled(at: directory))
    }

    func testEpisodeReleaseRejectsMissingOrChangedContextWeights() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeLegacyRelease(at: directory, modelBytes: "encoder")
        let package = directory.appending(path: "AdEpisode.mlpackage")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let weights = package.appending(path: "weights.bin")
        try Data("context-one".utf8).write(to: weights)
        let config = AdModelConfig(schemaVersion: 4, modelVersion: "test-episode", experimental: true,
            gatePassed: false, failedCriteria: [], windowTokens: 512, strideTokens: 384,
            episodeModelSHA256: try AdModelReleaseLayout.contentSHA256(package))
        try JSONEncoder().encode(config).write(to: directory.appending(path: "config.json"))
        XCTAssertNoThrow(try AdModelReleaseLayout.validateInstalled(at: directory))
        try Data("context-two".utf8).write(to: weights)
        XCTAssertThrowsError(try AdModelReleaseLayout.validateInstalled(at: directory))
        try FileManager.default.removeItem(at: package)
        XCTAssertThrowsError(try AdModelReleaseLayout.validateInstalled(at: directory))
    }

    func testReleaseIdentityChangesWhenPackageBytesChangeWithoutMTimeContract() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeLegacyRelease(at: directory, modelBytes: "model-one")
        let first = try AdModelReleaseLayout.validateInstalled(at: directory)

        try Data("model-two".utf8).write(
            to: directory.appending(path: "AdClassifier.mlpackage/weights.bin"),
            options: .atomic)
        let second = try AdModelReleaseLayout.validateInstalled(at: directory)
        XCTAssertNotEqual(first.identity, second.identity)
    }

    func testDescriptorRejectsWrongVocabularyAndConfigBytes() throws {
        for changedPath in ["tokenizer/vocab.txt", "config.json"] {
            let directory = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            try makeLegacyRelease(at: directory, modelBytes: "model")
            let validated = try AdModelReleaseLayout.validateInstalled(at: directory)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(validated.descriptor).write(
                to: directory.appending(path: "release.json"), options: .atomic)
            try Data("changed-component".utf8).write(
                to: directory.appending(path: changedPath), options: .atomic)

            XCTAssertThrowsError(
                try AdModelReleaseLayout.validateInstalled(at: directory)) {
                    guard case AdModelReleaseError.hashMismatch = $0 else {
                        return XCTFail("expected hash mismatch for \(changedPath), got \($0)")
                    }
                }
        }
    }

    func testInvalidActivationPreservesLastWorkingRelease() throws {
        let parent = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent,
                                                withIntermediateDirectories: true)
        let active = parent.appending(path: "models")
        let invalid = parent.appending(path: "invalid")
        try makeLegacyRelease(at: active, modelBytes: "working")
        try FileManager.default.createDirectory(at: invalid,
                                                withIntermediateDirectories: true)
        let original = try AdModelReleaseLayout.validateInstalled(at: active).identity

        XCTAssertThrowsError(try AdModelReleaseLayout.activate(
            stagedDirectory: invalid, activeDirectory: active))
        XCTAssertEqual(try AdModelReleaseLayout.validateInstalled(at: active).identity,
                       original)
    }

    func testUnusableModelActivationPreservesLastWorkingRelease() throws {
        enum ProbeFailure: Error { case corruptModel }
        let parent = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let active = parent.appending(path: "models")
        let staged = parent.appending(path: "staged")
        try makeLegacyRelease(at: active, modelBytes: "working")
        try makeLegacyRelease(at: staged, modelBytes: "hash-valid-but-corrupt")
        let original = try AdModelReleaseLayout.validateInstalled(at: active).identity

        XCTAssertThrowsError(try AdModelReleaseLayout.activate(
            stagedDirectory: staged,
            activeDirectory: active,
            validateUsability: { _ in throw ProbeFailure.corruptModel }))
        XCTAssertEqual(try AdModelReleaseLayout.validateInstalled(at: active).identity,
                       original)
    }

    func testInterruptedActivationRecoversPreviousRelease() throws {
        let parent = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: true)
        let active = parent.appending(path: "models")
        let previous = parent.appending(path: "models.previous")
        try makeLegacyRelease(at: active, modelBytes: "working")
        let identity = try AdModelReleaseLayout.validateInstalled(at: active).identity

        // This is the only crash-sensitive window in directory activation:
        // the old release has moved aside and the new candidate is not active.
        try FileManager.default.moveItem(at: active, to: previous)
        try AdModelReleaseLayout.recoverInterruptedActivation(
            activeDirectory: active)

        XCTAssertEqual(try AdModelReleaseLayout.validateInstalled(at: active).identity,
                       identity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
    }

    func testExplicitRollbackSwapsOnlyValidatedReleasesAndSupportsRetry() throws {
        enum ProbeFailure: Error { case unusable }
        let parent = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let active = parent.appending(path: "models")
        let previous = parent.appending(path: "models.previous")
        try makeLegacyRelease(at: active, modelBytes: "active")
        try makeLegacyRelease(at: previous, modelBytes: "previous")
        let activeIdentity = try AdModelReleaseLayout.validateInstalled(at: active).identity
        let previousIdentity = try AdModelReleaseLayout.validateInstalled(at: previous).identity

        XCTAssertThrowsError(try AdModelReleaseLayout.rollback(
            activeDirectory: active, validateUsability: { _ in throw ProbeFailure.unusable }))
        XCTAssertEqual(try AdModelReleaseLayout.validateInstalled(at: active).identity, activeIdentity)
        XCTAssertEqual(try AdModelReleaseLayout.validateInstalled(at: previous).identity, previousIdentity)

        let restored = try AdModelReleaseLayout.rollback(activeDirectory: active)
        XCTAssertEqual(restored.identity, previousIdentity)
        XCTAssertEqual(try AdModelReleaseLayout.validateInstalled(at: active).identity, previousIdentity)
        XCTAssertEqual(try AdModelReleaseLayout.validateInstalled(at: previous).identity, activeIdentity)
    }

    func testInterruptedRollbackReconstitutesActiveAndPreviousPair() throws {
        let parent = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let active = parent.appending(path: "models")
        let previous = parent.appending(path: "models.previous")
        let staging = parent.appending(path: ".models-rollback-in-progress")
        try makeLegacyRelease(at: active, modelBytes: "active")
        try makeLegacyRelease(at: previous, modelBytes: "previous")
        let oldActive = try AdModelReleaseLayout.validateInstalled(at: active).identity
        let rollbackTarget = try AdModelReleaseLayout.validateInstalled(at: previous).identity
        try FileManager.default.moveItem(at: active, to: staging)
        try FileManager.default.moveItem(at: previous, to: active)

        try AdModelReleaseLayout.recoverInterruptedActivation(activeDirectory: active)

        XCTAssertEqual(try AdModelReleaseLayout.validateInstalled(at: active).identity, rollbackTarget)
        XCTAssertEqual(try AdModelReleaseLayout.validateInstalled(at: previous).identity, oldActive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "AdModelReleaseTests-\(UUID().uuidString)")
    }

    private func makeLegacyRelease(at directory: URL, modelBytes: String) throws {
        let manager = FileManager.default
        try manager.createDirectory(
            at: directory.appending(path: "AdClassifier.mlpackage"),
            withIntermediateDirectories: true)
        try manager.createDirectory(
            at: directory.appending(path: "tokenizer"),
            withIntermediateDirectories: true)
        try Data(modelBytes.utf8).write(
            to: directory.appending(path: "AdClassifier.mlpackage/weights.bin"))
        try Data(#"{"schemaVersion":2,"modelVersion":"test","experimental":true,"gatePassed":false,"failedCriteria":[],"windowTokens":512,"strideTokens":256}"#.utf8)
            .write(to: directory.appending(path: "config.json"))
        try Data("[PAD]\n[UNK]\n".utf8).write(
            to: directory.appending(path: "tokenizer/vocab.txt"))
        let policy = try XCTUnwrap(
            Bundle.main.url(forResource: "engine-policy", withExtension: "json",
                            subdirectory: "AdModel")
            ?? Bundle.main.url(forResource: "engine-policy", withExtension: "json"))
        try manager.copyItem(
            at: policy, to: directory.appending(path: "engine-policy.json"))
    }

}
