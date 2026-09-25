import CoreML
import Foundation

enum AdModelAvailability: Sendable {
    case absent
    case ready(version: String, experimental: Bool)
    case failed(String)
}

/// Policy and model are chosen together for an episode. The optional adapter
/// is the text ModernBERT runtime; older installed formats are never selected.
struct AdDetectionReleaseSnapshot: Sendable {
    let policy: AdEnginePolicy
    let adapter: (any AdModelAdapter)?
    let identity: String
    var modelLoadFailure: String? = nil
    var nextGenAdapter: (any AdNextGenModelAdapter)? = nil
    var experimental: Bool = false
}

actor AdModelStore {
    static let shared = AdModelStore()

    static var preferredComputeUnits: MLComputeUnits {
        AdModelSettings.usesNeuralEngine ? .cpuAndNeuralEngine : .cpuOnly
    }

    private let modelsDirectory: URL
    private let bundle: Bundle
    private let makeModernBERTAdapter: @Sendable (ModernBERTValidatedArtifact) throws -> any AdModelAdapter
    private var cached: (fingerprint: String, adapter: any AdModelAdapter, identity: String)?

    init(
        modelsDirectory: URL? = nil,
        bundle: Bundle = .main,
        makeModernBERTAdapter: @escaping @Sendable (ModernBERTValidatedArtifact) throws -> any AdModelAdapter = {
            try CoreMLModernBERTModelAdapter(artifact: $0)
        }
    ) {
        self.modelsDirectory = modelsDirectory ?? URL.documentsDirectory.appending(path: "models")
        self.bundle = bundle
        self.makeModernBERTAdapter = makeModernBERTAdapter
    }

    func availability() -> AdModelAvailability {
        guard ModernBERTFeatureFlag.isEnabled() else { return .absent }
        guard FileManager.default.fileExists(atPath: modelsDirectory.appending(path: "manifest.json").path)
        else { return .absent }
        do {
            let selected = try selectedAdapter()
            return .ready(version: selected.adapter.version, experimental: false)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // The retired line-level model API has no meaning for dense ModernBERT.
    func makeDetector() throws -> AdModelDetector { throw AdModelStoreError.unavailable }
    func configuration() throws -> AdModelConfig { throw AdModelStoreError.unavailable }

    func makeAdapter() throws -> any AdModelAdapter {
        guard ModernBERTFeatureFlag.isEnabled() else { throw AdModelStoreError.unavailable }
        return try selectedAdapter().adapter
    }

    /// Validate and compile the staged candidate before touching the active
    /// directory. ReleaseLayout performs the existing copy/swap transaction.
    func activateRelease(from stagedDirectory: URL) throws {
        let staged = try AdModelReleaseLayout.validateInstalled(at: stagedDirectory)
        guard staged.isModernBERT else { throw AdModelStoreError.unsupportedRelease }
        let candidate = try ModernBERTArtifactLoader.load(at: stagedDirectory)
        let probe = try makeModernBERTAdapter(candidate)
        guard probe.isCalibrated else { throw AdModelStoreError.uncalibrated }
        _ = try AdModelReleaseLayout.activate(
            stagedDirectory: stagedDirectory, activeDirectory: modelsDirectory,
            validateUsability: { [makeModernBERTAdapter] directory in
                let artifact = try ModernBERTArtifactLoader.load(at: directory)
                guard try makeModernBERTAdapter(artifact).isCalibrated else {
                    throw AdModelStoreError.uncalibrated
                }
            })
        cached = nil
    }

    func rollbackRelease() throws {
        let previous = modelsDirectory.deletingLastPathComponent().appending(path: "models.previous")
        guard try AdModelReleaseLayout.validateInstalled(at: previous).isModernBERT else {
            throw AdModelStoreError.unsupportedRelease
        }
        _ = try AdModelReleaseLayout.rollback(
            activeDirectory: modelsDirectory,
            validateUsability: { [makeModernBERTAdapter] directory in
                let artifact = try ModernBERTArtifactLoader.load(at: directory)
                guard try makeModernBERTAdapter(artifact).isCalibrated else {
                    throw AdModelStoreError.uncalibrated
                }
            })
        cached = nil
    }

    func releaseIdentity() throws -> String { try detectionReleaseSnapshot().identity }

    func detectionReleaseSnapshot() throws -> AdDetectionReleaseSnapshot {
        try Task.checkCancellation()
        let bundledPolicy = try policyURL()
        let fallbackPolicy = try AdEnginePolicy.load(from: bundledPolicy)
        let fallbackIdentity = "lexical-only-\(try AdModelReleaseLayout.contentSHA256(bundledPolicy))"
        guard ModernBERTFeatureFlag.isEnabled(),
              FileManager.default.fileExists(atPath: modelsDirectory.appending(path: "manifest.json").path)
        else {
            return AdDetectionReleaseSnapshot(policy: fallbackPolicy, adapter: nil, identity: fallbackIdentity)
        }
        do {
            let selected = try selectedAdapter()
            let policy = try AdEnginePolicy.load(from: modelsDirectory.appending(path: "engine-policy.json"))
            return AdDetectionReleaseSnapshot(policy: policy, adapter: selected.adapter,
                                              identity: "modernbert-\(selected.identity)")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Keep installed bytes for diagnosis and recovery. A broken or
            // incompatible model must not prevent transcript analysis.
            return AdDetectionReleaseSnapshot(policy: fallbackPolicy, adapter: nil,
                                              identity: fallbackIdentity, modelLoadFailure: error.localizedDescription)
        }
    }

    private func selectedAdapter() throws -> (adapter: any AdModelAdapter, identity: String) {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: modelsDirectory.appending(path: "manifest.json").path)
        else { throw AdModelStoreError.unavailable }
        // Recovery only uses validated releases and never selects a legacy
        // package. The strict artifact loader below is the selection gate.
        try AdModelReleaseLayout.recoverInterruptedActivation(activeDirectory: modelsDirectory)
        let fingerprint = try AdModelReleaseLayout.metadataFingerprint(at: modelsDirectory)
        if let cached, cached.fingerprint == fingerprint { return (cached.adapter, cached.identity) }
        let validated = try AdModelReleaseLayout.validateInstalled(at: modelsDirectory)
        guard validated.isModernBERT else { throw AdModelStoreError.unsupportedRelease }
        let artifact = try ModernBERTArtifactLoader.load(at: modelsDirectory)
        let adapter = try makeModernBERTAdapter(artifact)
        guard adapter.isCalibrated else { throw AdModelStoreError.uncalibrated }
        cached = (fingerprint, adapter, validated.identity)
        return (adapter, validated.identity)
    }

    private func policyURL() throws -> URL {
        guard let url = bundle.url(forResource: "engine-policy", withExtension: "json", subdirectory: "AdModel")
            ?? bundle.url(forResource: "engine-policy", withExtension: "json")
        else { throw AdEnginePolicyError.missingBundledPolicy }
        return url
    }
}

private enum AdModelStoreError: LocalizedError {
    case unavailable
    case unsupportedRelease
    case uncalibrated

    var errorDescription: String? {
        switch self {
        case .unavailable: "No qualified text ModernBERT model is installed."
        case .unsupportedRelease: "This model release is not a text ModernBERT artifact."
        case .uncalibrated: "The text ModernBERT artifact has no frozen calibration."
        }
    }
}
