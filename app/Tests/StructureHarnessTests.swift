import AdDetectionCore
import CryptoKit
import Foundation
import XCTest
@testable import ListenArc

/// Opt-in: runs the bundled structure model, through the app's own
/// `StructureModel.analyze`, on episodes `structure_model.swift_grade inputs`
/// prepared. It serves the dev parity check and the human32 shipping grade.
///
///     TEST_RUNNER_LISTENARC_STRUCTURE_HARNESS=DIR xcodebuild test \
///         -only-testing:ListenArcTests/StructureHarnessTests ...
///
/// Reads `DIR/inputs/*.json` (transcript and duration only, never labels) and
/// writes `DIR/swift/<episode>.json`. Episodes already written are skipped,
/// so an interrupted run resumes.
final class StructureHarnessTests: XCTestCase {
    private struct Input: Decodable {
        let episode_id: String
        let duration: Double
        let segments: [TranscriptSegment]
    }

    private struct Output: Encodable {
        struct Chapter: Encodable { let first: Int; let start: Double; let type: String }
        struct Span: Encodable { let start: Double; let end: Double }
        let schema = "listenarc-structure-harness-v1"
        let episode_id: String
        let input_sha256: String
        let model_version: String
        let model_identity: String
        let runtime: String
        let seconds: Double
        let text_sha256: String
        let words: Int
        let type_probabilities: [[Double]]
        let start_probabilities: [Double]
        let chapters: [Chapter]
        let ads: [Span]
    }

    func testRunHarness() async throws {
        guard let directory = ProcessInfo.processInfo.environment["LISTENARC_STRUCTURE_HARNESS"] else {
            throw XCTSkip("Set TEST_RUNNER_LISTENARC_STRUCTURE_HARNESS")
        }
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let output = root.appending(path: "swift", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let inputs = try FileManager.default
            .contentsOfDirectory(at: root.appending(path: "inputs"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(inputs.isEmpty)
        let model = try await StructureModelStore.shared.model()
        #if targetEnvironment(simulator)
        let runtime = "iOS Simulator"
        #else
        let runtime = "iOS device"
        #endif
        for url in inputs {
            let destination = output.appending(path: url.lastPathComponent)
            if FileManager.default.fileExists(atPath: destination.path) { continue }
            let data = try Data(contentsOf: url)
            let input = try JSONDecoder().decode(Input.self, from: data)
            let started = ContinuousClock.now
            let analysis = try await model.analyze(transcript: input.segments, duration: input.duration,
                                                   checkpoint: nil)
            let elapsed = started.duration(to: .now)
            let result = Output(
                episode_id: input.episode_id,
                input_sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                model_version: model.version, model_identity: model.identity, runtime: runtime,
                seconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                text_sha256: analysis.textSHA256, words: analysis.words.count,
                type_probabilities: analysis.types, start_probabilities: analysis.starts,
                chapters: analysis.chapters.map { .init(first: $0.first, start: $0.start, type: $0.kind.name) },
                ads: analysis.ads.map { .init(start: $0.start, end: $0.end) })
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(result).write(to: destination, options: .atomic)
            print("harness \(input.episode_id): \(result.words) words, \(result.chapters.count) chapters, "
                  + "\(result.ads.count) ads, \(String(format: "%.1f", result.seconds)) s")
        }
    }
}
