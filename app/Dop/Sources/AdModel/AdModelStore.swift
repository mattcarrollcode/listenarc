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
        let tokenizer = try WordPiece(vocabularyURL: tokenizerVocabularyURL)
        return AdModelDetector(
            model: CoreMLModelBox(loaded.model), tokenizer: tokenizer, config: loaded.config)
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

    /// Replaces the installed release with the three runtime resources that
    /// are intentionally kept outside the app bundle.
    func installBundle(from sourceDirectory: URL) throws {
        let names = ["AdClassifier.mlpackage", "config.json", "tokenizer"]
        let sources = names.map { sourceDirectory.appending(path: $0) }
        guard sources.allSatisfy({ fileManager.fileExists(atPath: $0.path) }) else {
            throw AdModelStoreError.invalidBundle
        }

        try fileManager.createDirectory(
            at: modelsDirectory, withIntermediateDirectories: true)

        cached = nil
        if fileManager.fileExists(atPath: compiledURL.path) {
            try fileManager.removeItem(at: compiledURL)
        }

        for name in names {
            let source = sourceDirectory.appending(path: name)
            let destination = modelsDirectory.appending(path: name)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.copyItem(at: source, to: destination)
        }
    }

    private func loadCachedOrCompile() throws -> (model: MLModel, config: AdModelConfig) {
        guard fileManager.fileExists(atPath: packageURL.path) else {
            cached = nil
            throw AdModelStoreError.absent
        }

        let config = try decodeConfig()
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

        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        cached = CachedModel(
            model: model,
            config: config,
            packageDate: packageDate,
            configDate: configDate)
        return (model, config)
    }

    private func decodeConfig() throws -> AdModelConfig {
        guard fileManager.fileExists(atPath: configURL.path) else {
            throw AdModelStoreError.missingResource("config.json")
        }
        let config = try JSONDecoder().decode(
            AdModelConfig.self, from: Data(contentsOf: configURL))
        guard config.schemaVersion == 2 else {
            throw AdModelStoreError.unsupportedSchema(config.schemaVersion)
        }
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
