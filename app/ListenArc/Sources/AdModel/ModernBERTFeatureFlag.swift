import Foundation

/// User opt-out for the ModernBERT ad model (on by default). With it off, or
/// with no selectable release installed, detection uses the lexical engine.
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
