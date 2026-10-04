import CoreML
import Foundation

enum AdModelAvailability: Sendable {
    case absent
    case ready(version: String)
    case failed(String)
}

/// Policy and model are chosen together for an episode. The optional adapter
/// is the text ModernBERT runtime; older installed formats are never selected.
struct AdDetectionReleaseSnapshot: Sendable {
    let policy: AdEnginePolicy
    let adapter: (any AdModelAdapter)?
    let identity: String
    var modelLoadFailure: String? = nil
}

actor AdModelStore {
    static let shared = AdModelStore()

    private let modelsDirectory: URL
    private let bundle: Bundle
    private let bundledRelease: URL?
    /// Set when the bundled release could not be installed; reported instead
    /// of silently falling back to lexical detection.
    private var bundledInstallFailure: String?
    /// Manifest bytes of the bundled release already installed in this
    /// process, so repeated checks cost one small file read.
    private var installedBundledDescriptor: Data?
    private let makeModernBERTAdapter: @Sendable (ModernBERTValidatedArtifact) throws -> any AdModelAdapter
    private var cached: (fingerprint: String, adapter: any AdModelAdapter, identity: String)?

    init(
        modelsDirectory: URL? = nil,
        bundle: Bundle = .main,
        bundledRelease: URL? = Bundle.main.url(forResource: "ModernBERT", withExtension: nil),
        makeModernBERTAdapter: @escaping @Sendable (ModernBERTValidatedArtifact) throws -> any AdModelAdapter = {
            try CoreMLModernBERTModelAdapter(artifact: $0)
        }
    ) {
        self.modelsDirectory = modelsDirectory ?? URL.documentsDirectory.appending(path: "models")
        self.bundle = bundle
        self.bundledRelease = bundledRelease
        self.makeModernBERTAdapter = makeModernBERTAdapter
    }

    /// The app bundles one ModernBERT release (Resources/AdModel/ModernBERT).
    /// Install it into the active models directory when nothing selectable is
    /// installed there or a different bundled release shipped with this build.
    func installBundledReleaseIfNeeded() {
        guard ModernBERTFeatureFlag.isEnabled(), let bundled = bundledRelease else { return }
        // Compare both small descriptors, not the 290 MB model. The manifest
        // binds model resources; the engine policy can change independently.
        func descriptor(_ directory: URL) -> Data? {
            guard let manifest = try? Data(contentsOf: directory.appending(path: "manifest.json")),
                  let policy = try? Data(contentsOf: directory.appending(path: "engine-policy.json")) else { return nil }
            return try? JSONEncoder().encode([manifest, policy])
        }
        guard let bundledDescriptor = descriptor(bundled) else {
            bundledInstallFailure = "Bundled model not installed: missing or unreadable manifest or engine policy."
            return
        }
        if bundledDescriptor == installedBundledDescriptor { return }
        if descriptor(modelsDirectory) == bundledDescriptor {
            installedBundledDescriptor = bundledDescriptor
            bundledInstallFailure = nil
            return
        }
        do {
            // A release this build cannot validate (for example one from a
            // retired model format) must not block installing the bundled one.
            let fileManager = FileManager.default
            if fileManager.fileExists(atPath: modelsDirectory.path),
               (try? AdModelReleaseLayout.validateInstalled(at: modelsDirectory))?.isModernBERT != true {
                try fileManager.moveItem(at: modelsDirectory, to: modelsDirectory.deletingLastPathComponent()
                    .appending(path: "models.unsupported-\(UUID().uuidString)"))
            }
            try activateRelease(from: bundled)
            installedBundledDescriptor = bundledDescriptor
            bundledInstallFailure = nil
        } catch {
            bundledInstallFailure = "Bundled model not installed: \(error.localizedDescription)"
        }
    }

    func availability() -> AdModelAvailability {
        guard ModernBERTFeatureFlag.isEnabled() else { return .absent }
        installBundledReleaseIfNeeded()
        guard FileManager.default.fileExists(atPath: modelsDirectory.appending(path: "manifest.json").path)
        else { return bundledInstallFailure.map { .failed($0) } ?? .absent }
        do {
            let selected = try selectedAdapter()
            return .ready(version: selected.adapter.version)
        } catch {
            return .failed(error.localizedDescription)
        }
    }


    func makeAdapter() throws -> any AdModelAdapter {
        guard ModernBERTFeatureFlag.isEnabled() else { throw AdModelStoreError.unavailable }
        installBundledReleaseIfNeeded()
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
        guard ModernBERTFeatureFlag.isEnabled() else {
            return AdDetectionReleaseSnapshot(policy: fallbackPolicy, adapter: nil, identity: fallbackIdentity)
        }
        installBundledReleaseIfNeeded()
        guard FileManager.default.fileExists(atPath: modelsDirectory.appending(path: "manifest.json").path) else {
            return AdDetectionReleaseSnapshot(policy: fallbackPolicy, adapter: nil, identity: fallbackIdentity,
                                              modelLoadFailure: bundledInstallFailure)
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
        // An unchanged, already-validated release is reused without rehashing
        // it. Activation and rollback clear the cache, and a crash mid-swap
        // restarts the process, so recovery runs before any fresh selection.
        if let cached, (try? AdModelReleaseLayout.metadataFingerprint(at: modelsDirectory)) == cached.fingerprint {
            return (cached.adapter, cached.identity)
        }
        // Recovery only uses validated releases and never selects a legacy
        // package. The strict artifact loader below is the selection gate.
        try AdModelReleaseLayout.recoverInterruptedActivation(activeDirectory: modelsDirectory)
        let fingerprint = try AdModelReleaseLayout.metadataFingerprint(at: modelsDirectory)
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
        case .unavailable: "No text ModernBERT model is installed."
        case .unsupportedRelease: "This model release is not a text ModernBERT artifact."
        case .uncalibrated: "The text ModernBERT artifact has no frozen calibration."
        }
    }
}
