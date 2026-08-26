import XCTest
@testable import ListenArc

/// Covers every real transcript line in the release fixture, so a tokenizer
/// change cannot silently alter the model's input windows.
final class WordPieceParityTests: XCTestCase {
    private struct Fixture: Decodable {
        let episodes: [String: [Line]]
    }

    private struct Line: Decodable {
        let index: Int
        let text: String
        let ids: [Int32]
    }

    func testMatchesReleaseTokenizerForEveryLine() throws {
        let fixtureURL = try XCTUnwrap(resourceURL(named: "tokenizer-parity", extension: "json"))
        let vocabularyURL = try XCTUnwrap(resourceURL(named: "vocab", extension: "txt"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: fixtureURL))
        let lines = fixture.episodes.values.reduce(0) { $0 + $1.count }
        XCTAssertGreaterThanOrEqual(lines, 2_700)

        let tokenizer = try WordPiece(vocabularyURL: vocabularyURL)
        for (slug, episodeLines) in fixture.episodes.sorted(by: { $0.key < $1.key }) {
            for line in episodeLines.sorted(by: { $0.index < $1.index }) {
                XCTAssertEqual(
                    tokenizer.encode(line.text), line.ids,
                    "Tokenizer mismatch for slug=\(slug), line=\(line.index), text=\(line.text)"
                )
            }
        }
    }

    private func resourceURL(named name: String, extension: String) -> URL? {
        let bundles = [Bundle.main, Bundle(for: WordPieceParityTests.self)]
            + Bundle.allBundles + Bundle.allFrameworks
        return bundles.compactMap { $0.url(forResource: name, withExtension: `extension`) }.first
    }
}
