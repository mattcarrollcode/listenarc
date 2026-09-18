import CoreML
import CryptoKit
import Foundation

enum AdModelAvailability: Sendable {
    case absent
    case ready(version: String, experimental: Bool)
    case failed(String)
}

/// One immutable selection for a complete detection pass. Keeping the policy,
/// adapter, and identity together prevents an activation between independent
/// actor calls from attaching new-release provenance to old-release output.
struct AdDetectionReleaseSnapshot: Sendable {
    let policy: AdEnginePolicy
    let adapter: (any AdModelAdapter)?
    let identity: String
}

actor AdModelStore {
    static let shared = AdModelStore()
    nonisolated static let supportedSchemaVersions: Set<Int> = [2, 3, 4, 5]

    /// CPU-only unless the Developer setting opts into the Neural Engine,
    /// which is under evaluation for speed and background behaviour. A load
    /// that fails with the Neural Engine falls back to CPU-only.
    static var preferredComputeUnits: MLComputeUnits {
        AdModelSettings.usesNeuralEngine ? .cpuAndNeuralEngine : .cpuOnly
    }

    private struct CachedModel {
        let model: MLModel
        let config: AdModelConfig
        let releaseIdentity: String
        let source: AdModelReleaseSource
        /// What was asked for. The model itself may have fallen back to
        /// CPU-only, which must not force a reload on every pass.
        let requestedUnits: MLComputeUnits
    }
    private struct CachedValidation {
        let metadataFingerprint: String
        let validated: AdModelReleaseLayout.Validated
    }

    /// Where the release being used came from. An imported release always wins
    /// so the Developer importer can still swap in a new model without a
    /// rebuild; otherwise the app falls back to the copy it ships with, which
    /// Xcode has already compiled to `.mlmodelc` inside the bundle.
    private let fileManager = FileManager.default

    private var cached: CachedModel?
    private var cachedValidation: CachedValidation?
    private var verifierCache: (identity: String, units: MLComputeUnits, model: CoreMLModelBox)?
    private var betaCache: (units: MLComputeUnits, snapshot: AdDetectionReleaseSnapshot, config: AdModelConfig)?
    private var contextCache: (identity: String, units: MLComputeUnits, model: CoreMLModelBox)?

    private var modelsDirectory: URL {
        URL.documentsDirectory.appending(path: "models")
    }

    private var packageURL: URL {
        modelsDirectory.appending(path: "AdClassifier.mlpackage")
    }

    private var compiledURL: URL {
        modelsDirectory.appending(path: "AdClassifier.mlmodelc")
    }

    private var configURL: URL {
        modelsDirectory.appending(path: "config.json")
    }

    /// Xcode compiles the bundled `.mlpackage` at build time, so this is the
    /// normal path and it costs no first-run compile.
    private var bundledCompiledURL: URL? {
        Bundle.main.url(forResource: "AdClassifier", withExtension: "mlmodelc")
    }

    /// Only used if the model ever ships uncompiled — kept so a bundle whose
    /// build phase classified the package as a plain resource still works.
    private var bundledPackageURL: URL? {
        Bundle.main.url(forResource: "AdClassifier", withExtension: "mlpackage")
    }

    private var bundledConfigURL: URL? {
        Bundle.main.url(forResource: "admodel-config", withExtension: "json")
    }

    private func validatedInstalledRelease() -> AdModelReleaseLayout.Validated? {
        if fileManager.fileExists(atPath: modelsDirectory.path),
           let fingerprint = try? AdModelReleaseLayout.metadataFingerprint(
                at: modelsDirectory, fileManager: fileManager),
           let cachedValidation,
           cachedValidation.metadataFingerprint == fingerprint {
            return cachedValidation.validated
        }
        try? AdModelReleaseLayout.recoverInterruptedActivation(
            activeDirectory: modelsDirectory, fileManager: fileManager)
        guard let fingerprint = try? AdModelReleaseLayout.metadataFingerprint(
                at: modelsDirectory, fileManager: fileManager),
              let validated = try? AdModelReleaseLayout.validateInstalled(
                at: modelsDirectory, fileManager: fileManager)
        else {
            cachedValidation = nil
            return nil
        }
        cachedValidation = CachedValidation(
            metadataFingerprint: fingerprint, validated: validated)
        return validated
    }

    /// Loads the model and its release metadata. The model stays in this
    /// actor so repeated inference passes do not compile or reload it.
    ///
    /// `MLModel` is not `Sendable`, so this stays isolated to the actor and
    /// callers get a detector from `makeDetector()` instead.
    private func load() throws -> (
        model: MLModel, config: AdModelConfig,
        source: AdModelReleaseSource, releaseIdentity: String
    ) {
        do {
            return try loadCachedOrCompile()
        } catch AdModelStoreError.absent {
            throw AdModelStoreError.absent
        } catch {
            Diagnostics.emit("AdModel.AdModelStore.error", outcome: "failed", error: error)
            Diagnostics.emit("legacy.AdModelStore.error", fields: ["message": "Ad model unavailable: \(error.localizedDescription)"])
            throw error
        }
    }

    /// Builds a detector around the cached model without letting the
    /// non-`Sendable` `MLModel` cross an isolation boundary. `AdModelDetector`
    /// is an actor, so handing that back is safe where handing back the model
    /// is not.
    func makeDetector() throws -> AdModelDetector {
        let loaded = try load()
        guard Self.supportedSchemaVersions.contains(loaded.config.schemaVersion) else {
            throw AdModelStoreError.unsupportedSchema(loaded.config.schemaVersion)
        }
        return try makeDetector(
            model: loaded.model, config: loaded.config, source: loaded.source)
    }

    /// Builds the model adapter consumed by the ad engine. Keep schema
    /// routing here so adding a future release only adds an adapter and a
    /// switch case; model-specific details never leak into the engine.
    func makeAdapter() throws -> any AdModelAdapter {
        let loaded = try load()
        return try makeAdapter(from: loaded)
    }

    private func makeAdapter(from loaded: (
        model: MLModel, config: AdModelConfig,
        source: AdModelReleaseSource, releaseIdentity: String
    )) throws -> any AdModelAdapter {
        switch loaded.config.schemaVersion {
        case 4, 5:
            let tokenizer = try loaded.source == .installed
                ? WordPiece(vocabularyURL: tokenizerVocabularyURL, bertCompatible: true) : WordPiece(bertCompatible: true)
            let context = try loadContextModel(source: loaded.source, identity: loaded.releaseIdentity)
            return AdEpisodeAdapter(encoder: CoreMLModelBox(loaded.model), context: context,
                                    tokenizer: tokenizer, config: loaded.config,
                                    verifier: try loadVerifier(config: loaded.config, source: loaded.source, identity: loaded.releaseIdentity))
        case 2, 3:
            let detector = try makeDetector(
                model: loaded.model, config: loaded.config, source: loaded.source)
            return AdModelV2Adapter(detector: detector, config: loaded.config)
        default:
            throw AdModelStoreError.unsupportedSchema(loaded.config.schemaVersion)
        }
    }

    private func loadVerifier(config: AdModelConfig, source: AdModelReleaseSource, identity: String) throws -> CoreMLModelBox? {
        guard config.verifierModelSHA256 != nil else { return nil }
        let units = Self.preferredComputeUnits
        if let verifierCache, verifierCache.identity == identity, verifierCache.units == units { return verifierCache.model }
        let compiled: URL
        if source == .installed {
            compiled = try compileContext(at: modelsDirectory.appending(path: "AdVerifier.mlpackage"), identity: identity + "-verifier")
        } else if let url = Bundle.main.url(forResource: "AdVerifier", withExtension: "mlmodelc") { compiled = url }
        else if let url = Bundle.main.url(forResource: "AdVerifier", withExtension: "mlpackage") {
            compiled = try compileContext(at: url, identity: identity + "-verifier")
        } else { throw AdModelStoreError.missingResource("AdVerifier") }
        let model = CoreMLModelBox(try Self.loadModel(at: compiled, units: units))
        verifierCache = (identity, units, model)
        return model
    }

    private func loadContextModel(source: AdModelReleaseSource, identity: String) throws -> CoreMLModelBox {
        let units = Self.preferredComputeUnits
        if let contextCache, contextCache.identity == identity, contextCache.units == units {
            return contextCache.model
        }
        let compiled: URL
        if source == .installed {
            compiled = try compileContext(at: modelsDirectory.appending(path: "AdEpisode.mlpackage"), identity: identity)
        } else if let url = Bundle.main.url(forResource: "AdEpisode", withExtension: "mlmodelc") {
            compiled = url
        } else if let url = Bundle.main.url(forResource: "AdEpisode", withExtension: "mlpackage") {
            compiled = try compileContext(at: url, identity: identity)
        } else { throw AdModelStoreError.missingResource("AdEpisode") }
        let box = CoreMLModelBox(try Self.loadModel(at: compiled, units: units))
        contextCache = (identity, units, box)
        return box
    }

    /// Loads with the requested compute units, falling back to CPU-only,
    /// which every release supports.
    private static func loadModel(at url: URL, units: MLComputeUnits) throws -> MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        do {
            return try MLModel(contentsOf: url, configuration: configuration)
        } catch let error where units != .cpuOnly {
            Diagnostics.emit("model.load", outcome: "failed",
                             fields: ["compute_units": "\(units.rawValue)", "decision": "fallback_cpu_only"],
                             error: error)
            configuration.computeUnits = .cpuOnly
            return try MLModel(contentsOf: url, configuration: configuration)
        }
    }

    private func compileContext(at package: URL, identity: String) throws -> URL {
        // Keep compiled files for the lifetime of old release snapshots too;
        // Core ML may lazily read weights after MLModel initialization.
        let directory = URL.cachesDirectory.appending(path: "AdEpisodeModels")
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: identity + ".mlmodelc")
        if !fileManager.fileExists(atPath: destination.path) {
            let temporary = try MLModel.compileModel(at: package)
            try fileManager.moveItem(at: temporary, to: destination)
        }
        return destination
    }

    private func makeDetector(
        model: MLModel, config: AdModelConfig, source: AdModelReleaseSource
    ) throws -> AdModelDetector {
        let tokenizer: WordPiece
        switch source {
        case .installed:
            tokenizer = try WordPiece(vocabularyURL: tokenizerVocabularyURL)
        case .bundled:
            tokenizer = try WordPiece()
        }
        return AdModelDetector(
            model: CoreMLModelBox(model), tokenizer: tokenizer, config: config)
    }

    /// The config a caller needs for reporting, without the model attached.
    func configuration() throws -> AdModelConfig {
        if AdModelSettings.refineBoundaries, validatedInstalledRelease() == nil,
           let beta = try? bundledBeta() { return beta.config }
        return try load().config
    }

    func releaseIdentity() throws -> String { try detectionReleaseSnapshot().identity }

    /// Select all inputs for a detection run in one actor-isolated operation.
    /// If a legacy installed release is hash-valid but cannot compile/load, it
    /// is rejected as a unit and the shipped policy/model are selected instead.
    func detectionReleaseSnapshot() throws -> AdDetectionReleaseSnapshot {
        let diagnosticSpan = DiagnosticSpan.begin("AdModel.AdModelStore.detectionReleaseSnapshot")
        defer { diagnosticSpan?.end() }
        let refineBoundaries = AdModelSettings.refineBoundaries
        if let validated = validatedInstalledRelease() {
            do {
                let loaded = try loadInstalled(validated: validated)
                let policy = try AdEnginePolicy.load(
                    from: modelsDirectory.appending(path: "engine-policy.json"))
                return AdDetectionReleaseSnapshot(
                    policy: policy,
                    adapter: try makeAdapter(from: loaded),
                    identity: loaded.releaseIdentity)
            } catch {
                Diagnostics.emit("AdModel.AdModelStore.error", outcome: "failed", error: error)
                Diagnostics.emit("legacy.AdModelStore.error", fields: ["message": "Installed release is unusable as a unit: \(error.localizedDescription); using bundled release"])
            }
        }

        if refineBoundaries {
            do { return try bundledBeta().snapshot }
            catch { Diagnostics.emit("AdModel.boundaryBeta.unavailable", outcome: "fallback", error: error) }
        }
        betaCache = nil
        let policyURL = try bundledPolicyURL()
        let policy = try AdEnginePolicy.load(from: policyURL)
        do {
            let loaded = try loadBundled()
            return AdDetectionReleaseSnapshot(
                policy: policy,
                adapter: try makeAdapter(from: loaded),
                identity: loaded.releaseIdentity)
        } catch AdModelStoreError.absent {
            // The model is optional; the policy is not. Bind lexical-only
            // output to the exact bundled policy bytes used for this pass.
            let policyIdentity = try AdModelReleaseLayout.contentSHA256(
                policyURL, fileManager: fileManager)
            return AdDetectionReleaseSnapshot(
                policy: policy, adapter: nil,
                identity: "bundled-policy-\(policyIdentity)-model-none")
        }
    }

    /// A separately validated experimental bundle; installed user releases retain priority.
    /// All components and metadata are selected together and bound into the run identity.
    private func bundledBeta() throws -> (snapshot: AdDetectionReleaseSnapshot, config: AdModelConfig) {
        let units = Self.preferredComputeUnits
        if let betaCache, betaCache.units == units { return (betaCache.snapshot, betaCache.config) }
        func resource(_ name: String, _ ext: String) throws -> URL {
            guard let url = Bundle.main.url(forResource: name, withExtension: ext) else {
                throw AdModelStoreError.missingResource(name)
            }
            return url
        }
        let configURL = try resource("admodel-beta-config", "json")
        let policyURL = try resource("admodel-beta-policy", "json")
        let encoderURL = try resource("AdClassifierBeta", "mlmodelc")
        let contextURL = try resource("AdEpisodeBeta", "mlmodelc")
        let vocabularyURL = try resource("vocab", "txt")
        let config = try decodeConfig(at: configURL)
        let policy = try AdEnginePolicy.load(from: policyURL)
        guard config.schemaVersion == 5, config.experimental, !config.gatePassed,
              config.verifierModelSHA256 == nil, policy.decode.mode == .span,
              !policy.passthrough, policy.policyVersion == config.modelVersion else {
            throw AdModelStoreError.invalidBundle
        }
        var material = Data()
        for url in [configURL, policyURL, encoderURL, contextURL, vocabularyURL] {
            material.append(Data(try AdModelReleaseLayout.contentSHA256(url, fileManager: fileManager).utf8))
        }
        let identity = "bundled-beta-" + SHA256.hash(data: material).map { String(format: "%02x", $0) }.joined()
        let adapter = AdEpisodeAdapter(
            encoder: CoreMLModelBox(try Self.loadModel(at: encoderURL, units: units)),
            context: CoreMLModelBox(try Self.loadModel(at: contextURL, units: units)),
            tokenizer: try WordPiece(vocabularyURL: vocabularyURL, bertCompatible: true), config: config)
        let snapshot = AdDetectionReleaseSnapshot(policy: policy, adapter: adapter, identity: identity)
        betaCache = (units, snapshot, config)
        return (snapshot, config)
    }

    func activateRelease(from stagedDirectory: URL) throws {
        let diagnosticSpan = DiagnosticSpan.begin("AdModel.AdModelStore.activateRelease")
        defer { diagnosticSpan?.end() }
        Diagnostics.emit("model.activation", outcome: "started")
        _ = try AdModelReleaseLayout.activate(
            stagedDirectory: stagedDirectory,
            activeDirectory: modelsDirectory,
            fileManager: fileManager
        ) { [self] candidate in
            try validateUsableRelease(at: candidate)
        }
        cached = nil
        cachedValidation = nil
        contextCache = nil
        verifierCache = nil
    }

    private var tokenizerVocabularyURL: URL {
        modelsDirectory.appending(path: "tokenizer/vocab.txt")
    }

    func availability() -> AdModelAvailability {
        do {
            if AdModelSettings.refineBoundaries, validatedInstalledRelease() == nil {
                let beta = try bundledBeta()
                return .ready(version: beta.config.modelVersion, experimental: true)
            }
            let loaded = try load()
            // A two-stage release is usable only when both models load.
            _ = try makeAdapter(from: loaded)
            let config = loaded.config
            return .ready(version: config.modelVersion, experimental: config.experimental)
        } catch AdModelStoreError.absent {
            return .absent
        } catch {
            Diagnostics.emit("AdModel.AdModelStore.error", outcome: "failed", error: error)
            return .failed(error.localizedDescription)
        }
    }

    private func loadCachedOrCompile() throws -> (
        model: MLModel, config: AdModelConfig,
        source: AdModelReleaseSource, releaseIdentity: String
    ) {
        let diagnosticSpan = DiagnosticSpan.begin("AdModel.AdModelStore.loadCachedOrCompile")
        defer { diagnosticSpan?.end() }
        if let validated = validatedInstalledRelease() {
            return try loadInstalled(validated: validated)
        }
        return try loadBundled()
    }

    /// A release imported through Settings → Developer. Compiled on first use
    /// and cached next to the package.
    private func loadInstalled(
        validated: AdModelReleaseLayout.Validated
    ) throws -> (
        model: MLModel, config: AdModelConfig,
        source: AdModelReleaseSource, releaseIdentity: String
    ) {
        let diagnosticSpan = DiagnosticSpan.begin("AdModel.AdModelStore.loadInstalled")
        defer { diagnosticSpan?.end() }
        if let cached, cached.source == .installed,
           cached.requestedUnits == Self.preferredComputeUnits,
           cached.releaseIdentity == validated.identity {
            return (cached.model, cached.config, cached.source,
                    cached.releaseIdentity)
        }
        let config = try decodeConfig(at: configURL)

        try fileManager.createDirectory(
            at: modelsDirectory, withIntermediateDirectories: true)
        let packageIdentity = validated.descriptor.modelSHA256
        let markerURL = modelsDirectory.appending(path: ".compiled-source-sha256")
        let compiledIdentity = try? String(
            contentsOf: markerURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let needsCompilation = Self.needsCompilation(
            compiledExists: fileManager.fileExists(atPath: compiledURL.path),
            compiledIdentity: compiledIdentity,
            packageIdentity: packageIdentity)
        if needsCompilation {
            let compiled = try MLModel.compileModel(at: packageURL)
            if compiled.standardizedFileURL != compiledURL.standardizedFileURL {
                let backup = modelsDirectory.appending(path: ".previous.mlmodelc")
                if fileManager.fileExists(atPath: backup.path) {
                    try fileManager.removeItem(at: backup)
                }
                if fileManager.fileExists(atPath: compiledURL.path) {
                    try fileManager.moveItem(at: compiledURL, to: backup)
                }
                do {
                    try fileManager.moveItem(at: compiled, to: compiledURL)
                    try Data((packageIdentity + "\n").utf8)
                        .write(to: markerURL, options: .atomic)
                    try? fileManager.removeItem(at: backup)
                } catch {
                    Diagnostics.emit("AdModel.AdModelStore.error", outcome: "failed", error: error)
                    try? fileManager.removeItem(at: compiledURL)
                    if fileManager.fileExists(atPath: backup.path) {
                        try? fileManager.moveItem(at: backup, to: compiledURL)
                    }
                    throw error
                }
            }
        }

        return try finishLoading(
            compiledAt: compiledURL, config: config,
            source: .installed, releaseIdentity: validated.identity)
    }

    /// The release the app ships with. Xcode compiled the `.mlpackage` at build
    /// time, so the usual path here is a straight load of `AdClassifier.mlmodelc`
    /// with no compile step and nothing to install first.
    private func loadBundled() throws -> (
        model: MLModel, config: AdModelConfig,
        source: AdModelReleaseSource, releaseIdentity: String
    ) {
        let diagnosticSpan = DiagnosticSpan.begin("AdModel.AdModelStore.loadBundled")
        defer { diagnosticSpan?.end() }
        // The signed bundle cannot change during this process. Rehashing its
        // model weights for each availability check/episode defeats the cache.
        if let cached, cached.source == .bundled,
           cached.requestedUnits == Self.preferredComputeUnits {
            return (cached.model, cached.config, cached.source, cached.releaseIdentity)
        }
        guard let bundledConfigURL else {
            throw AdModelStoreError.absent
        }
        let compiled: URL
        if let bundledCompiledURL {
            compiled = bundledCompiledURL
        } else if let bundledPackageURL {
            // Only reached if the package shipped uncompiled. Compile once into
            // the caches directory rather than the bundle, which is read-only.
            compiled = try MLModel.compileModel(at: bundledPackageURL)
        } else {
            throw AdModelStoreError.absent
        }

        let config = try decodeConfig(at: bundledConfigURL)
        var identityMaterial = Data()
        if config.schemaVersion >= 4 {
            guard let context = Bundle.main.url(forResource: "AdEpisode", withExtension: "mlmodelc")
                    ?? Bundle.main.url(forResource: "AdEpisode", withExtension: "mlpackage") else {
                throw AdModelStoreError.missingResource("AdEpisode")
            }
            identityMaterial.append(Data(try AdModelReleaseLayout.contentSHA256(context, fileManager: fileManager).utf8))
        }
        if config.verifierModelSHA256 != nil {
            guard let verifier = Bundle.main.url(forResource: "AdVerifier", withExtension: "mlmodelc")
                ?? Bundle.main.url(forResource: "AdVerifier", withExtension: "mlpackage") else {
                throw AdModelStoreError.missingResource("AdVerifier")
            }
            identityMaterial.append(Data(try AdModelReleaseLayout.contentSHA256(verifier, fileManager: fileManager).utf8))
        }
        identityMaterial.append(Data(try AdModelReleaseLayout.contentSHA256(
            compiled, fileManager: fileManager).utf8))
        identityMaterial.append(Data(try AdModelReleaseLayout.contentSHA256(
            bundledConfigURL, fileManager: fileManager).utf8))
        if let vocabulary = Bundle.main.url(
            forResource: "vocab", withExtension: "txt") {
            identityMaterial.append(Data(try AdModelReleaseLayout.contentSHA256(
                vocabulary, fileManager: fileManager).utf8))
        }
        if let policy = Bundle.main.url(
            forResource: "engine-policy", withExtension: "json",
            subdirectory: "AdModel")
            ?? Bundle.main.url(forResource: "engine-policy", withExtension: "json") {
            identityMaterial.append(Data(try AdModelReleaseLayout.contentSHA256(
                policy, fileManager: fileManager).utf8))
        }
        let releaseIdentity = SHA256.hash(data: identityMaterial)
            .map { String(format: "%02x", $0) }.joined()
        if let cached, cached.source == .bundled,
           cached.requestedUnits == Self.preferredComputeUnits,
           cached.releaseIdentity == releaseIdentity {
            return (cached.model, cached.config, cached.source,
                    cached.releaseIdentity)
        }

        return try finishLoading(
            compiledAt: compiled, config: config,
            source: .bundled, releaseIdentity: releaseIdentity)
    }

    private func bundledPolicyURL() throws -> URL {
        guard let url = Bundle.main.url(
            forResource: "engine-policy", withExtension: "json",
            subdirectory: "AdModel")
            ?? Bundle.main.url(
                forResource: "engine-policy", withExtension: "json")
        else { throw AdEnginePolicyError.missingBundledPolicy }
        return url
    }

    private func validateUsableRelease(at directory: URL) throws {
        let diagnosticSpan = DiagnosticSpan.begin("AdModel.AdModelStore.validateUsableRelease")
        defer { diagnosticSpan?.end() }
        let config = try decodeConfig(at: directory.appending(path: "config.json"))
        if config.schemaVersion >= 4 {
            let contextURL = try MLModel.compileModel(at: directory.appending(path: "AdEpisode.mlpackage"))
            defer { try? fileManager.removeItem(at: contextURL) }
            let settings = MLModelConfiguration()
            settings.computeUnits = .cpuOnly
            _ = try MLModel(contentsOf: contextURL, configuration: settings)
        }
        if config.verifierModelSHA256 != nil {
            let verifierURL = try MLModel.compileModel(at: directory.appending(path: "AdVerifier.mlpackage"))
            defer { try? fileManager.removeItem(at: verifierURL) }
            let settings = MLModelConfiguration(); settings.computeUnits = .cpuOnly
            let model = try MLModel(contentsOf: verifierURL, configuration: settings)
            guard model.modelDescription.inputDescriptionsByName["features"]?.multiArrayConstraint?.shape.map(\.intValue) == [1, 2312],
                  model.modelDescription.outputDescriptionsByName["verification"] != nil else {
                throw AdModelStoreError.invalidBundle
            }
        }
        _ = try WordPiece(vocabularyURL: directory.appending(path: "tokenizer/vocab.txt"))
        _ = try AdEnginePolicy.load(
            from: directory.appending(path: "engine-policy.json"))
        let compiled = try MLModel.compileModel(
            at: directory.appending(path: "AdClassifier.mlpackage"))
        defer { try? fileManager.removeItem(at: compiled) }
        _ = try finishLoading(
            compiledAt: compiled, config: config, source: .installed,
            releaseIdentity: "activation-probe")
        // The probe must not become the process cache before activation.
        cached = nil
    }

    private func finishLoading(
        compiledAt url: URL, config: AdModelConfig,
        source: AdModelReleaseSource, releaseIdentity: String
    ) throws -> (
        model: MLModel, config: AdModelConfig,
        source: AdModelReleaseSource, releaseIdentity: String
    ) {
        // Preparation can cross into background after loading, so the default
        // stays CPU-only: a runtime grant is not GPU permission.
        let units = Self.preferredComputeUnits
        let model = try Self.loadModel(at: url, units: units)
        Diagnostics.emit("model.load", outcome: "succeeded", fields: [
            "compute_units": "\(model.configuration.computeUnits.rawValue)",
            "requested_units": "\(units.rawValue)", "release": releaseIdentity])
        cached = CachedModel(
            model: model,
            config: config,
            releaseIdentity: releaseIdentity,
            source: source,
            requestedUnits: units)
        return (model, config, source, releaseIdentity)
    }

    private func decodeConfig(at url: URL) throws -> AdModelConfig {
        guard fileManager.fileExists(atPath: url.path) else {
            throw AdModelStoreError.missingResource(url.lastPathComponent)
        }
        let config = try JSONDecoder().decode(
            AdModelConfig.self, from: Data(contentsOf: url))
        guard Self.supportedSchemaVersions.contains(config.schemaVersion) else {
            throw AdModelStoreError.unsupportedSchema(config.schemaVersion)
        }
        if config.schemaVersion >= 4 && (config.episodeModelSHA256?.count != 64 || config.windowTokens != 512 || config.strideTokens != 384) {
            throw AdModelStoreError.invalidBundle
        }
        if config.schemaVersion == 5 && (config.startCalibration == nil || config.endCalibration == nil || config.calibration == nil) {
            throw AdModelStoreError.invalidBundle
        }
        if config.verifierModelSHA256 != nil || config.verifierCalibration != nil || config.verifierThreshold != nil {
            guard config.schemaVersion == 5, config.verifierModelSHA256?.count == 64,
                  config.verifierCalibration != nil, let threshold = config.verifierThreshold,
                  threshold.isFinite, (0...1).contains(threshold) else { throw AdModelStoreError.invalidBundle }
        }
        return config
    }

    nonisolated static func needsCompilation(
        compiledExists: Bool,
        compiledIdentity: String?,
        packageIdentity: String
    ) -> Bool {
        !compiledExists || compiledIdentity != packageIdentity
    }

}

private enum AdModelStoreError: LocalizedError {
    case absent
    case invalidBundle
    case missingResource(String)
    case missingModificationDate(String)
    case unsupportedSchema(Int)

    var errorDescription: String? {
        switch self {
        case .absent:
            return "No ad model is installed."
        case .invalidBundle:
            return "The selected folder is not an ad model release."
        case .missingResource(let name):
            return "The installed ad model is missing \(name)."
        case .missingModificationDate(let name):
            return "Could not read the modification date for \(name)."
        case .unsupportedSchema(let version):
            let supported = AdModelStore.supportedSchemaVersions.sorted()
                .map(String.init).joined(separator: ", ")
            return "Unsupported ad model schema version \(version); expected one of \(supported)."
        }
    }
}
