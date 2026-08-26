import CoreML
import Foundation
import os

struct AdModelConfig: Codable, Sendable {
    let schemaVersion: Int
    let modelVersion: String
    let experimental: Bool
    let gatePassed: Bool
    let failedCriteria: [String]
    let windowTokens: Int
    let strideTokens: Int
    let threshold: Double
    let mergeGapLines: Int
    let minBlockSec: Double
    /// Optional release calibration. Older v2 bundles intentionally omit
    /// this field and therefore remain uncalibrated/shadow-only.
    var calibration: AdModelCalibration? = nil
}

extension AdModelConfig {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, modelVersion, experimental, gatePassed, failedCriteria
        case windowTokens, strideTokens, threshold, mergeGapLines, minBlockSec, calibration
    }

    /// Calibration was added after the shipped v2 release. Decode it with
    /// `decodeIfPresent` so existing bundles remain valid while malformed
    /// calibration metadata still fails closed through its validating decoder.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        modelVersion = try container.decode(String.self, forKey: .modelVersion)
        experimental = try container.decode(Bool.self, forKey: .experimental)
        gatePassed = try container.decode(Bool.self, forKey: .gatePassed)
        failedCriteria = try container.decode([String].self, forKey: .failedCriteria)
        windowTokens = try container.decode(Int.self, forKey: .windowTokens)
        strideTokens = try container.decode(Int.self, forKey: .strideTokens)
        threshold = try container.decode(Double.self, forKey: .threshold)
        mergeGapLines = try container.decode(Int.self, forKey: .mergeGapLines)
        minBlockSec = try container.decode(Double.self, forKey: .minBlockSec)
        calibration = try container.decodeIfPresent(
            AdModelCalibration.self, forKey: .calibration)
    }
}

enum AdModelAvailability: Sendable {
    case absent
    case ready(version: String, experimental: Bool)
    case failed(String)
}

actor AdModelStore {
    static let shared = AdModelStore()

    private struct CachedModel {
        let model: MLModel
        let config: AdModelConfig
        let packageDate: Date
        let configDate: Date
    }

    /// Where the release being used came from. An imported release always wins
    /// so the Developer importer can still swap in a new model without a
    /// rebuild; otherwise the app falls back to the copy it ships with, which
    /// Xcode has already compiled to `.mlmodelc` inside the bundle.
    private enum Source {
        case installed
        case bundled
    }

    private let fileManager = FileManager.default
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "ListenArc",
        category: "AdModel")
    private var cached: CachedModel?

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

    private var source: Source {
        fileManager.fileExists(atPath: packageURL.path) ? .installed : .bundled
    }

    /// Loads the model and its release metadata. The model stays in this
    /// actor so repeated inference passes do not compile or reload it.
    ///
    /// `MLModel` is not `Sendable`, so this stays isolated to the actor and
    /// callers get a detector from `makeDetector()` instead.
    private func load() throws -> (model: MLModel, config: AdModelConfig) {
        do {
            return try loadCachedOrCompile()
        } catch AdModelStoreError.absent {
            throw AdModelStoreError.absent
        } catch {
            logger.error("Ad model unavailable: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    /// Builds a detector around the cached model without letting the
    /// non-`Sendable` `MLModel` cross an isolation boundary. `AdModelDetector`
    /// is an actor, so handing that back is safe where handing back the model
    /// is not.
    func makeDetector() throws -> AdModelDetector {
        let loaded = try load()
        guard loaded.config.schemaVersion == 2 else {
            throw AdModelStoreError.unsupportedSchema(loaded.config.schemaVersion)
        }
        return try makeDetector(model: loaded.model, config: loaded.config)
    }

    /// Builds the model adapter consumed by the ad engine. Keep schema
    /// routing here so adding a future release only adds an adapter and a
    /// switch case; model-specific details never leak into the engine.
    func makeAdapter() throws -> any AdModelAdapter {
        let loaded = try load()
        switch loaded.config.schemaVersion {
        case 2:
            let detector = try makeDetector(model: loaded.model, config: loaded.config)
            return AdModelV2Adapter(detector: detector, config: loaded.config)
        default:
            throw AdModelStoreError.unsupportedSchema(loaded.config.schemaVersion)
        }
    }

    private func makeDetector(model: MLModel, config: AdModelConfig) throws -> AdModelDetector {
        let installedVocabulary = tokenizerVocabularyURL
        let tokenizer = fileManager.fileExists(atPath: installedVocabulary.path)
            ? try WordPiece(vocabularyURL: installedVocabulary)
            : try WordPiece()
        return AdModelDetector(
            model: CoreMLModelBox(model), tokenizer: tokenizer, config: config)
    }

    /// The config a caller needs for reporting, without the model attached.
    func configuration() throws -> AdModelConfig {
        try load().config
    }

    private var tokenizerVocabularyURL: URL {
        modelsDirectory.appending(path: "tokenizer/vocab.txt")
    }

    func availability() -> AdModelAvailability {
        do {
            let (_, config) = try load()
            return .ready(version: config.modelVersion, experimental: config.experimental)
        } catch AdModelStoreError.absent {
            return .absent
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Replaces the installed release with the runtime resources that are
    /// intentionally kept outside the app bundle. engine-policy.json is
    /// optional so older releases continue to install, but is copied when a
    /// release supplies one.
    func installBundle(from sourceDirectory: URL) throws {
        let requiredNames = ["AdClassifier.mlpackage", "config.json", "tokenizer"]
        let optionalNames = ["engine-policy.json"]
        let sources = requiredNames.map { sourceDirectory.appending(path: $0) }
        guard sources.allSatisfy({ fileManager.fileExists(atPath: $0.path) }) else {
            throw AdModelStoreError.invalidBundle
        }

        try fileManager.createDirectory(
            at: modelsDirectory, withIntermediateDirectories: true)

        cached = nil
        if fileManager.fileExists(atPath: compiledURL.path) {
            try fileManager.removeItem(at: compiledURL)
        }

        for name in requiredNames {
            let source = sourceDirectory.appending(path: name)
            let destination = modelsDirectory.appending(path: name)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.copyItem(at: source, to: destination)
        }

        for name in optionalNames {
            let source = sourceDirectory.appending(path: name)
            let destination = modelsDirectory.appending(path: name)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            if fileManager.fileExists(atPath: source.path) {
                try fileManager.copyItem(at: source, to: destination)
            }
        }
    }

    private func loadCachedOrCompile() throws -> (model: MLModel, config: AdModelConfig) {
        switch source {
        case .installed:
            return try loadInstalled()
        case .bundled:
            return try loadBundled()
        }
    }

    /// A release imported through Settings → Developer. Compiled on first use
    /// and cached next to the package.
    private func loadInstalled() throws -> (model: MLModel, config: AdModelConfig) {
        let config = try decodeConfig(at: configURL)
        let packageDate = try modificationDate(of: packageURL)
        let configDate = try modificationDate(of: configURL)

        if let cached,
           cached.packageDate == packageDate,
           cached.configDate == configDate {
            return (cached.model, cached.config)
        }

        try fileManager.createDirectory(
            at: modelsDirectory, withIntermediateDirectories: true)
        let needsCompilation: Bool
        if fileManager.fileExists(atPath: compiledURL.path) {
            needsCompilation = try modificationDate(of: compiledURL) <= packageDate
        } else {
            needsCompilation = true
        }
        if needsCompilation {
            let compiled = try MLModel.compileModel(at: packageURL)
            if compiled.standardizedFileURL != compiledURL.standardizedFileURL,
               fileManager.fileExists(atPath: compiledURL.path) {
                try fileManager.removeItem(at: compiledURL)
            }
            if compiled.standardizedFileURL != compiledURL.standardizedFileURL {
                try fileManager.moveItem(at: compiled, to: compiledURL)
            }
        }

        return try finishLoading(
            compiledAt: compiledURL, config: config,
            packageDate: packageDate, configDate: configDate)
    }

    /// The release the app ships with. Xcode compiled the `.mlpackage` at build
    /// time, so the usual path here is a straight load of `AdClassifier.mlmodelc`
    /// with no compile step and nothing to install first.
    private func loadBundled() throws -> (model: MLModel, config: AdModelConfig) {
        guard let bundledConfigURL else {
            throw AdModelStoreError.absent
        }
        let config = try decodeConfig(at: bundledConfigURL)
        let configDate = try modificationDate(of: bundledConfigURL)

        let compiled: URL
        let packageDate: Date
        if let bundledCompiledURL {
            compiled = bundledCompiledURL
            packageDate = try modificationDate(of: bundledCompiledURL)
        } else if let bundledPackageURL {
            // Only reached if the package shipped uncompiled. Compile once into
            // the caches directory rather than the bundle, which is read-only.
            packageDate = try modificationDate(of: bundledPackageURL)
            if let cached, cached.packageDate == packageDate,
               cached.configDate == configDate {
                return (cached.model, cached.config)
            }
            compiled = try MLModel.compileModel(at: bundledPackageURL)
        } else {
            throw AdModelStoreError.absent
        }

        if let cached, cached.packageDate == packageDate,
           cached.configDate == configDate {
            return (cached.model, cached.config)
        }

        return try finishLoading(
            compiledAt: compiled, config: config,
            packageDate: packageDate, configDate: configDate)
    }

    private func finishLoading(
        compiledAt url: URL, config: AdModelConfig,
        packageDate: Date, configDate: Date
    ) throws -> (model: MLModel, config: AdModelConfig) {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let model = try MLModel(contentsOf: url, configuration: configuration)
        cached = CachedModel(
            model: model,
            config: config,
            packageDate: packageDate,
            configDate: configDate)
        return (model, config)
    }

    private func decodeConfig(at url: URL) throws -> AdModelConfig {
        guard fileManager.fileExists(atPath: url.path) else {
            throw AdModelStoreError.missingResource(url.lastPathComponent)
        }
        let config = try JSONDecoder().decode(
            AdModelConfig.self, from: Data(contentsOf: url))
        return config
    }

    private func modificationDate(of url: URL) throws -> Date {
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
        guard let date = values.contentModificationDate else {
            throw AdModelStoreError.missingModificationDate(url.lastPathComponent)
        }
        return date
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
            return "Unsupported ad model schema version \(version); expected 2."
        }
    }
}
