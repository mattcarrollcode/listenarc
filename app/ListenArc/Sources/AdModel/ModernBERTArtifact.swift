import CoreFoundation
import CryptoKit
import Foundation

/// A generic, content-addressed ModernBERT runtime artifact. `model` is
/// intentionally a format-neutral binding: no CoreML model is assumed or
/// bundled by this contract.
struct ModernBERTArtifactManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let runtimeIdentifier = "modernbert"

    struct BoundFile: Codable, Equatable, Sendable {
        let path: String
        let sha256: String

        init(path: String, sha256: String) {
            self.path = path
            self.sha256 = sha256
        }
    }

    struct Qualification: Codable, Equatable, Sendable {
        struct ReceiptProof: Codable, Equatable, Sendable {
            let kind: String
            let sha256: String
            let candidateID: String
            let freezeSHA256: String
            let artifactID: String
            let artifactDigest: String
            let passed: Bool
        }

        struct GradeProof: Codable, Equatable, Sendable {
            let receipt: ReceiptProof
            let episodeCount: Int
            let failedCriteria: [String]
            let coverageBlockers: [String]
        }

        struct ParityProof: Codable, Equatable, Sendable {
            let receipt: ReceiptProof
            let episodeCount: Int
            let maximumLogitError: Double
            let tolerance: Double
            let tokenIDsEqual: Bool
            let wordsEqual: Bool
            let textHashesEqual: Bool
            let intervalsEqual: Bool
        }

        struct DeviceProof: Codable, Equatable, Sendable {
            let receipt: ReceiptProof
            let physicalDevice: Bool
            let oldestSupported: Bool
            let backgroundPassed: Bool
            let energyMeasured: Bool
            let audibleJoinPassed: Bool
            let throughputMeasured: Bool
            let memoryMeasured: Bool
            let cancellationPassed: Bool
            let resumePassed: Bool
        }

        struct Evidence: Codable, Equatable, Sendable {
            let candidateID: String
            let freezeSHA256: String
            let freezeFileSHA256: String
            let artifactID: String
            let artifactDigest: String
            let grade: GradeProof
            let parity: ParityProof
            let device: DeviceProof
            let resourceHashes: [String: String]

            func isComplete(for manifest: ModernBERTArtifactManifest) -> Bool {
                let digest = manifest.artifactDigest
                let receipts = [grade.receipt, parity.receipt, device.receipt]
                let identitiesMatch = candidateID == manifest.artifactID && artifactID == manifest.artifactID &&
                    artifactDigest == digest && receipts.allSatisfy {
                        $0.candidateID == candidateID && $0.freezeSHA256 == freezeSHA256 &&
                            $0.artifactID == artifactID && $0.artifactDigest == digest && $0.passed
                    }
                let hashes = [freezeSHA256, freezeFileSHA256, grade.receipt.sha256,
                              parity.receipt.sha256, device.receipt.sha256,
                              manifest.model.sha256, manifest.tokenizer.sha256,
                              manifest.configuration.sha256]
                let resourcesMatch = resourceHashes == [
                    manifest.model.path: manifest.model.sha256,
                    manifest.tokenizer.path: manifest.tokenizer.sha256,
                    manifest.configuration.path: manifest.configuration.sha256
                ]
                return identitiesMatch && hashes.allSatisfy(ModernBERTArtifactLoader.isSHA256) &&
                    grade.receipt.kind == "modernbert-human32-final-grade" &&
                    grade.episodeCount == 32 && grade.failedCriteria.isEmpty && grade.coverageBlockers.isEmpty &&
                    parity.receipt.kind == "modernbert-measured-parity-v1" && parity.episodeCount == 32 &&
                    parity.maximumLogitError.isFinite && parity.tolerance.isFinite && parity.tolerance >= 0 &&
                    parity.maximumLogitError <= parity.tolerance && parity.tokenIDsEqual &&
                    parity.wordsEqual && parity.textHashesEqual && parity.intervalsEqual &&
                    device.receipt.kind == "modernbert-physical-device-v1" &&
                    device.physicalDevice && device.oldestSupported && device.backgroundPassed &&
                    device.energyMeasured && device.audibleJoinPassed && device.throughputMeasured &&
                    device.memoryMeasured && device.cancellationPassed && device.resumePassed && resourcesMatch
            }
        }

        let qualified: Bool
        let evaluationID: String
        /// Digest of the manifest's model/runtime contract and all bound file
        /// hashes. This prevents a qualification bit being copied to another
        /// artifact or tokenizer/configuration.
        let artifactDigest: String
        let evidence: Evidence?

        init(qualified: Bool, evaluationID: String, artifactDigest: String,
             evidence: Evidence? = nil) {
            self.qualified = qualified
            self.evaluationID = evaluationID
            self.artifactDigest = artifactDigest
            self.evidence = evidence
        }
    }

    let schemaVersion: Int
    let artifactID: String
    let runtime: String
    let model: BoundFile
    let tokenizer: BoundFile
    let configuration: BoundFile
    let maxSequenceLength: Int
    let qualification: Qualification

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        artifactID: String,
        runtime: String = Self.runtimeIdentifier,
        model: BoundFile,
        tokenizer: BoundFile,
        configuration: BoundFile,
        maxSequenceLength: Int,
        qualification: Qualification
    ) {
        self.schemaVersion = schemaVersion
        self.artifactID = artifactID
        self.runtime = runtime
        self.model = model
        self.tokenizer = tokenizer
        self.configuration = configuration
        self.maxSequenceLength = maxSequenceLength
        self.qualification = qualification
    }

    /// The digest that a release qualification must bind. It excludes the
    /// qualification object itself so an evaluator can write its result after
    /// the artifact contract has been assembled.
    var artifactDigest: String {
        var data = Data()
        func append(_ value: String) {
            data.append(Data(value.utf8))
            data.append(0)
        }
        append(String(schemaVersion))
        append(artifactID)
        append(runtime)
        append(model.path)
        append(model.sha256)
        append(tokenizer.path)
        append(tokenizer.sha256)
        append(configuration.path)
        append(configuration.sha256)
        append(String(maxSequenceLength))
        return SHA256.hash(data: data).hexString
    }

    var isReleaseEligible: Bool {
        schemaVersion == Self.currentSchemaVersion &&
            runtime == Self.runtimeIdentifier &&
            qualification.qualified &&
            !qualification.evaluationID.isEmpty &&
            qualification.artifactDigest == artifactDigest &&
            qualification.evidence?.isComplete(for: self) == true
    }
}

struct ModernBERTValidatedArtifact: Equatable, Sendable {
    let manifest: ModernBERTArtifactManifest
    let directory: URL
    let modelURL: URL
    let tokenizerURL: URL
    let configurationURL: URL
    let identity: String
    /// Unqualified, but explicitly approved by the owner for TestFlight and
    /// debug builds (`ModernBERTPreviewApproval`). Never true in App Store builds.
    var isPreviewApproved: Bool = false

    var isReleaseEligible: Bool { manifest.isReleaseEligible }
    var isSelectable: Bool { isReleaseEligible || isPreviewApproved }
}

/// Owner approval to run one specific UNQUALIFIED artifact in TestFlight and
/// debug builds only. It is bound to the manifest's artifact digest, lives
/// beside (not inside) the manifest, and never marks the artifact qualified.
struct ModernBERTPreviewApproval: Codable, Equatable, Sendable {
    static let fileName = "preview-approval.json"
    static let scope = "testflight-and-debug"

    let schemaVersion: Int
    let artifactDigest: String
    let approvedBy: String
    let reason: String
    let approvedUTC: String
    let scope: String

    func approves(_ manifest: ModernBERTArtifactManifest) -> Bool {
        schemaVersion == 1 && scope == Self.scope && !approvedBy.isEmpty &&
            artifactDigest == manifest.artifactDigest
    }

    /// App Store builds ignore preview approvals.
    static var buildAllowsPreview: Bool {
        #if DEBUG
        return true
        #else
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        #endif
    }
}

enum ModernBERTArtifactError: Error, Equatable, Sendable {
    case missingManifest
    case invalidManifest
    case unsupportedSchema(Int)
    case unsupportedRuntime(String)
    case invalidPath(String)
    case missingResource(String)
    case invalidHash(String)
    case hashMismatch(String)
    case notQualified
}

/// Validates all bytes needed by a future runtime before exposing any model
/// URL. This is deliberately a loader for a generic artifact, not a CoreML
/// loader; a valid artifact still needs a runtime adapter before selection.
enum ModernBERTArtifactLoader {
    static func load(
        at directory: URL,
        requireQualified: Bool = true,
        allowPreview: Bool = ModernBERTPreviewApproval.buildAllowsPreview,
        fileManager: FileManager = .default
    ) throws -> ModernBERTValidatedArtifact {
        let root = directory.standardizedFileURL
        let manifestURL = root.appending(path: "manifest.json")
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            throw ModernBERTArtifactError.missingManifest
        }
        let manifest: ModernBERTArtifactManifest
        do {
            manifest = try JSONDecoder().decode(
                ModernBERTArtifactManifest.self, from: Data(contentsOf: manifestURL))
        } catch {
            throw ModernBERTArtifactError.invalidManifest
        }
        guard manifest.schemaVersion == ModernBERTArtifactManifest.currentSchemaVersion else {
            throw ModernBERTArtifactError.unsupportedSchema(manifest.schemaVersion)
        }
        guard manifest.runtime == ModernBERTArtifactManifest.runtimeIdentifier else {
            throw ModernBERTArtifactError.unsupportedRuntime(manifest.runtime)
        }
        guard !manifest.artifactID.isEmpty,
              (1...4096).contains(manifest.maxSequenceLength) else {
            throw ModernBERTArtifactError.invalidManifest
        }
        guard manifest.model.sha256 == manifest.model.sha256.lowercased(),
              manifest.tokenizer.sha256 == manifest.tokenizer.sha256.lowercased(),
              manifest.configuration.sha256 == manifest.configuration.sha256.lowercased(),
              [manifest.model.sha256, manifest.tokenizer.sha256,
               manifest.configuration.sha256].allSatisfy({ $0.count == 64 && isHex($0) }) else {
            throw ModernBERTArtifactError.invalidManifest
        }

        let modelURL = try safeURL(for: manifest.model.path, under: root)
        let tokenizerURL = try safeURL(for: manifest.tokenizer.path, under: root)
        let configurationURL = try safeURL(for: manifest.configuration.path, under: root)
        try verifyResource(modelURL, expected: manifest.model.sha256,
                           label: manifest.model.path, requireRegularFile: false,
                           fileManager: fileManager)
        try verifyResource(tokenizerURL, expected: manifest.tokenizer.sha256,
                           label: manifest.tokenizer.path, requireRegularFile: true,
                           fileManager: fileManager)
        try verifyResource(configurationURL, expected: manifest.configuration.sha256,
                           label: manifest.configuration.path, requireRegularFile: true,
                           fileManager: fileManager)
        guard manifest.tokenizer.path != manifest.configuration.path,
              manifest.model.path != manifest.tokenizer.path,
              manifest.model.path != manifest.configuration.path else {
            throw ModernBERTArtifactError.invalidManifest
        }
        // A false bit is valid for isolated candidate evaluation. A claimed
        // qualification without complete matching proof is rejected outright.
        if manifest.qualification.qualified && !manifest.isReleaseEligible {
            throw ModernBERTArtifactError.notQualified
        }
        var previewApproved = false
        if !manifest.isReleaseEligible, allowPreview {
            let approvalURL = root.appending(path: ModernBERTPreviewApproval.fileName)
            if fileManager.fileExists(atPath: approvalURL.path),
               let approval = try? JSONDecoder().decode(
                   ModernBERTPreviewApproval.self, from: Data(contentsOf: approvalURL)) {
                previewApproved = approval.approves(manifest)
            }
        }
        if requireQualified && !manifest.isReleaseEligible && !previewApproved {
            throw ModernBERTArtifactError.notQualified
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let identity = SHA256.hash(data: try encoder.encode(manifest)).hexString
        return ModernBERTValidatedArtifact(
            manifest: manifest, directory: root, modelURL: modelURL,
            tokenizerURL: tokenizerURL, configurationURL: configurationURL,
            identity: identity, isPreviewApproved: previewApproved)
    }

    private static func safeURL(for relativePath: String, under root: URL) throws -> URL {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\\") else {
            throw ModernBERTArtifactError.invalidPath(relativePath)
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw ModernBERTArtifactError.invalidPath(relativePath)
        }
        let candidate = root.appending(path: relativePath).standardizedFileURL
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        let prefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        guard resolvedCandidate.path.hasPrefix(prefix) else {
            throw ModernBERTArtifactError.invalidPath(relativePath)
        }
        return candidate
    }

    private static func verifyResource(
        _ url: URL,
        expected: String,
        label: String,
        requireRegularFile: Bool,
        fileManager: FileManager
    ) throws {
        var isDirectory = ObjCBool(false)
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw ModernBERTArtifactError.missingResource(label)
        }
        guard !requireRegularFile || !isDirectory.boolValue else {
            throw ModernBERTArtifactError.invalidManifest
        }
        let actual = try AdModelReleaseLayout.contentSHA256(url, fileManager: fileManager)
        guard actual == expected else {
            throw ModernBERTArtifactError.hashMismatch(label)
        }
    }

    private static func isHex(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            (48...57).contains(scalar.value) || (97...102).contains(scalar.value)
        }
    }

    fileprivate static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && isHex(value)
    }
}

enum ModernBERTQualificationError: Error, Equatable {
    case invalidInput
    case invalidFreeze
    case candidateMismatch
    case failedEvidence([String])
    case alreadyQualified
    case artifactChanged
}

/// Validates the same immutable evidence the training coordinator uses. A dry
/// run is strictly read-only; a real write updates only a staged artifact's
/// manifest and restores its prior bytes if the post-write validation fails.
enum ModernBERTQualificationCoordinator {
    struct Report: Codable, Equatable, Sendable {
        let candidateID: String?
        let freezeSHA256: String?
        let artifactID: String?
        let artifactDigest: String?
        let passed: Bool
        let failedCriteria: [String]
        let dryRun: Bool
        let status: String
    }

    static func qualify(
        artifactDirectory: URL,
        freezeURL: URL,
        gradeURL: URL,
        parityURL: URL,
        deviceURL: URL,
        dryRun: Bool,
        fileManager: FileManager = .default
    ) throws -> Report {
        let root = artifactDirectory.standardizedFileURL
        let manifestURL = root.appending(path: "manifest.json")
        let originalManifestBytes = try readRegularFile(manifestURL, fileManager: fileManager)
        let artifact = try ModernBERTArtifactLoader.load(
            at: root, requireQualified: false, fileManager: fileManager)
        guard !artifact.manifest.qualification.qualified else {
            throw ModernBERTQualificationError.alreadyQualified
        }

        let freezeBytes = try readRegularFile(freezeURL, fileManager: fileManager)
        let freeze = try verifiedFreeze(freezeBytes)
        let gradeBytes = try readRegularFile(gradeURL, fileManager: fileManager)
        let parityBytes = try readRegularFile(parityURL, fileManager: fileManager)
        let deviceBytes = try readRegularFile(deviceURL, fileManager: fileManager)
        let grade = try object(gradeBytes)
        let parity = try object(parityBytes)
        let device = try object(deviceBytes)
        let manifest = artifact.manifest
        let candidateID = freeze.candidateID
        let freezeSHA256 = freeze.freezeSHA256
        let artifactID = manifest.artifactID
        let artifactDigest = manifest.artifactDigest
        var failures = [String]()

        guard candidateID == artifactID,
              freeze.runtimeDigest == (try stableRuntimeDigest(at: root, fileManager: fileManager)) else {
            failures.append("freeze_runtime_identity_mismatch")
            return report(candidateID, freezeSHA256, artifactID, artifactDigest,
                          failures, dryRun: dryRun)
        }

        let expectedEpisodeIDs = Set(freeze.episodeIDs)
        if expectedEpisodeIDs.count != 32 { failures.append("freeze_episode_coverage_invalid") }

        let gradeProof = gradeEvidence(
            grade, bytes: gradeBytes, candidateID: candidateID,
            freezeSHA256: freezeSHA256, artifactID: artifactID,
            artifactDigest: artifactDigest, expectedEpisodeIDs: expectedEpisodeIDs,
            failures: &failures)
        let parityProof = parityEvidence(
            parity, bytes: parityBytes, candidateID: candidateID,
            freezeSHA256: freezeSHA256, artifactID: artifactID,
            artifactDigest: artifactDigest, expectedEpisodeIDs: expectedEpisodeIDs,
            failures: &failures)
        let deviceProof = deviceEvidence(
            device, bytes: deviceBytes, candidateID: candidateID,
            freezeSHA256: freezeSHA256, artifactID: artifactID,
            artifactDigest: artifactDigest, failures: &failures)

        guard let gradeProof, let parityProof, let deviceProof else {
            return report(candidateID, freezeSHA256, artifactID, artifactDigest,
                          failures, dryRun: dryRun)
        }
        let evidence = ModernBERTArtifactManifest.Qualification.Evidence(
            candidateID: candidateID,
            freezeSHA256: freezeSHA256,
            freezeFileSHA256: sha256(freezeBytes),
            artifactID: artifactID,
            artifactDigest: artifactDigest,
            grade: gradeProof,
            parity: parityProof,
            device: deviceProof,
            resourceHashes: [
                manifest.model.path: manifest.model.sha256,
                manifest.tokenizer.path: manifest.tokenizer.sha256,
                manifest.configuration.path: manifest.configuration.sha256
            ])
        guard evidence.isComplete(for: manifest) else {
            failures.append("qualification_evidence_incomplete")
            return report(candidateID, freezeSHA256, artifactID, artifactDigest,
                          failures, dryRun: dryRun)
        }
        if dryRun {
            return report(candidateID, freezeSHA256, artifactID, artifactDigest,
                          [], dryRun: true)
        }

        // Freshly rehash every runtime resource immediately before the only
        // mutation. The manifest is restored byte-for-byte if the new proof
        // fails its own release-loader validation.
        let fresh = try ModernBERTArtifactLoader.load(
            at: root, requireQualified: false, fileManager: fileManager)
        guard fresh.identity == artifact.identity,
              try stableRuntimeDigest(at: root, fileManager: fileManager) == freeze.runtimeDigest else {
            throw ModernBERTQualificationError.artifactChanged
        }
        var qualified = manifest
        qualified = ModernBERTArtifactManifest(
            schemaVersion: manifest.schemaVersion,
            artifactID: manifest.artifactID,
            runtime: manifest.runtime,
            model: manifest.model,
            tokenizer: manifest.tokenizer,
            configuration: manifest.configuration,
            maxSequenceLength: manifest.maxSequenceLength,
            qualification: .init(qualified: true, evaluationID: candidateID,
                                 artifactDigest: artifactDigest, evidence: evidence))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            try encoder.encode(qualified).write(to: manifestURL, options: .atomic)
            let validated = try ModernBERTArtifactLoader.load(
                at: root, requireQualified: true, fileManager: fileManager)
            guard validated.manifest.artifactDigest == artifactDigest,
                  try stableRuntimeDigest(at: root, fileManager: fileManager) == freeze.runtimeDigest else {
                throw ModernBERTQualificationError.artifactChanged
            }
        } catch {
            try originalManifestBytes.write(to: manifestURL, options: .atomic)
            throw error
        }
        return report(candidateID, freezeSHA256, artifactID, artifactDigest,
                      [], dryRun: false)
    }

    struct FreezeIdentity {
        let candidateID: String
        let freezeSHA256: String
        let runtimeDigest: String
        let episodeIDs: [String]
    }

    static func verifiedFreeze(_ data: Data) throws -> FreezeIdentity {
        guard var value = try ModernBERTCanonicalJSON.parse(data).objectValue,
              let freezeSHA256 = value["freeze_sha256"]?.stringValue,
              isSHA256(freezeSHA256),
              let candidateID = value["candidate_id"]?.stringValue,
              !candidateID.isEmpty,
              let export = value["export"]?.objectValue,
              export["identity_kind"]?.stringValue == "modernbert-runtime-stable",
              let runtimeDigest = export["sha256"]?.stringValue,
              isSHA256(runtimeDigest),
              let human = value["human32"]?.objectValue,
              human["labels_read"]?.boolValue == false,
              human["predictions_before_grading"]?.boolValue == true,
              let episodeIDs = human["episode_ids"]?.arrayValue?.compactMap(\.stringValue),
              episodeIDs.count == 32, Set(episodeIDs).count == episodeIDs.count else {
            throw ModernBERTQualificationError.invalidFreeze
        }
        value.removeValue(forKey: "freeze_sha256")
        let expected = sha256(ModernBERTCanonicalJSON.data(.object(value)) + Data([10]))
        guard expected == freezeSHA256 else { throw ModernBERTQualificationError.invalidFreeze }
        return FreezeIdentity(candidateID: candidateID, freezeSHA256: freezeSHA256,
                              runtimeDigest: runtimeDigest, episodeIDs: episodeIDs)
    }

    private static func gradeEvidence(
        _ value: [String: Any], bytes: Data, candidateID: String, freezeSHA256: String,
        artifactID: String, artifactDigest: String, expectedEpisodeIDs: Set<String>,
        failures: inout [String]
    ) -> ModernBERTArtifactManifest.Qualification.GradeProof? {
        guard let proof = receiptProof(value, bytes: bytes, expectedKind: "modernbert-human32-final-grade",
            candidateID: candidateID, freezeSHA256: freezeSHA256, artifactID: artifactID,
            artifactDigest: artifactDigest, failures: &failures) else { return nil }
        let failed = value["failed_criteria"] as? [String] ?? ["missing_failed_criteria"]
        let coverage = value["coverage"] as? [String: Any]
        let coverageBlockers = coverage?["blockers"] as? [String] ?? ["missing_coverage_blockers"]
        let rows = value["episodes"] as? [[String: Any]] ?? []
        let rowIDs = rows.compactMap { $0["episode_id"] as? String }
        guard failed.isEmpty, coverageBlockers.isEmpty, value["passed"] as? Bool == true,
              value["gold"] as? Bool == true, value["split"] as? String == "test",
              coverage?["unmeasured_is_blocking"] as? Bool == true,
              rows.count == 32, Set(rowIDs) == expectedEpisodeIDs, rowIDs.count == rows.count else {
            failures.append("grader_gate_or_coverage_failed")
            return nil
        }
        return .init(receipt: proof, episodeCount: rows.count,
                     failedCriteria: failed, coverageBlockers: coverageBlockers)
    }

    private static func parityEvidence(
        _ value: [String: Any], bytes: Data, candidateID: String, freezeSHA256: String,
        artifactID: String, artifactDigest: String, expectedEpisodeIDs: Set<String>,
        failures: inout [String]
    ) -> ModernBERTArtifactManifest.Qualification.ParityProof? {
        guard let proof = receiptProof(value, bytes: bytes, expectedKind: "modernbert-measured-parity-v1",
            candidateID: candidateID, freezeSHA256: freezeSHA256, artifactID: artifactID,
            artifactDigest: artifactDigest, failures: &failures) else { return nil }
        let rows = value["episodes"] as? [[String: Any]] ?? []
        let rowIDs = rows.compactMap { $0["episode_id"] as? String }
        let maximumError = number(value["maximum_logit_error"])
        let tolerance = number(value["tolerance"])
        let tokenIDsEqual = value["token_ids_equal"] as? Bool == true
        let wordsEqual = value["words_equal"] as? Bool == true
        let textHashesEqual = value["text_hashes_equal"] as? Bool == true
        let intervalsEqual = value["intervals_equal"] as? Bool == true
        guard value["passed"] as? Bool == true, value["episode_count"] as? Int == 32,
              rows.count == 32,
              Set(rowIDs) == expectedEpisodeIDs, rowIDs.count == rows.count,
              maximumError.isFinite, tolerance.isFinite, tolerance >= 0,
              maximumError <= tolerance, tokenIDsEqual, wordsEqual, textHashesEqual, intervalsEqual,
              rows.allSatisfy({ row in
                  row["passed"] as? Bool == true && row["candidate_id"] as? String == candidateID &&
                      row["freeze_sha256"] as? String == freezeSHA256 &&
                      (row["artifact_id"] as? String ?? row["artifactID"] as? String) == artifactID &&
                      (row["artifact_digest"] as? String ?? row["artifactDigest"] as? String) == artifactDigest &&
                      isSHA256(row["prediction_sha256"] as? String ?? "") &&
                      isSHA256(row["reference_sha256"] as? String ?? "") &&
                      isSHA256(row["asr_sha256"] as? String ?? "") &&
                      isSHA256(row["audio_sha256"] as? String ?? "") &&
                      row["token_ids_equal"] as? Bool == true && row["words_equal"] as? Bool == true &&
                      row["text_hashes_equal"] as? Bool == true && row["intervals_equal"] as? Bool == true &&
                      row["passed"] as? Bool == true &&
                      number(row["maximum_logit_error"]).isFinite &&
                      number(row["tolerance"]).isFinite &&
                      number(row["maximum_logit_error"]) <= number(row["tolerance"])
              }) else {
            failures.append("measured_parity_gate_or_coverage_failed")
            return nil
        }
        return .init(receipt: proof, episodeCount: rows.count,
                     maximumLogitError: maximumError, tolerance: tolerance,
                     tokenIDsEqual: tokenIDsEqual, wordsEqual: wordsEqual,
                     textHashesEqual: textHashesEqual, intervalsEqual: intervalsEqual)
    }

    private static func deviceEvidence(
        _ value: [String: Any], bytes: Data, candidateID: String, freezeSHA256: String,
        artifactID: String, artifactDigest: String, failures: inout [String]
    ) -> ModernBERTArtifactManifest.Qualification.DeviceProof? {
        guard let proof = receiptProof(value, bytes: bytes, expectedKind: "modernbert-physical-device-v1",
            candidateID: candidateID, freezeSHA256: freezeSHA256, artifactID: artifactID,
            artifactDigest: artifactDigest, failures: &failures) else { return nil }
        let physical = value["physical_device"] as? Bool == true
        let oldest = value["oldest_supported"] as? Bool == true
        let background = value["background_passed"] as? Bool == true
        let energy = value["energy_measured"] as? Bool == true
        let audible = value["audible_join_passed"] as? Bool == true
        let throughput = value["throughput_measured"] as? Bool == true
        let memory = value["memory_measured"] as? Bool == true
        let cancellation = value["cancellation_passed"] as? Bool == true
        let resume = value["resume_passed"] as? Bool == true
        guard value["passed"] as? Bool == true, physical, oldest, background, energy, audible,
              throughput, memory, cancellation, resume else {
            failures.append("physical_device_gate_failed")
            return nil
        }
        return .init(receipt: proof, physicalDevice: physical, oldestSupported: oldest,
                     backgroundPassed: background, energyMeasured: energy,
                     audibleJoinPassed: audible, throughputMeasured: throughput,
                     memoryMeasured: memory, cancellationPassed: cancellation,
                     resumePassed: resume)
    }

    private static func receiptProof(
        _ value: [String: Any], bytes: Data, expectedKind: String,
        candidateID: String, freezeSHA256: String, artifactID: String,
        artifactDigest: String, failures: inout [String]
    ) -> ModernBERTArtifactManifest.Qualification.ReceiptProof? {
        let kind = value["kind"] as? String ?? value["schema"] as? String
        let receiptCandidate = value["candidate_id"] as? String
        let receiptFreeze = value["freeze_sha256"] as? String
        let receiptArtifact = value["artifact_id"] as? String ?? value["artifactID"] as? String
        let receiptDigest = value["artifact_digest"] as? String ?? value["artifactDigest"] as? String
        guard kind == expectedKind, receiptCandidate == candidateID,
              receiptFreeze == freezeSHA256, receiptArtifact == artifactID,
              receiptDigest == artifactDigest, value["passed"] as? Bool == true else {
            failures.append("\(expectedKind)_identity_or_pass_mismatch")
            return nil
        }
        return .init(kind: expectedKind, sha256: sha256(bytes), candidateID: candidateID,
                     freezeSHA256: freezeSHA256, artifactID: artifactID,
                     artifactDigest: artifactDigest, passed: true)
    }

    private static func report(_ candidate: String?, _ freeze: String?, _ artifact: String?,
                               _ digest: String?, _ failures: [String], dryRun: Bool) -> Report {
        let unique = Array(Set(failures)).sorted()
        return Report(candidateID: candidate, freezeSHA256: freeze, artifactID: artifact,
                      artifactDigest: digest, passed: unique.isEmpty,
                      failedCriteria: unique, dryRun: dryRun,
                      status: unique.isEmpty ? (dryRun ? "ready_no_mutation" : "qualified") : "blocked")
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ModernBERTQualificationError.invalidInput
        }
        return value
    }

    private static func readRegularFile(_ url: URL, fileManager: FileManager) throws -> Data {
        let resolved = url.standardizedFileURL
        let attributes = try fileManager.attributesOfItem(atPath: resolved.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              resolved.resolvingSymlinksInPath() == resolved else {
            throw ModernBERTQualificationError.invalidInput
        }
        return try Data(contentsOf: resolved)
    }

    static func stableRuntimeDigest(at root: URL, fileManager: FileManager = .default) throws -> String {
        let manifestURL = root.appending(path: "manifest.json")
        let manifestBytes = try readRegularFile(manifestURL, fileManager: fileManager)
        guard var manifest = try ModernBERTCanonicalJSON.parse(manifestBytes).objectValue,
              let model = manifest["model"]?.objectValue,
              let tokenizer = manifest["tokenizer"]?.objectValue,
              let configuration = manifest["configuration"]?.objectValue,
              let schema = manifest["schemaVersion"]?.numberValue,
              let artifactID = manifest["artifactID"]?.stringValue,
              let runtime = manifest["runtime"]?.stringValue,
              let modelPath = model["path"]?.stringValue,
              let modelHash = model["sha256"]?.stringValue,
              let tokenizerPath = tokenizer["path"]?.stringValue,
              let tokenizerHash = tokenizer["sha256"]?.stringValue,
              let configPath = configuration["path"]?.stringValue,
              let configHash = configuration["sha256"]?.stringValue,
              let sequenceLength = manifest["maxSequenceLength"]?.numberValue else {
            throw ModernBERTQualificationError.invalidInput
        }
        var identity = Data()
        for value in [schema, artifactID, runtime, modelPath, modelHash,
                      tokenizerPath, tokenizerHash, configPath, configHash, sequenceLength] {
            identity.append(Data(value.utf8)); identity.append(0)
        }
        let artifactDigest = sha256(identity)
        manifest["qualification"] = .object([
            "qualified": .bool(false), "evaluationID": .string("unqualified"),
            "artifactDigest": .string(artifactDigest)
        ])
        let normalizedManifest = ModernBERTCanonicalJSON.data(.object(manifest)) + Data([10])
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else {
            throw ModernBERTQualificationError.invalidInput
        }
        var files = [URL]()
        while let url = enumerator.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true { continue }
            if values.isRegularFile == true { files.append(url) }
        }
        files.sort { $0.path < $1.path }
        guard !files.isEmpty, files.contains(where: { $0.standardizedFileURL == manifestURL.standardizedFileURL }) else {
            throw ModernBERTQualificationError.invalidInput
        }
        var digest = SHA256()
        for file in files {
            let relative = "/" + String(file.path.dropFirst(root.path.count + 1))
            digest.update(data: Data(relative.utf8)); digest.update(data: Data([0]))
            digest.update(data: file.standardizedFileURL == manifestURL.standardizedFileURL
                          ? normalizedManifest : try Data(contentsOf: file))
            digest.update(data: Data([0]))
        }
        return digest.finalize().hexString
    }

    private static func number(_ value: Any?) -> Double {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return .nan }
        return number.doubleValue
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            (48...57).contains($0.value) || (97...102).contains($0.value) || (65...70).contains($0.value)
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).hexString
    }
}

private enum ModernBERTCanonicalValue {
    case object([String: ModernBERTCanonicalValue])
    case array([ModernBERTCanonicalValue])
    case string(String)
    case number(String)
    case bool(Bool)
    case null

    var objectValue: [String: ModernBERTCanonicalValue]? {
        guard case let .object(value) = self else { return nil }; return value
    }
    var arrayValue: [ModernBERTCanonicalValue]? {
        guard case let .array(value) = self else { return nil }; return value
    }
    var stringValue: String? {
        guard case let .string(value) = self else { return nil }; return value
    }
    var numberValue: String? {
        guard case let .number(value) = self else { return nil }; return value
    }
    var boolValue: Bool? {
        guard case let .bool(value) = self else { return nil }; return value
    }
}

private enum ModernBERTCanonicalJSON {
    static func parse(_ data: Data) throws -> ModernBERTCanonicalValue {
        _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        var parser = Parser(bytes: Array(data))
        let value = try parser.parseValue()
        parser.skipWhitespace()
        guard parser.offset == parser.bytes.count else { throw ModernBERTQualificationError.invalidInput }
        return value
    }

    static func data(_ value: ModernBERTCanonicalValue) -> Data {
        var bytes = [UInt8](); append(value, to: &bytes); return Data(bytes)
    }

    private static func append(_ value: ModernBERTCanonicalValue, to bytes: inout [UInt8]) {
        switch value {
        case .object(let fields):
            bytes.append(123)
            for (index, key) in fields.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }).enumerated() {
                if index > 0 { bytes.append(44) }
                appendString(key, to: &bytes); bytes.append(58); append(fields[key]!, to: &bytes)
            }
            bytes.append(125)
        case .array(let values):
            bytes.append(91)
            for (index, item) in values.enumerated() { if index > 0 { bytes.append(44) }; append(item, to: &bytes) }
            bytes.append(93)
        case .string(let value): appendString(value, to: &bytes)
        case .number(let value): bytes.append(contentsOf: value.utf8)
        case .bool(let value): bytes.append(contentsOf: (value ? "true" : "false").utf8)
        case .null: bytes.append(contentsOf: "null".utf8)
        }
    }

    private static func appendString(_ value: String, to bytes: inout [UInt8]) {
        bytes.append(34)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 34: bytes.append(contentsOf: "\\\"".utf8)
            case 92: bytes.append(contentsOf: "\\\\".utf8)
            case 8: bytes.append(contentsOf: "\\b".utf8)
            case 9: bytes.append(contentsOf: "\\t".utf8)
            case 10: bytes.append(contentsOf: "\\n".utf8)
            case 12: bytes.append(contentsOf: "\\f".utf8)
            case 13: bytes.append(contentsOf: "\\r".utf8)
            case 0...31: bytes.append(contentsOf: String(format: "\\u%04x", scalar.value).utf8)
            default: bytes.append(contentsOf: String(scalar).utf8)
            }
        }
        bytes.append(34)
    }

    private struct Parser {
        let bytes: [UInt8]
        var offset = 0
        mutating func skipWhitespace() { while offset < bytes.count && [9, 10, 13, 32].contains(bytes[offset]) { offset += 1 } }
        mutating func parseValue() throws -> ModernBERTCanonicalValue {
            skipWhitespace(); guard offset < bytes.count else { throw ModernBERTQualificationError.invalidInput }
            switch bytes[offset] {
            case 123: return try parseObject()
            case 91: return try parseArray()
            case 34: return .string(try parseString())
            case 116: try consume("true"); return .bool(true)
            case 102: try consume("false"); return .bool(false)
            case 110: try consume("null"); return .null
            default: return try parseNumber()
            }
        }
        mutating func parseObject() throws -> ModernBERTCanonicalValue {
            offset += 1; skipWhitespace(); var fields = [String: ModernBERTCanonicalValue]()
            if consumeIf(125) { return .object(fields) }
            while true {
                skipWhitespace(); guard offset < bytes.count && bytes[offset] == 34 else { throw ModernBERTQualificationError.invalidInput }
                let key = try parseString(); skipWhitespace()
                guard consumeIf(58), fields[key] == nil else { throw ModernBERTQualificationError.invalidInput }
                fields[key] = try parseValue(); skipWhitespace()
                if consumeIf(125) { break }; guard consumeIf(44) else { throw ModernBERTQualificationError.invalidInput }
            }
            return .object(fields)
        }
        mutating func parseArray() throws -> ModernBERTCanonicalValue {
            offset += 1; skipWhitespace(); var values = [ModernBERTCanonicalValue]()
            if consumeIf(93) { return .array(values) }
            while true {
                values.append(try parseValue()); skipWhitespace()
                if consumeIf(93) { break }; guard consumeIf(44) else { throw ModernBERTQualificationError.invalidInput }
            }
            return .array(values)
        }
        mutating func parseString() throws -> String {
            let start = offset; offset += 1; var escaped = false
            while offset < bytes.count {
                let byte = bytes[offset]; offset += 1
                if escaped { escaped = false; continue }; if byte == 92 { escaped = true; continue }
                if byte == 34 { return try JSONDecoder().decode(String.self, from: Data(bytes[start..<offset])) }
            }
            throw ModernBERTQualificationError.invalidInput
        }
        mutating func parseNumber() throws -> ModernBERTCanonicalValue {
            let start = offset
            while offset < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[offset]) { offset += 1 }
            guard offset > start, let value = String(bytes: bytes[start..<offset], encoding: .utf8) else {
                throw ModernBERTQualificationError.invalidInput
            }
            return .number(value)
        }
        mutating func consume(_ value: String) throws {
            let expected = Array(value.utf8)
            guard offset + expected.count <= bytes.count,
                  Array(bytes[offset..<(offset + expected.count)]) == expected else {
                throw ModernBERTQualificationError.invalidInput
            }
            offset += expected.count
        }
        mutating func consumeIf(_ byte: UInt8) -> Bool {
            guard offset < bytes.count, bytes[offset] == byte else { return false }; offset += 1; return true
        }
    }
}
private extension SHA256.Digest {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
