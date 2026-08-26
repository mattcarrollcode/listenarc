import XCTest
@testable import ListenArc

/// Windowing divergence is silent: the model still runs, still returns
/// probabilities, and still decodes blocks — they are just computed over
/// different spans than the Python implementation the model was evaluated
/// with. This pins the Swift windows to a fixture generated from that
/// implementation on the release sample transcript.
final class WindowingParityTests: XCTestCase {
    private struct Fixture: Decodable {
        let windowTokens: Int
        let strideTokens: Int
        let windows: [Window]
    }

    private struct Window: Decodable {
        let index: Int
        let lineIndices: [Int]
        let rawTokenCount: Int
    }

    private struct SampleLine: Decodable {
        let index: Int
        let start: Double
        let end: Double
        let text: String
    }

    func testWindowsMatchThePythonReference() throws {
        let fixture = try JSONDecoder().decode(
            Fixture.self, from: Data(contentsOf: try XCTUnwrap(resourceURL("windowing-parity", "json"))))
        let tokenizer = try WordPiece(vocabularyURL: try XCTUnwrap(resourceURL("vocab", "txt")))
        let lines = try sampleLines()
        XCTAssertEqual(lines.count, 282)

        let config = AdModelConfig(
            schemaVersion: 2, modelVersion: "v2", experimental: true, gatePassed: false,
            failedCriteria: [], windowTokens: fixture.windowTokens,
            strideTokens: fixture.strideTokens, threshold: 0.96,
            mergeGapLines: 3, minBlockSec: 8.0)

        let result = try AdModelDetector.buildWindows(
            lines: lines, tokenizer: tokenizer, config: config)

        XCTAssertEqual(result.windows.count, fixture.windows.count)
        XCTAssertEqual(result.truncatedLineCount, 0)
        for expected in fixture.windows {
            let actual = result.windows[expected.index]
            XCTAssertEqual(actual.lineIndices, expected.lineIndices,
                           "window \(expected.index) covers different lines")
            XCTAssertEqual(actual.rawTokenCount, expected.rawTokenCount,
                           "window \(expected.index) packs a different number of tokens")
            XCTAssertLessThanOrEqual(actual.tokenCount, fixture.windowTokens)
        }
    }

    private func sampleLines() throws -> [TranscriptSegment] {
        let data = try Data(contentsOf: try XCTUnwrap(resourceURL("sample-episode", "jsonl")))
        let decoder = JSONDecoder()
        return try String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .filter { !$0.isEmpty }
            .map { line in
                // TranscriptSegment carries no index; line index is array position,
                // which is exactly what buildWindows uses.
                let parsed = try decoder.decode(SampleLine.self, from: Data(line.utf8))
                return TranscriptSegment(start: parsed.start, end: parsed.end, text: parsed.text)
            }
    }

    private func resourceURL(_ name: String, _ ext: String) -> URL? {
        ([Bundle.main, Bundle(for: WindowingParityTests.self)] + Bundle.allBundles)
            .compactMap { $0.url(forResource: name, withExtension: ext) }.first
    }
}
