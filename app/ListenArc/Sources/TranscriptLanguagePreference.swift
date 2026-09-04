import Foundation

/// Owns the persisted BCP-47 values offered by podcast settings and the locale
/// priority used by transcription. An explicit podcast choice is authoritative:
/// if unavailable, fall back to English rather than silently using the device's
/// different language. Automatic mode tries the device locale, then English.
enum TranscriptLanguagePreference {
    struct Option: Identifiable, Sendable, Equatable {
        let selection: String
        let title: String
        var id: String { selection }
    }

    static let automaticSelection = "automatic"
    static let options = [
        Option(selection: automaticSelection, title: "Automatic"),
        Option(selection: "en-US", title: "English (US)"),
        Option(selection: "en-GB", title: "English (UK)"),
        Option(selection: "es", title: "Spanish"),
        Option(selection: "fr", title: "French"),
        Option(selection: "de", title: "German")
    ]

    static func selection(for languageCode: String?) -> String {
        normalized(languageCode) ?? automaticSelection
    }

    static func storedCode(for selection: String) -> String? {
        let value = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != automaticSelection else { return nil }
        return value
    }

    static func candidates(
        languageCode: String?, deviceLocale: Locale
    ) -> [Locale] {
        let preferred = normalized(languageCode).map(Locale.init(identifier:))
            ?? deviceLocale
        let fallback = Locale(identifier: "en_US")
        var seen = Set<String>()
        return [preferred, fallback].filter {
            seen.insert(identifier($0)).inserted
        }
    }

    static func resolveSupportedLocale(
        languageCode: String?,
        deviceLocale: Locale,
        lookup: (Locale) async -> Locale?
    ) async -> Locale? {
        for candidate in candidates(
            languageCode: languageCode, deviceLocale: deviceLocale) {
            if let supported = await lookup(candidate) { return supported }
        }
        return nil
    }

    static func identifier(_ locale: Locale) -> String {
        locale.identifier(.bcp47)
    }

    private static func normalized(_ languageCode: String?) -> String? {
        guard let languageCode else { return nil }
        let value = languageCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != automaticSelection else { return nil }
        return value
    }
}
