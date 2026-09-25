import Foundation

/// Persistent opt-in is intentionally inert unless a qualified artifact is
/// present. A qualified artifact is eligible by default; the current release
/// remains selected only when no qualified ModernBERT artifact is installed.
enum ModernBERTFeatureFlag {
    static let key = "adModelModernBERTEnabled"
    static let defaultEnabled = true

    static func registerDefaults(_ defaults: UserDefaults = .standard) {
        defaults.register(defaults: [key: defaultEnabled])
    }

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? defaultEnabled
    }
}

enum AdModelRuntime: String, Equatable, Sendable {
    case currentRelease
    case modernBERT
}

/// Selection is a compatibility seam for callers that need to inspect runtime
/// eligibility. `AdModelStore` performs the authoritative content-addressed
/// selection and consumes a qualified artifact directly.
enum ModernBERTRuntimeSelection {
    static let defaultRuntime: AdModelRuntime = .currentRelease

    static func resolve(
        featureEnabled: Bool,
        artifact: ModernBERTValidatedArtifact?
    ) -> AdModelRuntime {
        guard featureEnabled, let artifact, artifact.isReleaseEligible else {
            return defaultRuntime
        }
        return .modernBERT
    }

    /// Invalid, absent, or unqualified artifacts all preserve the current
    /// release. An explicit user opt-out still preserves that release.
    static func resolve(
        featureEnabled: Bool,
        artifactDirectory: URL?,
        loader: (URL) throws -> ModernBERTValidatedArtifact = { url in
            try ModernBERTArtifactLoader.load(at: url, requireQualified: true)
        }
    ) -> AdModelRuntime {
        guard featureEnabled, let artifactDirectory else { return defaultRuntime }
        return resolve(featureEnabled: true, artifact: try? loader(artifactDirectory))
    }
}
