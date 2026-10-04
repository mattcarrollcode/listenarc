import XCTest
@testable import ListenArc

@MainActor
final class R4PreferencesTests: XCTestCase {
    func testAppModelReadsRegisteredDefaultsAndPersistsSharedPreferences() throws {
        let suiteName = "ListenArcTests.r4-preferences.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        AppDefaults.register(defaults)

        let model = AppModel(defaults: defaults)
        XCTAssertTrue(model.autoPrepareQueuedEpisodes)
        XCTAssertFalse(model.prepareOnlyWhileCharging)
        XCTAssertTrue(model.addsToQueueTop)

        model.autoPrepareQueuedEpisodes = false
        model.prepareOnlyWhileCharging = true
        model.addsToQueueTop = false

        XCTAssertFalse(defaults.bool(
            forKey: AppDefaults.autoPrepareQueuedEpisodesKey))
        XCTAssertTrue(defaults.bool(
            forKey: AppDefaults.prepareOnlyWhileChargingKey))
        XCTAssertFalse(defaults.bool(forKey: AppDefaults.addToQueueTopKey))
    }

    func testFormattingCompatibilityLivesAtSharedBoundary() {
        XCTAssertEqual(formatTime(0), "0:00")
        XCTAssertEqual(formatTime(65), "1:05")
        XCTAssertEqual(formatTime(3_723.9), "1:02:03")
        XCTAssertEqual(formatTime(.nan), "0:00")
        XCTAssertEqual(formatTime(.infinity), "0:00")
        XCTAssertEqual(formatTime(.greatestFiniteMagnitude), "0:00")
        XCTAssertEqual(formatTime(Double(Int.max)), "0:00")
        XCTAssertEqual(formatTime(3_600 * 3_000_000_000), "3000000000:00:00")
        XCTAssertEqual(formatDurationShort(0), "")
        XCTAssertEqual(formatDurationShort(59), "0 min")
        XCTAssertEqual(formatDurationShort(3_900), "1h 5m")
        XCTAssertEqual(formatDurationShort(.nan), "")
        XCTAssertEqual(formatDurationShort(.infinity), "")
        XCTAssertEqual(formatDurationShort(.greatestFiniteMagnitude), "")
        XCTAssertNil(Estimates.format(.greatestFiniteMagnitude))
    }

    func testLanguageSelectionMapsAutomaticToNilAndKeepsBCP47Codes() {
        XCTAssertEqual(
            TranscriptLanguagePreference.selection(for: nil),
            TranscriptLanguagePreference.automaticSelection)
        XCTAssertNil(TranscriptLanguagePreference.storedCode(
            for: TranscriptLanguagePreference.automaticSelection))
        XCTAssertNil(TranscriptLanguagePreference.storedCode(for: "  "))
        XCTAssertEqual(
            TranscriptLanguagePreference.storedCode(for: " en-GB "), "en-GB")
        XCTAssertEqual(
            TranscriptLanguagePreference.options.map(\.selection),
            ["automatic", "en-US", "en-GB", "es", "fr", "de"])
    }

    func testExplicitPodcastLanguageWinsWhenDeviceLanguageDiffers() async {
        let lookup = SupportedLocaleLookup(supported: ["es"])

        let locale = await TranscriptLanguagePreference.resolveSupportedLocale(
            languageCode: "es",
            deviceLocale: Locale(identifier: "de_DE")
        ) { candidate in
            await lookup.resolve(candidate)
        }

        let requested = await lookup.requestedIdentifiers()
        XCTAssertEqual(locale.map(TranscriptLanguagePreference.identifier), "es")
        XCTAssertEqual(requested, ["es"])
    }

    func testUnsupportedExplicitLanguageFallsBackToEnglishNotDeviceLocale() async {
        let english = TranscriptLanguagePreference.identifier(
            Locale(identifier: "en_US"))
        let french = TranscriptLanguagePreference.identifier(
            Locale(identifier: "fr_FR"))
        let german = TranscriptLanguagePreference.identifier(
            Locale(identifier: "de_DE"))
        let lookup = SupportedLocaleLookup(supported: [english])

        let locale = await TranscriptLanguagePreference.resolveSupportedLocale(
            languageCode: "fr_FR",
            deviceLocale: Locale(identifier: "de_DE")
        ) { candidate in
            await lookup.resolve(candidate)
        }

        let requested = await lookup.requestedIdentifiers()
        XCTAssertEqual(locale.map(TranscriptLanguagePreference.identifier), english)
        XCTAssertEqual(requested, [french, english])
        XCTAssertFalse(requested.contains(german))
    }

    func testAutomaticLanguageUsesSupportedDeviceLocaleBeforeEnglish() async {
        let german = TranscriptLanguagePreference.identifier(
            Locale(identifier: "de_DE"))
        let lookup = SupportedLocaleLookup(supported: [german])

        let locale = await TranscriptLanguagePreference.resolveSupportedLocale(
            languageCode: nil,
            deviceLocale: Locale(identifier: "de_DE")
        ) { candidate in
            await lookup.resolve(candidate)
        }

        let requested = await lookup.requestedIdentifiers()
        XCTAssertEqual(locale.map(TranscriptLanguagePreference.identifier), german)
        XCTAssertEqual(requested, [german])
    }
}

private actor SupportedLocaleLookup {
    private let supported: Set<String>
    private var requested: [String] = []

    init(supported: Set<String>) {
        self.supported = supported
    }

    func resolve(_ locale: Locale) -> Locale? {
        let identifier = TranscriptLanguagePreference.identifier(locale)
        requested.append(identifier)
        return supported.contains(identifier) ? locale : nil
    }

    func requestedIdentifiers() -> [String] { requested }
}
