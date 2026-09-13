import Foundation
import XCTest
@testable import ListenArc

@MainActor
final class AdModelSampleTests: XCTestCase {
    private struct Fixture: Decodable {
        let lineCount: Int
        let lineProbabilities: [Double]
        let lineProbabilityStatus: String
        let slug: String
    }

    private struct SampleLine: Decodable {
        let start: Double
        let end: Double
        let text: String
    }

    /// `testBundledV3MatchesReleaseLineProbabilities` skips on the simulator,
    /// which is the only environment CI runs — so without this the entire
    /// Core ML forward pass would be unverified by any automated run. This
    /// cannot check parity, but it does catch the degenerate failures that
    /// matter: a model that will not load, a wrong line count, out-of-range
    /// values, or the all-zero tensor the simulator's GPU/ALL path returns
    /// for this MIL program. If `.cpuOnly` is ever dropped for the simulator,
    /// this goes red instead of detection silently returning nothing.
    func testBundledV3ProducesNonDegenerateProbabilitiesEverywhere() async throws {
        let data = try Data(contentsOf: try XCTUnwrap(
            resourceURL(named: "sample-episode", extension: "jsonl")))
        let decoder = JSONDecoder()
        let lines = try String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .prefix(64)
            .map { try decoder.decode(SampleLine.self, from: Data($0.utf8)) }
            .map { TranscriptSegment(start: $0.start, end: $0.end, text: $0.text) }

        let adapter = try await AdModelStore.shared.makeAdapter()
        let probabilities = try await adapter.lineProbabilities(for: lines)

        XCTAssertEqual(probabilities.count, lines.count)
        for (index, value) in probabilities.enumerated() {
            XCTAssertTrue(value.isFinite, "non-finite probability at line \(index)")
            XCTAssertGreaterThanOrEqual(value, 0, "probability below 0 at line \(index)")
            XCTAssertLessThanOrEqual(value, 1, "probability above 1 at line \(index)")
        }
        XCTAssertGreaterThan(
            Set(probabilities).count, 1,
            "every line scored identically — the Core ML pass is not running")
        XCTAssertTrue(
            probabilities.contains { $0 > 0 },
            "all-zero output — the compute-unit selection is broken for this model")
    }

    func testBundledV3MatchesReleaseLineProbabilities() async throws {
        let config = try await AdModelStore.shared.configuration()
        try XCTSkipIf(config.schemaVersion != 3, "The retained V3 fixture applies only to V3 releases")
#if targetEnvironment(simulator)
        // Xcode 26.6's iOS simulator Core ML backends do not execute this MIL
        // program correctly (GPU/ALL returns zeros; CPU diverges). The same
        // app target runs this assertion through macOS Core ML and physical
        // iOS devices, where the release artifact is supported.
        throw XCTSkip("v3 Core ML parity requires macOS Core ML or a physical iOS device")
#else
        let fixture = try JSONDecoder().decode(
            Fixture.self,
            from: Data(contentsOf: try XCTUnwrap(resourceURL(named: "sample-expected", extension: "json"))))
        let data = try Data(contentsOf: try XCTUnwrap(
            resourceURL(named: "sample-episode", extension: "jsonl")))
        let decoder = JSONDecoder()
        let lines = try String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .map { try decoder.decode(SampleLine.self, from: Data($0.utf8)) }
            .map { TranscriptSegment(start: $0.start, end: $0.end, text: $0.text) }

        XCTAssertEqual(fixture.slug, "-lGj0zkLkz8")
        XCTAssertEqual(fixture.lineProbabilityStatus, "available")
        XCTAssertGreaterThan(lines.count, fixture.lineCount)
        let adapter = try await AdModelStore.shared.makeAdapter()
        let actual = try await adapter.lineProbabilities(for: lines)
        XCTAssertEqual(actual.count, lines.count)
        for (index, pair) in zip(actual.prefix(fixture.lineCount),
                                 fixture.lineProbabilities).enumerated() {
            // The release fixture was published from Torch. The release's
            // accepted Core ML parity bound is 0.112 before isotonic
            // calibration; calibration plateaus expand the largest observed
            // line delta to 0.158 while preserving the 0.88 decision side.
            XCTAssertEqual(pair.0 >= 0.88, pair.1 >= 0.88,
                           "v3 release decision drift at line \(index)")
            XCTAssertEqual(pair.0, pair.1, accuracy: 0.16,
                           "v3 release parity failed at line \(index)")
        }
#endif
    }

    /// The whole point of shipping the model: a fresh install with nothing
    /// imported must still detect. If this fails, the app is silently back to
    /// lexical-only and the model stage is being skipped.
    func testShippedModelIsAvailableWithoutImportingAnything() async throws {
        let installed = URL.documentsDirectory
            .appending(path: "models/AdClassifier.mlpackage")
        try XCTSkipIf(FileManager.default.fileExists(atPath: installed.path),
                      "a release is imported here, so this would not exercise the bundle")

        switch await AdModelStore.shared.availability() {
        case .ready(let version, let experimental):
            XCTAssertFalse(version.isEmpty)
            XCTAssertTrue(experimental, "Independent real-world accuracy certification remains incomplete")
        case .absent:
            XCTFail("the bundled model was not found — check it is in the app bundle")
        case .failed(let reason):
            XCTFail("the bundled model failed to load: \(reason)")
        }

        // Loading is not enough; it has to be able to build a detector, which
        // is where the tokenizer fallback to the bundled vocab.txt is exercised.
        let adapter = try await AdModelStore.shared.makeAdapter()
        XCTAssertTrue(adapter.isCalibrated)
        let config = try await AdModelStore.shared.configuration()
        XCTAssertTrue([3, 4].contains(config.schemaVersion))
        XCTAssertNotNil(config.calibration)
        XCTAssertTrue(AdModelStore.supportedSchemaVersions.contains(config.schemaVersion))
    }

    func testEpisodeModelMatchesTorchSample() async throws {
        let config = try await AdModelStore.shared.configuration()
        try XCTSkipIf(config.schemaVersion != 4, "Only episode-model releases have this fixture")
        struct Expected: Decodable { let lineCount: Int; let probabilities: [Double] }
        let expected = try JSONDecoder().decode(Expected.self, from: Data(contentsOf: try XCTUnwrap(
            resourceURL(named: "episode-model-expected", extension: "json"))))
        let data = try Data(contentsOf: try XCTUnwrap(resourceURL(named: "sample-episode", extension: "jsonl")))
        let lines = try String(decoding: data, as: UTF8.self).split(separator: "\n").prefix(expected.lineCount)
            .map { try JSONDecoder().decode(SampleLine.self, from: Data($0.utf8)) }
            .map { TranscriptSegment(start: $0.start, end: $0.end, text: $0.text) }
        let adapter = try await AdModelStore.shared.makeAdapter()
        let actual = try await adapter.lineProbabilities(for: lines)
        XCTAssertEqual(actual.count, expected.probabilities.count)
        for (value, reference) in zip(actual, expected.probabilities) {
            XCTAssertEqual(value, reference, accuracy: 0.05)
        }
    }

    func testEpisodeModelDependsOnTextNotOnlyPosition() async throws {
        let config = try await AdModelStore.shared.configuration()
        try XCTSkipIf(config.schemaVersion != 4, "Episode-model semantic dependency check")
        let adapter = try await AdModelStore.shared.makeAdapter()
        let first = try await adapter.lineProbabilities(for: [TranscriptSegment(start: 0, end: 10,
            text: "This episode is sponsored by Acme. Visit acme.com and use code PODCAST for twenty percent off.")])
        let second = try await adapter.lineProbabilities(for: [TranscriptSegment(start: 0, end: 10,
            text: "We studied the migration patterns of birds. The northern route follows the coastline.")])
        XCTAssertNotEqual(first, second, "Text encoder may be returning a constant tensor")
    }

    private func resourceURL(named name: String, extension: String) -> URL? {
        let bundles = [Bundle.main, Bundle(for: Self.self)]
            + Bundle.allBundles + Bundle.allFrameworks
        return bundles.compactMap { $0.url(forResource: name, withExtension: `extension`) }.first
    }
}
