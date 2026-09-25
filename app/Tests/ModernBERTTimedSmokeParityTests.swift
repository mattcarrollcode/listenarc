#if DEBUG
import AdDetectionCore
import Foundation
import XCTest
@testable import ListenArc

/// Opt-in: the app's timed Core ML path against PyTorch for the UNTRAINED
/// diagnostic model from `python -m text_ads.diagnostic <dir>`. Set
/// LISTENARC_MODERNBERT_TIMED_DIAGNOSTIC_DIR to that directory. Nothing is
/// bundled or installed.
final class ModernBERTTimedSmokeParityTests: XCTestCase {
    func testTimedDiagnosticModelMatchesPyTorchReference() async throws {
        guard let path = ProcessInfo.processInfo.environment["LISTENARC_MODERNBERT_TIMED_DIAGNOSTIC_DIR"],
              !path.isEmpty, !path.hasPrefix("$(") else {
            throw XCTSkip("Set LISTENARC_MODERNBERT_TIMED_DIAGNOSTIC_DIR to run the timed parity test")
        }
        let directory = URL(fileURLWithPath: path)
        let reference = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: directory.appendingPathComponent("reference.json"))) as? [String: Any])
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let configURL = scratch.appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: try XCTUnwrap(reference["runtime_config"])).write(to: configURL)
        let modelURL = directory.appendingPathComponent("model.mlpackage")
        let tokenizerURL = URL(fileURLWithPath: try XCTUnwrap(reference["tokenizer_path"] as? String))
        let placeholder = String(repeating: "0", count: 64)
        let manifest = ModernBERTArtifactManifest(artifactID: "debug-timed-diagnostic",
            model: .init(path: modelURL.lastPathComponent, sha256: placeholder),
            tokenizer: .init(path: tokenizerURL.lastPathComponent, sha256: placeholder),
            configuration: .init(path: "config.json", sha256: placeholder),
            maxSequenceLength: 2048,
            qualification: .init(qualified: false, evaluationID: "debug-only", artifactDigest: ""))
        let artifact = ModernBERTValidatedArtifact(manifest: manifest, directory: scratch,
            modelURL: modelURL, tokenizerURL: tokenizerURL, configurationURL: configURL,
            identity: "debug-timed-diagnostic")
        let adapter = try CoreMLModernBERTModelAdapter(artifact: artifact)

        let rows = try XCTUnwrap(reference["words"] as? [[String: Any]])
        let words = try rows.map { row in
            TranscriptWord(start: try XCTUnwrap(row["start"] as? Double), end: try XCTUnwrap(row["end"] as? Double),
                           text: try XCTUnwrap(row["text"] as? String), confidence: nil)
        }
        let transcript = [TranscriptSegment(start: words.first!.start, end: words.last!.end,
                                            text: words.map(\.text).joined(separator: " "), words: words)]
        let duration = try XCTUnwrap(reference["duration"] as? Double)
        let actual = try await adapter.densePrediction(for: transcript, episodeDuration: duration)
        XCTAssertEqual(actual.textSHA256, reference["text_sha256"] as? String)
        XCTAssertEqual(actual.windows.count, reference["window_count"] as? Int)
        XCTAssertEqual(actual.timeFeatureSchema, ModernBERTTimeFeatures.schema)
        XCTAssertNotNil(actual.timeFeaturesSHA256)
        XCTAssertEqual(actual.episodeDuration, duration)
        var maximum = 0.0
        for (key, values) in [("adness_logits", actual.logits.adness), ("start_logits", actual.logits.starts),
                              ("end_logits", actual.logits.ends)] {
            let expected = try XCTUnwrap(reference[key] as? [Double])
            XCTAssertEqual(expected.count, values.count)
            for (a, b) in zip(expected, values) { maximum = max(maximum, abs(a - b)) }
        }
        XCTAssertLessThanOrEqual(maximum, 1e-3, "maximum logit error \(maximum)")
        let intervals = try XCTUnwrap(reference["intervals"] as? [[String: Double]])
        XCTAssertEqual(actual.intervals.map(\.start), intervals.map { $0["start"]! })
        XCTAssertEqual(actual.intervals.map(\.end), intervals.map { $0["end"]! })

        // Timing must matter: the same transcript without a duration differs.
        let absent = try await adapter.densePrediction(for: transcript, episodeDuration: nil)
        XCTAssertNotEqual(absent.logits.adness, actual.logits.adness)
        XCTAssertNotEqual(absent.timeFeaturesSHA256, actual.timeFeaturesSHA256)
    }
}
#endif
