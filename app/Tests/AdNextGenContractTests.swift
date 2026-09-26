import AdDetectionCore
import XCTest
@testable import ListenArc

final class AdNextGenContractTests: XCTestCase {
    func testWeakTrainingDoesNotRequireHumanTrainingLabels() throws {
        let fixture = try ArtifactFixture(qualified: true)
        defer { fixture.remove() }
        let artifact = try AdNextGenArtifact(directory: fixture.directory, requireQualified: true)
        XCTAssertTrue(artifact.config.isReleaseEligible)
        XCTAssertEqual(artifact.config.labelBasis, "luna_transcript_reviewed")
        XCTAssertEqual(artifact.config.targetContract, "known-duration-v2")
        XCTAssertFalse(artifact.config.deliveryStyleSupervision)
        let validated = try AdModelReleaseLayout.validateInstalled(at: fixture.directory)
        XCTAssertTrue(validated.isNextGen)
        XCTAssertEqual(validated.descriptor.releaseID, "synthetic-contract-test")
    }

    func testExperimentalExportCannotActivateOrReplaceWorkingRelease() throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        XCTAssertFalse(try AdNextGenArtifact(directory: fixture.directory).config.isReleaseEligible)
        XCTAssertThrowsError(try AdNextGenArtifact(directory: fixture.directory, requireQualified: true))
        let active = fixture.directory.appending(path: "active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        let marker = active.appending(path: "working-release")
        try Data("preserved".utf8).write(to: marker)
        XCTAssertThrowsError(try AdModelReleaseLayout.activate(stagedDirectory: fixture.directory, activeDirectory: active))
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "preserved")
    }

    func testEveryRuntimeComponentIsHashBound() throws {
        for name in ["AdNextGenText.mlpackage/model", "AdNextGenScorer.mlpackage/model", "vocab.txt", "calibration.json", "release-gate.json"] {
            let fixture = try ArtifactFixture(qualified: true)
            defer { fixture.remove() }
            try Data("tampered".utf8).write(to: fixture.directory.appending(path: name))
            XCTAssertThrowsError(try AdNextGenArtifact(directory: fixture.directory), name)
        }
    }

    func testUnknownContractsAndUnimplementedComponentsFailClosed() throws {
        for (key, value) in [("feature_contract", 3 as Any), ("target_contract", "old-occupancy-v1" as Any),
                             ("temporal_backend", "unsupported" as Any)] {
            let fixture = try ArtifactFixture()
            defer { fixture.remove() }
            try fixture.editReport { $0[key] = value }
            XCTAssertThrowsError(try AdNextGenArtifact(directory: fixture.directory))
        }
    }

    func testQualificationMustBelongToThisCheckpoint() throws {
        let fixture = try ArtifactFixture(qualified: true)
        defer { fixture.remove() }
        try fixture.editReport { $0["checkpoint_sha256"] = String(repeating: "f", count: 64) }
        XCTAssertThrowsError(try AdNextGenArtifact(directory: fixture.directory))
    }

    func testRetiredNextGenCannotOverrideLexicalDetection() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let store = AdModelStore(modelsDirectory: fixture.directory, bundledRelease: nil)
        let snapshot = try await store.detectionReleaseSnapshot()
        XCTAssertNil(snapshot.adapter)
        XCTAssertNil(snapshot.nextGenAdapter)
        XCTAssertTrue(snapshot.identity.hasPrefix("lexical-only-"))
        // Retiring a model must not modify or delete the user's imported files.
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.directory.appending(path: "export-report.json").path))
    }

    func testSelfConsistentInvalidCoreMLCannotReplaceActiveRelease() async throws {
        let fixture = try ArtifactFixture(qualified: true)
        let active = FileManager.default.temporaryDirectory.appending(path: "nextgen-active-\(UUID().uuidString)")
        defer { fixture.remove(); try? FileManager.default.removeItem(at: active) }
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        let marker = active.appending(path: "existing-release")
        try Data("preserved".utf8).write(to: marker)
        let store = AdModelStore(modelsDirectory: active, bundledRelease: nil)
        do {
            try await store.activateRelease(from: fixture.directory)
            XCTFail("Matching metadata cannot make invalid Core ML usable")
        } catch { }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "preserved")
        XCTAssertFalse(FileManager.default.fileExists(atPath: active.appending(path: "export-report.json").path))
    }

    func testDisabledVerificationPolicyCannotAccidentallyEnableRepairs() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let policy = try decoder.decode(NextGenExportReport.VerificationPolicy.self,
            from: Data(#"{"enabled":false,"max_iterations":2,"repair_threshold":0.78}"#.utf8))
        XCTAssertFalse(policy.enabled)
        XCTAssertEqual(policy.maxIterations, 0)
    }

    func testDecoderPolicyDriftInvalidatesQualification() throws {
        let fixture = try ArtifactFixture(qualified: true)
        defer { fixture.remove() }
        try fixture.editReport { report in
            var policy = report["decoder_policy"] as! [String: Any]
            policy["minimum_skip_confidence"] = 0.01
            report["decoder_policy"] = policy
        }
        XCTAssertThrowsError(try AdNextGenArtifact(directory: fixture.directory))
    }

    func testMissingOrFailedGateCannotBePromoted() throws {
        for qualified in [false, true] {
            let fixture = try ArtifactFixture(qualified: qualified)
            defer { fixture.remove() }
            try fixture.editReport { report in
                report["release_eligible"] = true
                report["experimental"] = false
                if qualified { report.removeValue(forKey: "target_contract") }
            }
            XCTAssertThrowsError(try AdNextGenArtifact(directory: fixture.directory, requireQualified: true))
        }
    }

    func testUnsupportedStylesMoveMassToUnknownAndPreserveSupportedCategories() {
        let config = weakConfig(heads: ["types"])
        let scores = NextGenOutputContract.typeScores([
            "paid_host_read": 0.25, "paid_produced": 0.20, "dynamic_inserted": 0.10,
            "sponsorship_acknowledgment": 0.10, "network_promo": 0.10,
            "self_promo": 0.10, "quoted_ad": 0.10, "unknown": 0.05], config: config)
        XCTAssertEqual(scores["unknown"] ?? 0, 0.70, accuracy: 1e-12)
        XCTAssertEqual(scores["network_promo"], 0.10)
        XCTAssertEqual(scores["self_promo"], 0.10)
        XCTAssertEqual(scores["quoted_ad"], 0.10)
        XCTAssertNil(scores["paid_host_read"])
        XCTAssertEqual(scores.values.reduce(0, +), 1, accuracy: 1e-12)
    }

    func testDisabledTypeEntityAndBridgeHeadsAreNeutral() {
        let raw = AdNextGenModelPrediction(units: [],
            local: [.init(adness: 0.9, adType: .paidHostRead, sponsor: "invented", entityScores: ["entity": 0.99])],
            temporal: [.init(adness: 0.9, bridge: 0.99, typeScores: ["paid_produced": 1], entityScores: ["entity": 1])],
            version: "test", calibrated: true)
        let masked = NextGenOutputContract.apply(raw, config: weakConfig())
        XCTAssertEqual(masked.local[0].adType, .unknown)
        XCTAssertNil(masked.local[0].sponsor)
        XCTAssertEqual(masked.local[0].typeScores, ["unknown": 1])
        XCTAssertTrue(masked.local[0].entityScores.isEmpty)
        XCTAssertTrue(masked.temporal[0].entityScores.isEmpty)
        XCTAssertEqual(masked.temporal[0].typeScores, ["unknown": 1])
        XCTAssertEqual(masked.temporal[0].bridge, 0)
    }

    func testCancellationPrecedesAudioIO() async {
        let config = weakConfig()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AdNextGenPipeline.detect(transcript: [], episodeDuration: 30,
                audioURL: URL(fileURLWithPath: "/missing"), adapter: ContractAdapter(config: config),
                allowExperimental: true)
        }
        do { _ = try await task.value; XCTFail("Cancelled detection must not return cuts") }
        catch is CancellationError { }
        catch { XCTFail("Expected cancellation before IO, got \(error)") }
    }

    func testInvalidDensePredictionsFailBeforeDecode() throws {
        let unit = NextGenEvidenceUnit(index: 0, start: 0, end: 3, text: "test",
                                       audio: ["missing": 0, "feature_version": 1])
        let adapter = ContractAdapter(config: weakConfig())
        for probability in [Double.nan, Double.infinity, -0.01, 1.01] {
            let prediction = AdNextGenModelPrediction(units: [unit], local: [.init(adness: probability)],
                temporal: [.init(adness: 0.5)], version: adapter.version, calibrated: true)
            XCTAssertThrowsError(try AdNextGenPipeline.validate(prediction: prediction, units: [unit], adapter: adapter))
        }
        let missingTemporal = AdNextGenModelPrediction(units: [unit], local: [.init(adness: 0.5)], temporal: [],
                                                       version: adapter.version, calibrated: true)
        XCTAssertThrowsError(try AdNextGenPipeline.validate(prediction: missingTemporal, units: [unit], adapter: adapter))
    }

    func testVirtualJoinCannotSupportRepairAcrossRemovedAudio() {
        let units = [NextGenEvidenceUnit(index: 0, start: 0, end: 3, text: "left"),
                     NextGenEvidenceUnit(index: 1, start: 9, end: 12, text: "right")]
        XCTAssertFalse(AdNextGenPipeline.supports(.init(start: 1, end: 10), units: units))
        XCTAssertTrue(AdNextGenPipeline.supports(.init(start: 9, end: 12), units: units))
    }

    private func weakConfig(heads: Set<String> = []) -> AdNextGenModelConfig {
        .init(modelVersion: "test", labelBasis: "luna_transcript_reviewed",
              targetContract: "known-duration-v2", supportedHeads: AdNextGenModelConfig.baselineHeads.union(heads))
    }
}

private struct ContractAdapter: AdNextGenModelAdapter {
    let config: AdNextGenModelConfig
    var version: String { config.modelVersion }
    var isCalibrated: Bool { true }
    func prediction(for units: [NextGenEvidenceUnit], episodeDuration: Double,
                    progress: (@Sendable (Double) -> Void)?) async throws -> AdNextGenModelPrediction {
        XCTFail("This test must not reach inference")
        throw AdNextGenModelAdapterError.invalidEvidenceLengths
    }
}

/// Synthetic metadata, never a runnable or qualified model. Core ML usability
/// checks remain mandatory in AdModelStore before real activation.
private struct ArtifactFixture {
    let directory: URL

    init(qualified: Bool = false, memory: MemoryArtifactFixture? = nil) throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "nextgen-contract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["AdNextGenText.mlpackage", "AdNextGenScorer.mlpackage"] {
            let url = directory.appending(path: name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("not-a-model".utf8).write(to: url.appending(path: "model"))
        }
        try Data("[PAD]\n[UNK]\n[CLS]\n[SEP]\n".utf8).write(to: directory.appending(path: "vocab.txt"))
        let names = ["local.adness", "local.paidness", "local.skipability", "local.ad_start", "local.ad_end",
                     "temporal.adness", "temporal.paidness", "temporal.skipability", "temporal.ad_start", "temporal.ad_end"]
        let maps = Dictionary(uniqueKeysWithValues: names.map { ($0, ["method": "platt", "slope": 1, "intercept": 0] as [String: Any]) })
        try Self.write(["maps": maps], to: directory.appending(path: "calibration.json"))
        var assets = try Dictionary(uniqueKeysWithValues: ["vocab.txt", "calibration.json"].map {
            ($0, try AdModelReleaseLayout.contentSHA256(directory.appending(path: $0)))
        })
        if let memory {
            for name in [AdNextGenRuntimeMemory.manifestName, AdNextGenRuntimeMemory.priorsName,
                         AdNextGenRuntimeMemory.runtimeRetrievalName] {
                let source = memory.directory.appending(path: name)
                let destination = directory.appending(path: name)
                try Data(contentsOf: source).write(to: destination)
                assets[name] = try AdModelReleaseLayout.contentSHA256(destination)
            }
        }
        let checkpoint = String(repeating: "a", count: 64), backbone = String(repeating: "b", count: 64)
        let policyEncoder = JSONEncoder()
        policyEncoder.keyEncodingStrategy = .convertToSnakeCase
        let decoderPolicy = try JSONSerialization.jsonObject(with: policyEncoder.encode(NextGenHSMMDecoder.Policy()))
        if qualified {
            let gate: [String: Any] = ["schema": 1, "kind": "nextgen_release_gate", "release_eligible": true,
                "safe_to_promote": true, "release_blockers": [],
                "qualification": ["device_qualification_complete": true, "simulator_ready": true, "physical_device_ready": true],
                "artifact_manifest": ["model_version": "synthetic-contract-test", "checkpoint_sha256": checkpoint,
                    "backbone_fingerprint": backbone, "calibration_sha256": assets["calibration.json"]!,
                    "context_seconds_each_side": 60, "decoder_policy": decoderPolicy, "boundary_policy": [:],
                    "verification_policy": ["max_iterations": 0, "repair_threshold": 0.78],
                    "feature_contract": 2, "target_contract": "known-duration-v2", "delivery_style_supervision": false,
                    "supported_heads": Array(AdNextGenModelConfig.baselineHeads).sorted(), "evaluation_passed": true,
                    "evaluation_manifest_sha256": String(repeating: "c", count: 64),
                    "evaluation_label_basis": "single_reviewer_audio_reviewed"]]
            try Self.write(gate, to: directory.appending(path: "release-gate.json"))
            assets["release-gate.json"] = try AdModelReleaseLayout.contentSHA256(directory.appending(path: "release-gate.json"))
        }
        let packages = try Dictionary(uniqueKeysWithValues: ["AdNextGenText.mlpackage", "AdNextGenScorer.mlpackage"].map {
            ($0, try CoreMLAdNextGenModelAdapter.packageSHA256(directory.appending(path: $0)))
        })
        let report: [String: Any] = ["schema": 2, "model_version": "synthetic-contract-test", "experimental": !qualified,
            "installed": false, "release_eligible": qualified, "label_basis": "luna_transcript_reviewed",
            "context_seconds_each_side": 60, "temporal_backend": "tcn", "feature_contract": 2,
            "text_encoder_contract": "center-masked-context-v2", "temporal_skipability": true,
            "target_contract": "known-duration-v2", "delivery_style_supervision": false,
            "supported_heads": Array(AdNextGenModelConfig.baselineHeads).sorted(),
            "checkpoint_sha256": checkpoint, "backbone_fingerprint": backbone,
            "asset_sha256": assets, "package_sha256": packages,
            "outputs": CoreMLAdNextGenModelAdapter.outputNames, "decoder_policy": decoderPolicy, "boundary_policy": [:],
            "verification_policy": ["max_iterations": 0, "repair_threshold": 0.78]]
        try Self.write(report, to: directory.appending(path: AdNextGenArtifact.reportName))
        try Self.write(["schemaVersion": 1, "policyVersion": "fixture"], to: directory.appending(path: "engine-policy.json"))
        // Use the actual baseline policy so this test exercises the same validator.
        let policy = try XCTUnwrap(Bundle.main.url(forResource: "engine-policy", withExtension: "json", subdirectory: "AdModel")
            ?? Bundle.main.url(forResource: "engine-policy", withExtension: "json"))
        try Data(contentsOf: policy).write(to: directory.appending(path: "engine-policy.json"))
        let descriptor = AdModelReleaseDescriptor(schemaVersion: 1, releaseID: "synthetic-contract-test",
            modelSHA256: try AdModelReleaseLayout.contentSHA256(directory.appending(path: "AdNextGenScorer.mlpackage")),
            configSHA256: try AdModelReleaseLayout.contentSHA256(directory.appending(path: AdNextGenArtifact.reportName)),
            vocabularySHA256: assets["vocab.txt"]!,
            policySHA256: try AdModelReleaseLayout.contentSHA256(directory.appending(path: "engine-policy.json")))
        try JSONEncoder().encode(descriptor).write(to: directory.appending(path: "release.json"))
    }

    func editReport(_ edit: (inout [String: Any]) -> Void) throws {
        let url = directory.appending(path: AdNextGenArtifact.reportName)
        var report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        edit(&report)
        try Self.write(report, to: url)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    private static func write(_ object: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
    }
}

final class AdNextGenMemoryTests: XCTestCase {
    func testCanonicalHashMatchesPythonForUnicodeAndFloatLexemes() throws {
        let json = Data("{\"truth\":false,\"text\":\"caf\\u00e9\",\"n\":30.0}".utf8)
        XCTAssertEqual(try AdNextGenRuntimeMemory.canonicalSHA256(json),
                       "980fc598e344e4809c1a6702ab3c65973206d1f5b9a8cb57a8e76c8bb6ef066a")
    }

    func testValidHashBoundMemoryLoadsAndFallsBackToGlobalPrior() throws {
        let fixture = try MemoryArtifactFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let memory = try XCTUnwrap(AdNextGenRuntimeMemory.loadIfPresent(
            from: fixture.directory, declaredAssetHashes: fixture.assetHashes))

        XCTAssertEqual(memory.manifestSHA256, fixture.manifestHash)
        XCTAssertEqual(memory.priorScope(show: "A new show", network: nil), "global")
        let near = memory.structuralPriorHint(start: 30, end: 60, ordinal: 1,
            episodeDuration: 120, context: .init(show: "A new show"))
        let far = memory.structuralPriorHint(start: 90, end: 120, ordinal: 1,
            episodeDuration: 120, context: .init(show: "A new show"))
        XCTAssertGreaterThan(near, far)
    }

    func testExportReportBindsAndLoadsOptionalMemoryAsOneArtifact() throws {
        let memoryFixture = try MemoryArtifactFixture()
        defer { try? FileManager.default.removeItem(at: memoryFixture.directory) }
        let artifactFixture = try ArtifactFixture(memory: memoryFixture)
        defer { artifactFixture.remove() }

        let artifact = try AdNextGenArtifact(directory: artifactFixture.directory)
        let memory = try XCTUnwrap(artifact.runtimeMemory)
        XCTAssertEqual(memory.manifestSHA256, memoryFixture.manifestHash)
        XCTAssertEqual(artifact.config.priorSHA256, memory.priorSHA256)
        XCTAssertEqual(artifact.config.retrievalSHA256, memory.retrievalSHA256)
    }

    func testInvalidExactAssetHashFailsClosed() throws {
        let fixture = try MemoryArtifactFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let url = fixture.directory.appending(path: AdNextGenRuntimeMemory.priorsName)
        let original = try String(contentsOf: url, encoding: .utf8)
        try Data(original.replacingOccurrences(of: "30.0", with: "31.0").utf8).write(to: url)

        XCTAssertThrowsError(try AdNextGenRuntimeMemory.loadIfPresent(
            from: fixture.directory, declaredAssetHashes: fixture.assetHashes)) { error in
                XCTAssertEqual(error as? AdNextGenMemoryError, .hashMismatch)
            }
    }

    func testPayloadHashFailsEvenWhenChangedFileBytesAreRebound() throws {
        let fixture = try MemoryArtifactFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let priorURL = fixture.directory.appending(path: AdNextGenRuntimeMemory.priorsName)
        let original = try String(contentsOf: priorURL, encoding: .utf8)
        try Data(original.replacingOccurrences(of: "30.0", with: "31.0").utf8).write(to: priorURL)
        var hashes = fixture.assetHashes
        hashes[AdNextGenRuntimeMemory.priorsName] = try AdModelReleaseLayout.contentSHA256(priorURL)

        XCTAssertThrowsError(try AdNextGenRuntimeMemory.loadIfPresent(
            from: fixture.directory, declaredAssetHashes: hashes)) { error in
                XCTAssertEqual(error as? AdNextGenMemoryError, .hashMismatch)
            }
    }

    func testRuntimeProjectionRejectsSponsorFieldsEvenWhenHashesAreRebound() throws {
        let fixture = try MemoryArtifactFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let runtimeURL = fixture.directory.appending(path: AdNextGenRuntimeMemory.runtimeRetrievalName)
        var runtime = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: runtimeURL))
            as? [String: Any])
        var records = try XCTUnwrap(runtime["records"] as? [[String: Any]])
        records[0]["sponsor"] = "must not enter runtime"
        runtime["records"] = records
        let runtimeBytes = try JSONSerialization.data(withJSONObject: runtime, options: [.sortedKeys])
        try runtimeBytes.write(to: runtimeURL)

        let manifestURL = fixture.directory.appending(path: AdNextGenRuntimeMemory.manifestName)
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL))
            as? [String: Any])
        manifest["runtime_retrieval_sha256"] = try AdNextGenRuntimeMemory.canonicalSHA256(runtimeBytes)
        manifest.removeValue(forKey: "manifest_sha256")
        let unsignedManifest = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        manifest["manifest_sha256"] = try AdNextGenRuntimeMemory.canonicalSHA256(unsignedManifest)
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: manifestURL)

        var hashes = fixture.assetHashes
        hashes[AdNextGenRuntimeMemory.runtimeRetrievalName] = try AdModelReleaseLayout.contentSHA256(runtimeURL)
        hashes[AdNextGenRuntimeMemory.manifestName] = try AdModelReleaseLayout.contentSHA256(manifestURL)
        XCTAssertThrowsError(try AdNextGenRuntimeMemory.loadIfPresent(
            from: fixture.directory, declaredAssetHashes: hashes)) { error in
                XCTAssertEqual(error as? AdNextGenMemoryError, .invalidContract)
            }
    }

    func testMissingOptionalMemoryPreservesBaseline() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "nextgen-no-memory-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertNil(try AdNextGenRuntimeMemory.loadIfPresent(from: directory, declaredAssetHashes: [:]))
    }

    func testRealWeakMemoryBundleLoadsWhenExplicitlyConfigured() throws {
        guard let path = ProcessInfo.processInfo.environment["AD_NEXTGEN_RUNTIME_MEMORY_BUNDLE"],
              !path.isEmpty else {
            throw XCTSkip("Set AD_NEXTGEN_RUNTIME_MEMORY_BUNDLE to the generated real Luna memory bundle")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let fullRetrieval = directory.appending(path: "retrieval.json")
        let fullSize = try fullRetrieval.resourceValues(forKeys: [.fileSizeKey]).fileSize
        XCTAssertGreaterThan(fullSize ?? 0, 32 * 1024 * 1024,
            "The real research retrieval should exercise the former 32 MiB failure")
        let names = [AdNextGenRuntimeMemory.manifestName, AdNextGenRuntimeMemory.priorsName,
            AdNextGenRuntimeMemory.runtimeRetrievalName]
        var hashes = [String: String]()
        for name in names {
            hashes[name] = try AdModelReleaseLayout.contentSHA256(directory.appending(path: name))
        }
        let compactSize = try directory.appending(path: AdNextGenRuntimeMemory.runtimeRetrievalName)
            .resourceValues(forKeys: [.fileSizeKey]).fileSize
        XCTAssertLessThan(compactSize ?? .max, 8 * 1024 * 1024)
        let memory = try XCTUnwrap(AdNextGenRuntimeMemory.loadIfPresent(
            from: directory, declaredAssetHashes: hashes))
        XCTAssertTrue(["show", "network", "global"].contains(
            memory.priorScope(show: "Pardon My Take", network: nil)))
        XCTAssertEqual(memory.retrievalSHA256, try XCTUnwrap(
            (JSONSerialization.jsonObject(with: Data(contentsOf: directory.appending(path:
                AdNextGenRuntimeMemory.manifestName))) as? [String: Any])?["runtime_retrieval_sha256"] as? String))
    }

    func testWeakTranscriptRepeatOnlyAddsCappedScoreAndNeverIdentityOrStyle() throws {
        let fixture = try MemoryArtifactFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let memory = try XCTUnwrap(AdNextGenRuntimeMemory.loadIfPresent(
            from: fixture.directory, declaredAssetHashes: fixture.assetHashes))
        let units = [
            NextGenEvidenceUnit(index: 0, start: 0, end: 10, text: "This episode is sponsored by"),
            NextGenEvidenceUnit(index: 1, start: 10, end: 20, text: "Acme. Keep listening for the show."),
        ]
        let raw = AdNextGenModelPrediction(units: units,
            local: units.map { _ in .init(adness: 0.2, adType: .paidProduced, sponsor: "invented",
                repeatMatch: 0, typeScores: ["paid_produced": 0.99], entityScores: ["Acme": 1]) },
            temporal: units.map { _ in .init(adness: 0.2, typeScores: ["paid_produced": 1],
                entityScores: ["Acme": 1]) }, version: "test", calibrated: true)

        let config = AdNextGenModelConfig(modelVersion: "test", labelBasis: "luna_transcript_reviewed")
        let masked = NextGenOutputContract.apply(raw, config: config)
        let result = memory.applyingSoftRepeatEvidence(to: masked,
            context: .init(show: "Test Show", feed: "https://example.test/feed"))
        XCTAssertTrue(result.local.allSatisfy { $0.repeatMatch > 0.5 && $0.repeatMatch <= 0.70 })
        XCTAssertTrue(result.local.allSatisfy { $0.adness == 0.2 && $0.adType == .unknown && $0.sponsor == nil })
        XCTAssertTrue(result.local.allSatisfy { $0.typeScores == ["unknown": 1] && $0.entityScores.isEmpty })
        XCTAssertTrue(result.temporal.allSatisfy { $0.typeScores == ["unknown": 1] && $0.entityScores.isEmpty })
    }
}

private struct MemoryArtifactFixture {
    let directory: URL
    let assetHashes: [String: String]
    let manifestHash: String

    init() throws {
        let outputDirectory = FileManager.default.temporaryDirectory.appending(path: "nextgen-memory-\(UUID())")
        directory = outputDirectory
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let prior = #"""
        {
          "schema": 1,
          "minimum_show_observations": 3,
          "decay": 0.98,
          "shows": {},
          "networks": {},
          "global": {"positions": {"1": [0.25]}, "durations": [30.0], "creative_counts": [1], "phrases": {}, "jingles": {}, "intro_end_positions": [], "outro_start_positions": []},
          "show_counts": {},
          "network_counts": {},
          "memory": {
            "views_manifest_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "view": "text_repeat_isolated_training",
            "human_test_manifest_sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "source_scope": "new_corpus_luna_train_only",
            "label_basis": "transcript_model_reviewed_weak",
            "enabled_by_build": false,
            "ablation_required": true,
            "rights_clearance_established": false,
            "observations": [{"observation": {"confirmed": false}, "label_basis": "transcript_model_reviewed_weak", "break_truth": false, "creative_count_basis": "authored_span_candidates_not_reviewed_creative_identities"}],
            "sources": [{"source": "luna", "split": "train", "label_basis": "transcript_model_reviewed_weak", "audio_reviewed": false}],
            "break_truth": false,
            "count_basis": "distinct_episodes_with_observations"
          }
        }
        """#.data(using: .utf8)!
        let sourceRetrieval = #"""
        {
          "schema": 1,
          "records": [{"creative_id": "weak-creative-1", "text": "This episode is sponsored by Acme keep listening for the show", "ad_type": "sponsorship", "sponsor": "must never surface", "show": "Test Show", "feed": "https://example.test/feed", "audio_fingerprint": [0, 1, -1, 0], "source_asset_hash": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc", "start": 100.0, "end": 130.0, "confirmed": false, "label_basis": "transcript_model_reviewed_weak", "source_annotation_sha256": "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"}],
          "memory": {
            "views_manifest_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "view": "text_repeat_isolated_training",
            "human_test_manifest_sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "source_scope": "new_corpus_luna_train_only",
            "label_basis": "transcript_model_reviewed_weak",
            "enabled_by_build": false,
            "ablation_required": true,
            "rights_clearance_established": false,
            "creatives": [{"creative_id": "weak-creative-1", "audio_type_confirmed": false, "audio_identity_confirmed": false, "deterministic_reuse_allowed": false, "boundary_basis": "weak_row_aligned_transcript_only"}],
            "deterministic_reuse_allowed": false,
            "audio_identity_confirmed": false
          }
        }
        """#.data(using: .utf8)!
        let priorHash = try AdNextGenRuntimeMemory.canonicalSHA256(prior)
        let retrievalHash = try AdNextGenRuntimeMemory.canonicalSHA256(sourceRetrieval)
        let runtimeRetrieval = #"""
        {
          "schema": 1,
          "kind": "weak_soft_repeat_runtime_projection",
          "source_retrieval_sha256": "\#(retrievalHash)",
          "memory": {
            "views_manifest_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "view": "text_repeat_isolated_training",
            "human_test_manifest_sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "source_scope": "new_corpus_luna_train_only",
            "label_basis": "transcript_model_reviewed_weak",
            "enabled_by_build": false,
            "ablation_required": true,
            "rights_clearance_established": false,
            "deterministic_reuse_allowed": false,
            "audio_identity_confirmed": false
          },
          "records": [{"text":"This episode is sponsored by Acme keep listening for the show","show":"Test Show","feed":"https://example.test/feed","audio_fingerprint":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],"confirmed":false,"label_basis":"transcript_model_reviewed_weak"}]
        }
        """#.data(using: .utf8)!
        let runtimeRetrievalHash = try AdNextGenRuntimeMemory.canonicalSHA256(runtimeRetrieval)
        let unsignedManifest = """
        {"schema":1,"kind":"new_corpus_memory","source_scope":"new_corpus_luna_train_only","label_basis":"transcript_model_reviewed_weak","view":"text_repeat_isolated_training","views_manifest_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","human_test_manifest_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","enabled_by_build":false,"ablation_required":true,"rights_clearance_established":false,"prior_sha256":"\(priorHash)","retrieval_sha256":"\(retrievalHash)","runtime_retrieval_sha256":"\(runtimeRetrievalHash)"}
        """
        manifestHash = try AdNextGenRuntimeMemory.canonicalSHA256(Data(unsignedManifest.utf8))
        let manifest = unsignedManifest.dropLast() + ",\"manifest_sha256\":\"\(manifestHash)\"}"

        try prior.write(to: outputDirectory.appending(path: AdNextGenRuntimeMemory.priorsName))
        try runtimeRetrieval.write(to: outputDirectory.appending(path: AdNextGenRuntimeMemory.runtimeRetrievalName))
        try Data(manifest.utf8).write(to: outputDirectory.appending(path: AdNextGenRuntimeMemory.manifestName))
        assetHashes = try Dictionary(uniqueKeysWithValues: [AdNextGenRuntimeMemory.priorsName,
            AdNextGenRuntimeMemory.runtimeRetrievalName, AdNextGenRuntimeMemory.manifestName].map { name in
                (name, try AdModelReleaseLayout.contentSHA256(outputDirectory.appending(path: name)))
            })
    }
}
