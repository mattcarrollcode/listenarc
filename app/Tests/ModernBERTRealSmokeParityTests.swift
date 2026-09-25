#if DEBUG
import CryptoKit
import Foundation
import XCTest
@testable import ListenArc

/// Opt-in integration test for the unqualified training smoke artifact. Paths
/// are injected by the test scheme; no model is bundled or installed.
final class ModernBERTRealSmokeParityTests: XCTestCase {
    func testUnqualifiedCoreMLSmokeMatchesPyTorchReference() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let modelPath = environment["LISTENARC_MODERNBERT_SMOKE_MODEL_PATH"],
              !modelPath.isEmpty, !modelPath.hasPrefix("$("),
              let tokenizerPath = environment["LISTENARC_MODERNBERT_SMOKE_TOKENIZER_PATH"],
              !tokenizerPath.isEmpty, !tokenizerPath.hasPrefix("$(") else {
            throw XCTSkip("Set both LISTENARC_MODERNBERT_SMOKE_*_PATH variables to run the real-model parity test")
        }
        let modelURL = URL(fileURLWithPath: modelPath)
        let tokenizerURL = URL(fileURLWithPath: tokenizerPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: modelURL.path), "Missing smoke model")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tokenizerURL.path), "Missing pinned tokenizer")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configURL = directory.appendingPathComponent("config.json")
        let config = #"{"schemaVersion":1,"pretrainedRevision":"8949b909ec900327062f0ebf497f51aef5e6f0c8","maxSequenceLength":128,"overlapTokens":32,"calibrationTemperature":1,"calibrated":false,"decoder":{"mode":"semi_markov","threshold":-2,"temperature":1,"boundary_weight":0.25,"duration_weight":0,"segment_penalty":2,"min_seconds":0.1,"max_seconds":300,"max_words":700,"max_gap_seconds":3}}"#
        try Data(config.utf8).write(to: configURL)

        // Deliberately bypass release qualification only inside this DEBUG
        // test. The production AdModelStore is never opened or mutated.
        let placeholderHash = String(repeating: "0", count: 64)
        let manifest = ModernBERTArtifactManifest(artifactID: "debug-smoke",
            model: .init(path: modelURL.lastPathComponent, sha256: placeholderHash),
            tokenizer: .init(path: tokenizerURL.lastPathComponent, sha256: placeholderHash),
            configuration: .init(path: "config.json", sha256: placeholderHash),
            maxSequenceLength: 128,
            qualification: .init(qualified: false, evaluationID: "debug-only", artifactDigest: ""))
        XCTAssertFalse(manifest.isReleaseEligible)
        let artifact = ModernBERTValidatedArtifact(manifest: manifest, directory: directory,
            modelURL: modelURL, tokenizerURL: tokenizerURL, configurationURL: configURL,
            identity: "debug-smoke")
        let adapter = try CoreMLModernBERTModelAdapter(artifact: artifact)
        XCTAssertFalse(adapter.isCalibrated)

        let pieces = ["This", "episode", "is", "brought", "to", "you", "by", "Acme"]
        let transcript = [TranscriptSegment(start: 0, end: 8, text: pieces.joined(separator: " "),
            words: pieces.enumerated().map { index, piece in
                TranscriptWord(start: Double(index), end: Double(index + 1),
                    text: piece, confidence: nil)
            })]
        // A stale duration must not clip the observed final ASR word.
        let actual = try await adapter.densePrediction(for: transcript, episodeDuration: 1)
        XCTAssertEqual(actual.textSHA256, "d255462779fb40423ded25615671bcbd32698a1b5341cec36fdc0c556cc2f9cf")
        XCTAssertEqual(actual.tokens.map(\.id), [1552, 9037, 310, 3982, 281, 368, 407, 5192, 1405])
        XCTAssertEqual(actual.windows.count, 1)
        XCTAssertEqual(actual.words.map(\.text), pieces)

        // PyTorch checkpoint best-model.safetensors, text_ads.predict_episode,
        // and text_ads.decode.semi_markov on the same 8-word transcript.
        let expected: [[Double]] = [
            [1.0817038, 0.8778157, 0.1649088, 1.3228041, 0.1651829, 0.8172576, 1.1171238, 0.6826121],
            [1.6595656, 0.2628811, -0.2431976, 0.5609299, -0.2430337, 0.6660832, 0.6727578, 0.1038349],
            [0.0826, 0.7488679, -0.2416387, 1.8041162, -0.245442, 0.4297723, 1.0545013, 1.1403375]
        ]
        let heads = [actual.logits.adness, actual.logits.starts, actual.logits.ends]
        for (head, reference) in zip(heads, expected) {
            XCTAssertEqual(head.count, reference.count)
            for (value, target) in zip(head, reference) {
                XCTAssertEqual(value, target, accuracy: 0.02)
            }
        }
        XCTAssertEqual(actual.intervals.map(\.start), [0])
        XCTAssertEqual(actual.intervals.map(\.end), [8])
    }
}
#endif
