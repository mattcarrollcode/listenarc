import AdDetectionCore
import Foundation

typealias AdEnginePolicy = AdDetectionCore.AdEnginePolicy
typealias AdEnginePolicyError = AdDetectionCore.AdEnginePolicyError

/// App-owned selection and cache for the pure package's policy value.
actor AdEnginePolicyStore {
    static let shared = AdEnginePolicyStore()

    private let importedURL: URL
    private let bundle: Bundle
    private struct Cached: Sendable {
        let url: URL
        let contentIdentity: String
        let policy: AdEnginePolicy
    }
    private var cached: Cached?

    init(importedURL: URL = URL.documentsDirectory
        .appending(path: "models/engine-policy.json"),
         bundle: Bundle = .main) {
        self.importedURL = importedURL
        self.bundle = bundle
    }

    func load() throws -> AdEnginePolicy {
        let manager = FileManager.default
        let selectedURL: URL
        // Model, config, tokenizer, and policy select as one release. A stray
        // imported policy (or vocabulary) must not be paired with bundled
        // components, and a malformed installed release falls back as a unit.
        let installedDirectory = importedURL.deletingLastPathComponent()
        try? AdModelReleaseLayout.recoverInterruptedActivation(
            activeDirectory: installedDirectory, fileManager: manager)
        let imported = (try? AdModelReleaseLayout.validateInstalled(
            at: installedDirectory,
            fileManager: manager)) != nil
        if imported {
            selectedURL = importedURL
        } else {
            let candidates = [bundle, Bundle.main]
                + Bundle.allBundles + Bundle.allFrameworks
            guard let bundledURL = candidates.lazy.compactMap({ candidate in
                candidate.url(
                    forResource: "engine-policy", withExtension: "json",
                    subdirectory: "AdModel")
                    ?? candidate.url(
                        forResource: "engine-policy", withExtension: "json")
            }).first else {
                throw AdEnginePolicyError.missingBundledPolicy
            }
            selectedURL = bundledURL
        }

        let contentIdentity: String
        do {
            contentIdentity = try AdModelReleaseLayout.contentSHA256(
                selectedURL, fileManager: manager)
        } catch {
            if imported { throw AdEnginePolicyError.unreadable(selectedURL) }
            throw AdEnginePolicyError.missingBundledPolicy
        }
        if let cached, cached.url == selectedURL,
           cached.contentIdentity == contentIdentity {
            return cached.policy
        }

        do {
            let policy = try AdEnginePolicy.load(from: selectedURL)
            cached = Cached(
                url: selectedURL,
                contentIdentity: contentIdentity,
                policy: policy)
            return policy
        } catch {
            cached = nil
            if imported {
                if case AdEnginePolicyError.invalidValues = error {
                    throw AdEnginePolicyError.invalidValues
                }
                throw AdEnginePolicyError.unreadable(importedURL)
            }
            if case AdEnginePolicyError.invalidValues = error {
                throw AdEnginePolicyError.invalidValues
            }
            throw AdEnginePolicyError.missingBundledPolicy
        }
    }

    func reload() throws -> AdEnginePolicy {
        cached = nil
        return try load()
    }
}
