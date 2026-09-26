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

private extension SHA256.Digest {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
