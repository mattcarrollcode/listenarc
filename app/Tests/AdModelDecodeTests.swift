import Foundation
import XCTest
@testable import ListenArc

final class AdModelDecodeTests: XCTestCase {
    func testSampleTranscriptWindowsCoverLinesAndFollowStride() throws {
        let lines = try loadSampleLines()
        let tokenizer = try WordPiece(vocabularyURL: try XCTUnwrap(resourceURL(
            named: "vocab", extension: "txt")))
        let config = testConfig()
        let result = try AdModelDetector.buildWindows(
            lines: lines, tokenizer: tokenizer, config: config)

        XCTAssertEqual(Set(result.truncatedLineIndices), Set<Int>())
        XCTAssertFalse(result.windows.isEmpty)
        for window in result.windows {
            XCTAssertLessThanOrEqual(window.tokenCount, config.windowTokens)
            XCTAssertLessThanOrEqual(window.realTokenCount, config.windowTokens)
            XCTAssertEqual(window.inputIds.count, config.windowTokens)
            XCTAssertEqual(window.attentionMask.count, config.windowTokens)
            XCTAssertEqual(window.tokenLineIndices.count, config.windowTokens)
            XCTAssertEqual(window.inputIds[0], 101)
            XCTAssertEqual(window.inputIds[window.rawTokenCount + 1], 102)
        }

        let covered = Set(result.windows.flatMap { $0.lineIndices })
        XCTAssertEqual(covered, Set(lines.indices))

        var tokenStarts = [Int](repeating: 0, count: lines.count)
        for index in lines.indices.dropFirst() {
            let count = tokenizer.encode(lines[index - 1].text).count
            tokenStarts[index] = tokenStarts[index - 1] + count
        }
        for pair in zip(result.windows, result.windows.dropFirst()) {
            let previous = pair.0
            let candidates = Array(previous.startLineIndex + 1..<lines.count)
            let expected = candidates.first {
                tokenStarts[$0] >= tokenStarts[previous.startLineIndex] + config.strideTokens
            } ?? previous.lineIndices.last! + 1
            XCTAssertEqual(pair.1.startLineIndex, expected)
        }
    }

    private func testConfig() -> AdModelConfig {
        AdModelConfig(
            schemaVersion: 3,
            modelVersion: "v3",
            experimental: true,
            gatePassed: false,
            failedCriteria: [],
            windowTokens: 512,
            strideTokens: 256)
    }

    private func loadSampleLines() throws -> [TranscriptSegment] {
        let url = try XCTUnwrap(resourceURL(named: "sample-episode", extension: "jsonl"))
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(whereSeparator: \.isNewline).map { row in
            let decoded = try JSONDecoder().decode(SampleLine.self, from: Data(row.utf8))
            return TranscriptSegment(start: decoded.start, end: decoded.end, text: decoded.text)
        }
    }

    private func resourceURL(named name: String, extension: String) -> URL? {
        let bundles = [Bundle.main, Bundle(for: Self.self)]
            + Bundle.allBundles + Bundle.allFrameworks
        return bundles.compactMap { $0.url(forResource: name, withExtension: `extension`) }.first
    }

    private struct SampleLine: Decodable {
        let index: Int
        let start: Double
        let end: Double
        let text: String
    }
}
