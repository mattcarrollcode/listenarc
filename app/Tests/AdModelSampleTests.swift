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

    private func resourceURL(named name: String, extension: String) -> URL? {
        let bundles = [Bundle.main, Bundle(for: Self.self)]
            + Bundle.allBundles + Bundle.allFrameworks
        return bundles.compactMap { $0.url(forResource: name, withExtension: `extension`) }.first
    }
}
