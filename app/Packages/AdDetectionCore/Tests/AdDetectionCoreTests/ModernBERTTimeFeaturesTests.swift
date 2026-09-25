import CryptoKit
import XCTest
@testable import AdDetectionCore

/// Python and Swift read the same golden fixture, so both implementations
/// must produce identical Float32 timing inputs.
final class ModernBERTTimeFeaturesTests: XCTestCase {
    private struct Golden: Decodable {
        struct WordCase: Decodable {
            let name: String
            let start: Double
            let duration: Double?
            let expected: [Float]
        }
        struct WindowCase: Decodable {
            struct Span: Decodable { let start: Int; let end: Int }
            let word_starts: [Double]
            let duration: Double
            let alignment: [Int?]
            let window: Span
            let sequence_length: Int
            let expected: [[Float]]
        }
        let schema: String
        let digest: String
        let spec: String
        let count: Int
        let word_cases: [WordCase]
        let window_case: WindowCase
    }

    private func golden() throws -> Golden {
        // Packages/AdDetectionCore/Tests/AdDetectionCoreTests -> repository root.
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = repository.appendingPathComponent("ad-detection-model/tests/fixtures/time-features-golden.json")
        return try JSONDecoder().decode(Golden.self, from: Data(contentsOf: url))
    }

    func testSchemaDigestMatchesPython() throws {
        let fixture = try golden()
        XCTAssertEqual(fixture.schema, ModernBERTTimeFeatures.schema)
        XCTAssertEqual(fixture.spec, ModernBERTTimeFeatures.spec)
        XCTAssertEqual(fixture.digest, ModernBERTTimeFeatures.digest)
        XCTAssertEqual(fixture.count, ModernBERTTimeFeatures.count)
        let digest = SHA256.hash(data: Data(ModernBERTTimeFeatures.spec.utf8))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, ModernBERTTimeFeatures.digest)
    }

    func testWordVectorsMatchPythonGolden() throws {
        for testCase in try golden().word_cases {
            XCTAssertEqual(ModernBERTTimeFeatures.wordVector(start: testCase.start, duration: testCase.duration),
                           testCase.expected, testCase.name)
        }
        XCTAssertEqual(ModernBERTTimeFeatures.wordVector(start: .nan, duration: 10), [0, 0, 0, 0, 0])
        XCTAssertEqual(ModernBERTTimeFeatures.wordVector(start: 1, duration: .infinity), [0, 0, 0, 0, 0])
    }

    func testWindowLayoutMatchesPythonGolden() throws {
        let window = try golden().window_case
        let vectors = window.word_starts.map { ModernBERTTimeFeatures.wordVector(start: $0, duration: window.duration) }
        let values = try ModernBERTTimeFeatures.windowFeatures(
            window: ModernBERTWindow(start: window.window.start, end: window.window.end,
                                     size: window.sequence_length - 2),
            alignment: window.alignment, vectors: vectors, sequenceLength: window.sequence_length)
        XCTAssertEqual(values, window.expected.flatMap { $0 })
        XCTAssertThrowsError(try ModernBERTTimeFeatures.windowFeatures(
            window: ModernBERTWindow(start: 0, end: 6, size: 8), alignment: window.alignment,
            vectors: [], sequenceLength: 10))
    }
}
