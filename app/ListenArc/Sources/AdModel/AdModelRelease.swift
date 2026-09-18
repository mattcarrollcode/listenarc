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
    }

    static func validateInstalled(
        at directory: URL,
        fileManager: FileManager = .default
    ) throws -> Validated {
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

    static func contentSHA256(
        _ url: URL, fileManager: FileManager = .default
    ) throws -> String {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw AdModelReleaseError.missingResource(url.lastPathComponent)
        }
        var digest = SHA256()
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
                digest.update(data: try Data(contentsOf: file))
                digest.update(data: Data([0]))
            }
        } else {
            digest.update(data: try Data(contentsOf: url))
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

    var errorDescription: String? {
        switch self {
        case .missingResource(let name): return "The model release is missing \(name)."
        case .unsupportedDescriptorSchema(let version):
            return "Unsupported model release descriptor schema \(version)."
        case .hashMismatch: return "The model release does not match its descriptor hashes."
        case .emptyVocabulary: return "The model release vocabulary is empty."
        }
    }
}
