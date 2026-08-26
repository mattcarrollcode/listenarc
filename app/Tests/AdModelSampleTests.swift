import Foundation
import XCTest
@testable import ListenArc

@MainActor
final class AdModelSampleTests: XCTestCase {
    private struct Fixture: Decodable {
        let blocks: [Block]
        let modelBlocks: [Block]
    }

    private struct Block: Decodable {
        let category: String
        let startSec: Double
        let endSec: Double
    }

    func testSampleFusionPreservesLexicalAndModelBlocks() throws {
        let fixture = try JSONDecoder().decode(
            Fixture.self,
            from: Data(contentsOf: try XCTUnwrap(resourceURL(named: "sample-expected", extension: "json"))))

        // Unlike the v1 sample — which was 100% lexical and so passed identically
        // whether the model ran or not — this fixture genuinely fails if the model
        // stops contributing.
        XCTAssertEqual(fixture.blocks.filter { $0.category == "model" }.count, 3)

        let lexical = fixture.blocks
            .filter { $0.category == "lexical" }
            .map { AdInterval(start: $0.startSec, end: $0.endSec) }
        let model = fixture.modelBlocks
            .map { AdInterval(start: $0.startSec, end: $0.endSec) }
        let expected = fixture.blocks.map {
            AdFusion.Block(start: $0.startSec,
                           end: $0.endSec,
                           includesLexical: $0.category == "lexical")
        }

        XCTAssertEqual(AdFusion.union(lexical: lexical, model: model), expected)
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
            XCTAssertEqual(version, "v2")
            XCTAssertTrue(experimental, "v2 has not passed its release gate")
        case .absent:
            XCTFail("the bundled model was not found — check it is in the app bundle")
        case .failed(let reason):
            XCTFail("the bundled model failed to load: \(reason)")
        }

        // Loading is not enough; it has to be able to build a detector, which
        // is where the tokenizer fallback to the bundled vocab.txt is exercised.
        _ = try await AdModelStore.shared.makeDetector()
    }

    private func resourceURL(named name: String, extension: String) -> URL? {
        let bundles = [Bundle.main, Bundle(for: Self.self)]
            + Bundle.allBundles + Bundle.allFrameworks
        return bundles.compactMap { $0.url(forResource: name, withExtension: `extension`) }.first
    }
}
