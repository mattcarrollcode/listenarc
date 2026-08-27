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

    func testBundledV3MatchesReleaseLineProbabilities() async throws {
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
            XCTAssertEqual(version, "v3")
            XCTAssertTrue(experimental, "v3 has not passed its release gate")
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
        XCTAssertEqual(config.schemaVersion, 3)
        XCTAssertNotNil(config.calibration)
        XCTAssertTrue(AdModelStore.supportedSchemaVersions.contains(config.schemaVersion))
    }

    private func resourceURL(named name: String, extension: String) -> URL? {
        let bundles = [Bundle.main, Bundle(for: Self.self)]
            + Bundle.allBundles + Bundle.allFrameworks
        return bundles.compactMap { $0.url(forResource: name, withExtension: `extension`) }.first
    }
}
