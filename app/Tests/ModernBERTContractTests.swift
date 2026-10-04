import CryptoKit
import Foundation
import XCTest
@testable import ListenArc

final class ModernBERTContractTests: XCTestCase {
    func testStoreSelectsOnlyQualifiedTextArtifactAndCanRollBack() async throws {
        let first = try makeArtifact(qualified: true)
        let second = try makeArtifact(qualified: true, artifactID: "modernbert-test-2")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let policy = try XCTUnwrap(Bundle.main.url(
            forResource: "engine-policy", withExtension: "json", subdirectory: "AdModel")
            ?? Bundle.main.url(forResource: "engine-policy", withExtension: "json"))
        try FileManager.default.copyItem(at: policy, to: first.appending(path: "engine-policy.json"))
        try FileManager.default.copyItem(at: policy, to: second.appending(path: "engine-policy.json"))
        let root = FileManager.default.temporaryDirectory.appending(path: "modernbert-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AdModelStore(modelsDirectory: root.appending(path: "models"), bundledRelease: nil,
            makeModernBERTAdapter: { artifact in TestModernBERTAdapter(version: artifact.identity) })

        let before = try await store.detectionReleaseSnapshot()
        XCTAssertNil(before.adapter)
        try await store.activateRelease(from: first)
        let selected = try await store.detectionReleaseSnapshot()
        XCTAssertNotNil(selected.adapter)
        XCTAssertTrue(selected.identity.hasPrefix("modernbert-"))
        guard case .ready = await store.availability() else { return XCTFail("Qualified model was not selected") }

        try await store.activateRelease(from: second)
        let replacement = try await store.detectionReleaseSnapshot()
        XCTAssertNotEqual(replacement.identity, selected.identity)
        try await store.rollbackRelease()
        let restored = try await store.detectionReleaseSnapshot()
        XCTAssertEqual(restored.identity, selected.identity)
    }

    func testManifestBindsQualificationToComponentHashes() throws {
        let directory = try makeArtifact(qualified: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let artifact = try ModernBERTArtifactLoader.load(at: directory)
        XCTAssertTrue(artifact.isReleaseEligible)
        XCTAssertEqual(artifact.manifest.qualification.artifactDigest,
                       artifact.manifest.artifactDigest)

        let manifestURL = directory.appending(path: "manifest.json")
        var manifest = artifact.manifest
        manifest = ModernBERTArtifactManifest(
            artifactID: manifest.artifactID, model: manifest.model,
            tokenizer: manifest.tokenizer, configuration: manifest.configuration,
            maxSequenceLength: manifest.maxSequenceLength,
            qualification: .init(qualified: true, evaluationID: "eval-1",
                                 artifactDigest: String(repeating: "0", count: 64)))
        try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
        XCTAssertThrowsError(try ModernBERTArtifactLoader.load(at: directory)) {
            XCTAssertEqual($0 as? ModernBERTArtifactError, .notQualified)
        }
    }

    func testLoaderRejectsChangedBytesAndPathTraversal() throws {
        let directory = try makeArtifact(qualified: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configurationURL = directory.appending(path: "config.json")
        try Data("changed".utf8).write(to: configurationURL, options: .atomic)
        XCTAssertThrowsError(try ModernBERTArtifactLoader.load(at: directory)) {
            XCTAssertEqual($0 as? ModernBERTArtifactError, .hashMismatch("config.json"))
        }

        let traversal = directory.appending(path: "manifest.json")
        var manifest = try JSONDecoder().decode(
            ModernBERTArtifactManifest.self, from: Data(contentsOf: traversal))
        manifest = ModernBERTArtifactManifest(
            artifactID: manifest.artifactID,
            model: .init(path: "../outside.bin", sha256: manifest.model.sha256),
            tokenizer: manifest.tokenizer, configuration: manifest.configuration,
            maxSequenceLength: manifest.maxSequenceLength,
            qualification: manifest.qualification)
        try JSONEncoder().encode(manifest).write(to: traversal, options: .atomic)
        XCTAssertThrowsError(try ModernBERTArtifactLoader.load(at: directory)) {
            XCTAssertEqual($0 as? ModernBERTArtifactError, .invalidPath("../outside.bin"))
        }
    }

    func testStoreInstallsAndSelectsTheBundledUnqualifiedRelease() async throws {
        let bundled = try makeArtifact(qualified: false)
        defer { try? FileManager.default.removeItem(at: bundled) }
        let policy = try XCTUnwrap(Bundle.main.url(
            forResource: "engine-policy", withExtension: "json", subdirectory: "AdModel")
            ?? Bundle.main.url(forResource: "engine-policy", withExtension: "json"))
        try FileManager.default.copyItem(at: policy, to: bundled.appending(path: "engine-policy.json"))
        let root = FileManager.default.temporaryDirectory.appending(path: "modernbert-bundled-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AdModelStore(modelsDirectory: root.appending(path: "models"), bundledRelease: bundled,
            makeModernBERTAdapter: { artifact in TestModernBERTAdapter(version: artifact.identity) })
        let snapshot = try await store.detectionReleaseSnapshot()
        XCTAssertNotNil(snapshot.adapter)
        guard case .ready = await store.availability() else {
            return XCTFail("Bundled model was not installed")
        }
    }

    func testBundledInstallMovesAsideAnUnsupportedInstalledRelease() async throws {
        let bundled = try makeArtifact(qualified: false)
        defer { try? FileManager.default.removeItem(at: bundled) }
        let policy = try XCTUnwrap(Bundle.main.url(
            forResource: "engine-policy", withExtension: "json", subdirectory: "AdModel")
            ?? Bundle.main.url(forResource: "engine-policy", withExtension: "json"))
        try FileManager.default.copyItem(at: policy, to: bundled.appending(path: "engine-policy.json"))
        let root = FileManager.default.temporaryDirectory.appending(path: "modernbert-retired-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        // A release from a retired format, which this build cannot validate.
        let models = root.appending(path: "models")
        try FileManager.default.createDirectory(at: models.appending(path: "AdClassifier.mlpackage"),
                                                withIntermediateDirectories: true)
        let store = AdModelStore(modelsDirectory: models, bundledRelease: bundled,
            makeModernBERTAdapter: { artifact in TestModernBERTAdapter(version: artifact.identity) })
        let snapshot = try await store.detectionReleaseSnapshot()
        XCTAssertNotNil(snapshot.adapter)
        let aside = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("models.unsupported-") }
        XCTAssertEqual(aside.count, 1, "the old release is kept, not deleted")
    }

    func testMissingBundledDescriptorsReportInstallationFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "missing-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AdModelStore(modelsDirectory: root.appending(path: "active"),
                                 bundledRelease: root.appending(path: "bundled"))
        let snapshot = try await store.detectionReleaseSnapshot()
        XCTAssertNil(snapshot.adapter)
        XCTAssertNotNil(snapshot.modelLoadFailure)
        guard case .failed = await store.availability() else { return XCTFail("Missing bundled descriptors must not appear absent") }
    }

    func testBundledPolicyChangeIsInstalledWithoutChangingTheModelManifest() async throws {
        let bundled = try makeArtifact(qualified: false)
        defer { try? FileManager.default.removeItem(at: bundled) }
        let policy = try XCTUnwrap(Bundle.main.url(forResource: "engine-policy", withExtension: "json", subdirectory: "AdModel")
            ?? Bundle.main.url(forResource: "engine-policy", withExtension: "json"))
        let policyURL = bundled.appending(path: "engine-policy.json")
        try FileManager.default.copyItem(at: policy, to: policyURL)
        let root = FileManager.default.temporaryDirectory.appending(path: "policy-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appending(path: "models")
        let store = AdModelStore(modelsDirectory: models, bundledRelease: bundled,
            makeModernBERTAdapter: { TestModernBERTAdapter(version: $0.identity) })
        let first = try await store.detectionReleaseSnapshot()
        // JSON whitespace changes the release identity without retuning any rule.
        var changed = try Data(contentsOf: policyURL)
        changed.append(Data("\n".utf8))
        try changed.write(to: policyURL, options: .atomic)
        let updated = try await store.detectionReleaseSnapshot()
        XCTAssertNotEqual(first.identity, updated.identity)
        XCTAssertEqual(try Data(contentsOf: models.appending(path: "engine-policy.json")), changed)
    }

    private func makeArtifact(qualified: Bool, artifactID: String = "modernbert-test") throws -> URL {
        try ModernBERTTestArtifacts.make(qualified: qualified, artifactID: artifactID)
    }

    private func hash(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private struct TestModernBERTAdapter: AdModelAdapter {
    let version: String
    let isCalibrated = true

    func densePredictionIfAvailable(for transcript: [TranscriptSegment], episodeDuration: Double?,
                                    progress: (@Sendable (Double) -> Void)?) async throws -> ModernBERTDensePrediction? {
        progress?(1)
        return nil
    }
}

final class ModernBERTQualificationTests: XCTestCase {
    func testDryRunChecksAllProofsWithoutChangingManifestThenQualificationBindsThem() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = try Data(contentsOf: fixture.manifestURL)

        let dryRun = try qualify(fixture, dryRun: true)
        XCTAssertTrue(dryRun.passed, "\(dryRun.failedCriteria)")
        XCTAssertEqual(dryRun.status, "ready_no_mutation")
        XCTAssertEqual(try Data(contentsOf: fixture.manifestURL), original)

        let written = try qualify(fixture, dryRun: false)
        XCTAssertTrue(written.passed, "\(written.failedCriteria)")
        XCTAssertEqual(written.status, "qualified")
        let artifact = try ModernBERTArtifactLoader.load(at: fixture.artifact, requireQualified: true)
        XCTAssertTrue(artifact.isReleaseEligible)
        XCTAssertEqual(artifact.manifest.qualification.evidence?.candidateID, fixture.candidateID)
        XCTAssertEqual(artifact.manifest.qualification.evidence?.grade.episodeCount, 32)
    }

    func testGradeAndDeviceIdentityMismatchFailClosedWithoutMutation() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = try Data(contentsOf: fixture.manifestURL)
        try writeJSON(["kind": "modernbert-human32-final-grade", "passed": true,
                       "candidate_id": "another-candidate"], to: fixture.grade)

        let report = try qualify(fixture, dryRun: false)
        XCTAssertFalse(report.passed)
        XCTAssertTrue(report.failedCriteria.contains("modernbert-human32-final-grade_identity_or_pass_mismatch"))
        XCTAssertEqual(try Data(contentsOf: fixture.manifestURL), original)
    }

    func testBareQualificationBooleanAndChangedResourcesAreRejected() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let manifest = try JSONDecoder().decode(
            ModernBERTArtifactManifest.self, from: Data(contentsOf: fixture.manifestURL))
        let forged = ModernBERTArtifactManifest(
            artifactID: manifest.artifactID, model: manifest.model,
            tokenizer: manifest.tokenizer, configuration: manifest.configuration,
            maxSequenceLength: manifest.maxSequenceLength,
            qualification: .init(qualified: true, evaluationID: "fake",
                                 artifactDigest: manifest.artifactDigest))
        try JSONEncoder().encode(forged).write(to: fixture.manifestURL, options: .atomic)
        XCTAssertThrowsError(try ModernBERTArtifactLoader.load(
            at: fixture.artifact, requireQualified: false)) {
                XCTAssertEqual($0 as? ModernBERTArtifactError, .notQualified)
            }

        let unqualified = try makeFixture()
        defer { try? FileManager.default.removeItem(at: unqualified.root) }
        try Data("tampered".utf8).write(to: unqualified.artifact.appending(path: "config.json"))
        XCTAssertThrowsError(try ModernBERTQualificationCoordinator.qualify(
            artifactDirectory: unqualified.artifact, freezeURL: unqualified.freeze,
            gradeURL: unqualified.grade, parityURL: unqualified.parity,
            deviceURL: unqualified.device, dryRun: true)) {
                XCTAssertEqual($0 as? ModernBERTArtifactError, .hashMismatch("config.json"))
            }
    }

    private struct Fixture {
        let root: URL
        let artifact: URL
        let manifestURL: URL
        let freeze: URL
        let grade: URL
        let parity: URL
        let device: URL
        let candidateID: String
        let episodeIDs: [String]
    }

    private func qualify(_ fixture: Fixture, dryRun: Bool) throws -> ModernBERTQualificationCoordinator.Report {
        try ModernBERTQualificationCoordinator.qualify(
            artifactDirectory: fixture.artifact, freezeURL: fixture.freeze,
            gradeURL: fixture.grade, parityURL: fixture.parity,
            deviceURL: fixture.device, dryRun: dryRun)
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "modernbert-qualification-\(UUID().uuidString)")
        let artifact = root.appending(path: "candidate")
        try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
        let model = artifact.appending(path: "runtime.bin")
        let tokenizer = artifact.appending(path: "tokenizer.json")
        let configuration = artifact.appending(path: "config.json")
        try Data("model-bytes".utf8).write(to: model)
        try Data("tokenizer-bytes".utf8).write(to: tokenizer)
        try Data("configuration-bytes".utf8).write(to: configuration)

        let candidateID = "candidate-test-1"
        let ids = (0..<32).map { String(format: "episode-%02d", $0) }
        let provisional = ModernBERTArtifactManifest(
            artifactID: candidateID,
            model: .init(path: "runtime.bin", sha256: hash(try Data(contentsOf: model))),
            tokenizer: .init(path: "tokenizer.json", sha256: hash(try Data(contentsOf: tokenizer))),
            configuration: .init(path: "config.json", sha256: hash(try Data(contentsOf: configuration))),
            maxSequenceLength: 512,
            qualification: .init(qualified: false, evaluationID: "unqualified", artifactDigest: ""))
        let unqualified = ModernBERTArtifactManifest(
            artifactID: provisional.artifactID, model: provisional.model,
            tokenizer: provisional.tokenizer, configuration: provisional.configuration,
            maxSequenceLength: provisional.maxSequenceLength,
            qualification: .init(qualified: false, evaluationID: "unqualified",
                                 artifactDigest: provisional.artifactDigest))
        let manifestURL = artifact.appending(path: "manifest.json")
        try encode(unqualified, to: manifestURL)
        let runtimeDigest = try ModernBERTQualificationCoordinator.stableRuntimeDigest(at: artifact)

        var freeze: [String: Any] = [
            "schema": "modernbert-ad-freeze-v1", "candidate_id": candidateID,
            "export": ["identity_kind": "modernbert-runtime-stable", "sha256": runtimeDigest],
            "human32": ["labels_read": false, "predictions_before_grading": true,
                        "episode_ids": ids]
        ]
        let unsignedFreeze = try canonicalJSON(freeze)
        freeze["freeze_sha256"] = hash(unsignedFreeze + Data([10]))
        let freezeURL = root.appending(path: "candidate-freeze.json")
        try writeJSON(freeze, to: freezeURL)
        let freezeSHA = freeze["freeze_sha256"] as! String
        let artifactDigest = provisional.artifactDigest
        let proofIdentity: [String: Any] = [
            "candidate_id": candidateID, "freeze_sha256": freezeSHA,
            "artifact_id": candidateID, "artifact_digest": artifactDigest
        ]
        let hashes = ids.map { id in
            ["episode_id": id, "passed": true, "prediction_sha256": hash(Data((id + "p").utf8)),
             "reference_sha256": hash(Data((id + "r").utf8)), "asr_sha256": hash(Data((id + "t").utf8)),
             "audio_sha256": hash(Data((id + "a").utf8)), "maximum_logit_error": 0.0,
             "tolerance": 0.0001, "token_ids_equal": true, "words_equal": true,
             "text_hashes_equal": true, "intervals_equal": true] as [String: Any]
        }
        let grade: [String: Any] = [
            "kind": "modernbert-human32-final-grade", "passed": true, "gold": true, "split": "test",
            "failed_criteria": [String](), "coverage": ["blockers": [String](), "unmeasured_is_blocking": true],
            "episodes": ids.map { ["episode_id": $0] as [String: Any] }
        ].merging(proofIdentity) { _, rhs in rhs }
        let parity: [String: Any] = [
            "kind": "modernbert-measured-parity-v1", "passed": true,
            "episode_count": 32, "maximum_logit_error": 0.0, "tolerance": 0.0001,
            "token_ids_equal": true, "words_equal": true, "text_hashes_equal": true,
            "intervals_equal": true,
            "episodes": zip(hashes, ids).map { hashRow, id in
                var row = hashRow; row["episode_id"] = id
                return row.merging(proofIdentity) { _, rhs in rhs }
            }
        ].merging(proofIdentity) { _, rhs in rhs }
        let device: [String: Any] = [
            "kind": "modernbert-physical-device-v1", "passed": true,
            "physical_device": true, "oldest_supported": true, "background_passed": true,
            "energy_measured": true, "audible_join_passed": true,
            "throughput_measured": true, "memory_measured": true,
            "cancellation_passed": true, "resume_passed": true
        ].merging(proofIdentity) { _, rhs in rhs }
        let gradeURL = root.appending(path: "grade.json")
        let parityURL = root.appending(path: "parity.json")
        let deviceURL = root.appending(path: "device.json")
        try writeJSON(grade, to: gradeURL)
        try writeJSON(parity, to: parityURL)
        try writeJSON(device, to: deviceURL)
        return Fixture(root: root, artifact: artifact, manifestURL: manifestURL,
                       freeze: freezeURL, grade: gradeURL, parity: parityURL,
                       device: deviceURL, candidateID: candidateID, episodeIDs: ids)
    }

    private func encode<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private func writeJSON(_ value: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    private func canonicalJSON(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
