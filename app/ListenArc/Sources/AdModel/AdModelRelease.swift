import AdDetectionCore
import CryptoKit
import Foundation

enum AdModelReleaseSource: Equatable, Sendable {
    case installed
    case bundled
}

/// Content-addressed contract for one model/config/tokenizer/policy release.
/// Descriptor hashes are calculated before activation, so a partially copied
/// or edited release is never mixed with bundled components.
struct AdModelReleaseDescriptor: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let releaseID: String
    let modelSHA256: String
    let configSHA256: String
    let vocabularySHA256: String
    let policySHA256: String
}

enum AdModelReleaseLayout {
    static let descriptorName = "release.json"
    static let packageName = "AdClassifier.mlpackage"
    static let configName = "config.json"
    static let vocabularyPath = "tokenizer/vocab.txt"
    static let policyName = "engine-policy.json"

    struct Validated: Sendable {
        let descriptor: AdModelReleaseDescriptor
        let identity: String
        var isNextGen: Bool = false
        var isModernBERT: Bool = false
    }

    static func validateInstalled(
        at directory: URL,
        fileManager: FileManager = .default
    ) throws -> Validated {
        if fileManager.fileExists(atPath: directory.appending(path: "manifest.json").path) {
            return try validateModernBERT(at: directory, fileManager: fileManager)
        }
        if AdNextGenArtifact.isDeclared(at: directory) {
            return try validateNextGen(at: directory, fileManager: fileManager)
        }
        let package = directory.appending(path: packageName)
        let config = directory.appending(path: configName)
        let vocabulary = directory.appending(path: vocabularyPath)
        let policy = directory.appending(path: policyName)
        for url in [package, config, vocabulary, policy]
        where !fileManager.fileExists(atPath: url.path) {
            throw AdModelReleaseError.missingResource(url.lastPathComponent)
        }

        let actual = AdModelReleaseDescriptor(
            schemaVersion: AdModelReleaseDescriptor.currentSchemaVersion,
            releaseID: "legacy-content-addressed",
            modelSHA256: try contentSHA256(package, fileManager: fileManager),
            configSHA256: try contentSHA256(config, fileManager: fileManager),
            vocabularySHA256: try contentSHA256(vocabulary, fileManager: fileManager),
            policySHA256: try contentSHA256(policy, fileManager: fileManager))
        let descriptorURL = directory.appending(path: descriptorName)
        let descriptor: AdModelReleaseDescriptor
        if fileManager.fileExists(atPath: descriptorURL.path) {
            descriptor = try JSONDecoder().decode(
                AdModelReleaseDescriptor.self, from: Data(contentsOf: descriptorURL))
            guard descriptor.schemaVersion == AdModelReleaseDescriptor.currentSchemaVersion else {
                throw AdModelReleaseError.unsupportedDescriptorSchema(
                    descriptor.schemaVersion)
            }
            guard descriptor.modelSHA256 == actual.modelSHA256,
                  descriptor.configSHA256 == actual.configSHA256,
                  descriptor.vocabularySHA256 == actual.vocabularySHA256,
                  descriptor.policySHA256 == actual.policySHA256 else {
                throw AdModelReleaseError.hashMismatch
            }
        } else {
            // Compatibility for developer releases installed before the
            // descriptor existed. They are still content-addressed at load.
            descriptor = actual
        }
        // For described releases, reject changed bytes before interpreting
        // them. This produces one stable integrity failure for a corrupt or
        // partially updated component instead of leaking whichever parser
        // happened to inspect that component first.
        let decodedConfig = try JSONDecoder().decode(
            AdModelConfig.self, from: Data(contentsOf: config))
        if decodedConfig.schemaVersion >= 4 {
            let episodePackage = directory.appending(path: "AdEpisode.mlpackage")
            guard fileManager.fileExists(atPath: episodePackage.path) else {
                throw AdModelReleaseError.missingResource("AdEpisode.mlpackage")
            }
            guard decodedConfig.episodeModelSHA256 == (try contentSHA256(episodePackage, fileManager: fileManager)) else {
                throw AdModelReleaseError.hashMismatch
            }
        }
        if let expected = decodedConfig.verifierModelSHA256 {
            let verifier = directory.appending(path: "AdVerifier.mlpackage")
            guard expected == (try contentSHA256(verifier, fileManager: fileManager)) else {
                throw AdModelReleaseError.hashMismatch
            }
        }
        _ = try AdEnginePolicy.load(from: policy)
        guard (try Data(contentsOf: vocabulary)).isEmpty == false else {
            throw AdModelReleaseError.emptyVocabulary
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let identityData = try encoder.encode(descriptor)
        return Validated(
            descriptor: descriptor,
            identity: SHA256.hash(data: identityData).hexString)
    }

    private static func validateModernBERT(
        at directory: URL,
        fileManager: FileManager
    ) throws -> Validated {
        let artifact = try ModernBERTArtifactLoader.load(at: directory, requireQualified: true, fileManager: fileManager)
        let policyURL = directory.appending(path: policyName)
        guard fileManager.fileExists(atPath: policyURL.path) else {
            throw AdModelReleaseError.missingResource(policyName)
        }
        _ = try AdEnginePolicy.load(from: policyURL)
        let manifest = directory.appending(path: "manifest.json")
        let descriptor = AdModelReleaseDescriptor(
            schemaVersion: AdModelReleaseDescriptor.currentSchemaVersion,
            releaseID: artifact.manifest.artifactID,
            modelSHA256: artifact.manifest.model.sha256,
            configSHA256: try contentSHA256(manifest, fileManager: fileManager),
            vocabularySHA256: artifact.manifest.tokenizer.sha256,
            policySHA256: try contentSHA256(policyURL, fileManager: fileManager))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Validated(
            descriptor: descriptor,
            identity: SHA256.hash(data: try encoder.encode(descriptor)).hexString,
            isModernBERT: true)
    }

    /// Same descriptor and activation/rollback directory transaction as every
    /// other release. The config hash binds the export report, which in turn
    /// binds encoder, heads, calibration, vocabulary, policies and release gate.
    private static func validateNextGen(at directory: URL, fileManager: FileManager) throws -> Validated {
        let descriptor = try JSONDecoder().decode(AdModelReleaseDescriptor.self,
            from: Data(contentsOf: directory.appending(path: descriptorName)))
        guard descriptor.schemaVersion == AdModelReleaseDescriptor.currentSchemaVersion else {
            throw AdModelReleaseError.unsupportedDescriptorSchema(descriptor.schemaVersion)
        }
        guard descriptor.configSHA256 == (try contentSHA256(directory.appending(path: AdNextGenArtifact.reportName))),
              descriptor.modelSHA256 == (try contentSHA256(directory.appending(path: "AdNextGenScorer.mlpackage"))),
              descriptor.vocabularySHA256 == (try contentSHA256(directory.appending(path: "vocab.txt"))),
              descriptor.policySHA256 == (try contentSHA256(directory.appending(path: policyName))) else {
            throw AdModelReleaseError.hashMismatch
        }
        let artifact = try AdNextGenArtifact(directory: directory, requireQualified: true)
        guard descriptor.releaseID == artifact.config.modelVersion else { throw AdModelReleaseError.hashMismatch }
        _ = try AdEnginePolicy.load(from: directory.appending(path: policyName))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Validated(descriptor: descriptor,
            identity: SHA256.hash(data: try encoder.encode(descriptor)).hexString, isNextGen: true)
    }

    /// Validates a complete staged release, then swaps the directory as one
    /// activation. The last working directory remains available for rollback.
    static func activate(
        stagedDirectory: URL,
        activeDirectory: URL,
        fileManager: FileManager = .default,
        validateUsability: (URL) throws -> Void = { _ in }
    ) throws -> Validated {
        _ = try validateInstalled(at: stagedDirectory, fileManager: fileManager)
        let parent = activeDirectory.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        // Finish a crash-interrupted activation/rollback before replacing any
        // directory. If an active package exists, it must be a validated
        // release; never overwrite an unknown directory as though it were a
        // known-good rollback point.
        try recoverInterruptedActivation(activeDirectory: activeDirectory, fileManager: fileManager)
        if fileManager.fileExists(atPath: activeDirectory.path) {
            _ = try validateInstalled(at: activeDirectory, fileManager: fileManager)
        }
        let candidate = parent.appending(
            path: ".model-activation-\(UUID().uuidString)")
        let previous = parent.appending(path: "models.previous")
        try fileManager.copyItem(at: stagedDirectory, to: candidate)
        do {
            let validated = try validateInstalled(at: candidate, fileManager: fileManager)
            // Hash/schema validation is necessary but not sufficient: a corrupt
            // Core ML package can be internally self-consistent. The store
            // supplies a compiler/loader probe here before the active reference
            // changes, so an unusable candidate cannot evict a working release.
            try validateUsability(candidate)
            if fileManager.fileExists(atPath: previous.path) {
                try fileManager.removeItem(at: previous)
            }
            if fileManager.fileExists(atPath: activeDirectory.path) {
                try fileManager.moveItem(at: activeDirectory, to: previous)
            }
            do {
                try fileManager.moveItem(at: candidate, to: activeDirectory)
            } catch {
                if fileManager.fileExists(atPath: previous.path),
                   !fileManager.fileExists(atPath: activeDirectory.path) {
                    try? fileManager.moveItem(at: previous, to: activeDirectory)
                }
                throw error
            }
            return validated
        } catch {
            try? fileManager.removeItem(at: candidate)
            throw error
        }
    }

    /// Complete an interrupted directory activation before selecting a
    /// release. Moving active → previous and candidate → active cannot be one
    /// filesystem operation; if the process dies in that small window, the
    /// last validated active release is in `models.previous`. Recovery is
    /// intentionally idempotent and happens before every installed selection.
    static func recoverInterruptedActivation(
        activeDirectory: URL,
        fileManager: FileManager = .default
    ) throws {
        try recoverInterruptedRollback(activeDirectory: activeDirectory, fileManager: fileManager)
        if (try? validateInstalled(
            at: activeDirectory, fileManager: fileManager)) != nil {
            return
        }
        let previous = activeDirectory.deletingLastPathComponent()
            .appending(path: "models.previous")
        guard (try? validateInstalled(at: previous, fileManager: fileManager)) != nil
        else { return }

        if fileManager.fileExists(atPath: activeDirectory.path) {
            let invalid = activeDirectory.deletingLastPathComponent()
                .appending(path: ".invalid-models-\(UUID().uuidString)")
            try fileManager.moveItem(at: activeDirectory, to: invalid)
            do {
                try fileManager.moveItem(at: previous, to: activeDirectory)
                try? fileManager.removeItem(at: invalid)
            } catch {
                try? fileManager.moveItem(at: invalid, to: activeDirectory)
                throw error
            }
        } else {
            try fileManager.moveItem(at: previous, to: activeDirectory)
        }
    }

    /// Explicitly swap the last validated release back into service. Both
    /// sides are probed before mutation, and failures restore the original
    /// active/previous pair. No model bytes are deleted by this operation.
    @discardableResult
    static func rollback(
        activeDirectory: URL,
        fileManager: FileManager = .default,
        validateUsability: (URL) throws -> Void = { _ in }
    ) throws -> Validated {
        try recoverInterruptedActivation(activeDirectory: activeDirectory, fileManager: fileManager)
        let parent = activeDirectory.deletingLastPathComponent()
        let previous = parent.appending(path: "models.previous")
        let staging = parent.appending(path: ".models-rollback-in-progress")
        guard !fileManager.fileExists(atPath: staging.path) else {
            throw AdModelReleaseError.rollbackInProgress
        }
        guard fileManager.fileExists(atPath: activeDirectory.path),
              fileManager.fileExists(atPath: previous.path) else {
            throw AdModelReleaseError.rollbackUnavailable
        }
        _ = try validateInstalled(at: activeDirectory, fileManager: fileManager)
        let previousValidated = try validateInstalled(at: previous, fileManager: fileManager)
        try validateUsability(previous)

        try fileManager.moveItem(at: activeDirectory, to: staging)
        do {
            try fileManager.moveItem(at: previous, to: activeDirectory)
            let restored = try validateInstalled(at: activeDirectory, fileManager: fileManager)
            guard restored.identity == previousValidated.identity else {
                throw AdModelReleaseError.hashMismatch
            }
            try validateUsability(activeDirectory)
            try fileManager.moveItem(at: staging, to: previous)
            return restored
        } catch {
            // Best-effort transactional recovery. Keep both directories if a
            // filesystem error prevents a full swap; never remove either one.
            if fileManager.fileExists(atPath: activeDirectory.path),
               !fileManager.fileExists(atPath: previous.path) {
                try? fileManager.moveItem(at: activeDirectory, to: previous)
            }
            if fileManager.fileExists(atPath: staging.path),
               !fileManager.fileExists(atPath: activeDirectory.path) {
                try? fileManager.moveItem(at: staging, to: activeDirectory)
            }
            throw error
        }
    }

    private static func recoverInterruptedRollback(
        activeDirectory: URL,
        fileManager: FileManager
    ) throws {
        let parent = activeDirectory.deletingLastPathComponent()
        let previous = parent.appending(path: "models.previous")
        let staging = parent.appending(path: ".models-rollback-in-progress")
        guard fileManager.fileExists(atPath: staging.path),
              (try? validateInstalled(at: staging, fileManager: fileManager)) != nil else { return }

        let activeValid = (try? validateInstalled(at: activeDirectory, fileManager: fileManager)) != nil
        let previousValid = (try? validateInstalled(at: previous, fileManager: fileManager)) != nil
        if !activeValid, previousValid {
            try fileManager.moveItem(at: previous, to: activeDirectory)
            try fileManager.moveItem(at: staging, to: previous)
        } else if activeValid, !fileManager.fileExists(atPath: previous.path) {
            try fileManager.moveItem(at: staging, to: previous)
        }
    }

    static func contentSHA256(
        _ url: URL, fileManager: FileManager = .default
    ) throws -> String {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw AdModelReleaseError.missingResource(url.lastPathComponent)
        }
        var digest = SHA256()
        func hashFile(_ file: URL) throws {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            // Each chunk is autoreleased; without a per-chunk pool a 600 MB
            // model stays resident until the enclosing task ends, and the
            // several validations of one install exhausted device memory.
            while try autoreleasepool(invoking: {
                guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else { return false }
                digest.update(data: chunk)
                return true
            }) {}
        }
        if isDirectory.boolValue {
            let keys: [URLResourceKey] = [.isRegularFileKey]
            let files = try fileManager.contentsOfDirectory(
                at: url, includingPropertiesForKeys: keys).filter {
                    try $0.resourceValues(forKeys: Set(keys)).isRegularFile == true
                }
            let enumerator = fileManager.enumerator(
                at: url, includingPropertiesForKeys: keys)
            var descendants = files
            while let child = enumerator?.nextObject() as? URL {
                if try child.resourceValues(forKeys: Set(keys)).isRegularFile == true {
                    descendants.append(child)
                }
            }
            let unique = Dictionary(grouping: descendants, by: \.standardizedFileURL)
                .compactMap(\.key)
                .sorted { $0.path < $1.path }
            for file in unique {
                let relative = String(file.path.dropFirst(url.path.count))
                digest.update(data: Data(relative.utf8))
                digest.update(data: Data([0]))
                try hashFile(file)
                digest.update(data: Data([0]))
            }
        } else {
            try hashFile(url)
        }
        return digest.finalize().hexString
    }

    /// Cheap invalidation key used between full content validations. It walks
    /// every release file (not just the directory mtime), so ordinary in-place
    /// edits to weights or vocabulary invalidate the cache without re-reading
    /// the 32 MB package for every episode. Activation also clears the cache;
    /// full SHA-256 validation remains mandatory on first load and every key
    /// change.
    static func metadataFingerprint(
        at directory: URL, fileManager: FileManager = .default
    ) throws -> String {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .fileSizeKey, .contentModificationDateKey
        ]
        guard let enumerator = fileManager.enumerator(
            at: directory, includingPropertiesForKeys: Array(keys))
        else { throw AdModelReleaseError.missingResource(directory.lastPathComponent) }
        var records: [String] = []
        while let child = enumerator.nextObject() as? URL {
            let values = try child.resourceValues(forKeys: keys)
            guard values.isRegularFile == true else { continue }
            let relative = String(child.path.dropFirst(directory.path.count))
            let nanos = Int64(
                (values.contentModificationDate?.timeIntervalSince1970 ?? 0)
                    * 1_000_000_000)
            records.append("\(relative)\u{0}\(values.fileSize ?? -1)\u{0}\(nanos)")
        }
        guard !records.isEmpty else {
            throw AdModelReleaseError.missingResource(directory.lastPathComponent)
        }
        return SHA256.hash(data: Data(records.sorted().joined(separator: "\u{1}").utf8))
            .hexString
    }
}

private extension SHA256.Digest {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

enum AdModelReleaseError: LocalizedError {
    case missingResource(String)
    case unsupportedDescriptorSchema(Int)
    case hashMismatch
    case emptyVocabulary
    case rollbackUnavailable
    case rollbackInProgress

    var errorDescription: String? {
        switch self {
        case .missingResource(let name): return "The model release is missing \(name)."
        case .unsupportedDescriptorSchema(let version):
            return "Unsupported model release descriptor schema \(version)."
        case .hashMismatch: return "The model release does not match its descriptor hashes."
        case .emptyVocabulary: return "The model release vocabulary is empty."
        case .rollbackUnavailable: return "No validated previous model release is available to restore."
        case .rollbackInProgress: return "A previous model rollback transaction must be recovered first."
        }
    }
}
