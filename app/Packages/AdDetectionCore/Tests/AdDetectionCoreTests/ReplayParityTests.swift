import Foundation
import XCTest
@testable import AdDetectionCore

final class ReplayParityTests: XCTestCase {
    private struct ExpectedLexicalBlock: Decodable {
        let startLine: Int
        let endLine: Int
        let startSec: Double
        let endSec: Double
    }

    func testFrozenLexicalV3SnapshotsRemainExact() throws {
        let repository = packageRoot
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let golden = repository.appendingPathComponent("benchmarks/golden")
        let expected = try JSONDecoder().decode(
            [String: [ExpectedLexicalBlock]].self,
            from: Data(contentsOf: golden.appendingPathComponent("lexical-v3-expected.json")))

        for slug in expected.keys.sorted() {
            let segments = try JSONDecoder().decode(
                [TranscriptSegment].self,
                from: Data(contentsOf: golden.appendingPathComponent("\(slug).segments.json")))
            let actual = AdDetector.detect(segments)
            let wanted = try XCTUnwrap(expected[slug])
            XCTAssertEqual(actual.count, wanted.count, slug)
            for (block, snapshot) in zip(actual, wanted) {
                XCTAssertEqual(block.startLine, snapshot.startLine, slug)
                XCTAssertEqual(block.endLine, snapshot.endLine, slug)
                XCTAssertEqual(block.startSec, snapshot.startSec, accuracy: 0.001, slug)
                XCTAssertEqual(block.endSec, snapshot.endSec, accuracy: 0.001, slug)
            }
        }
    }

    func testFrozenEngineDecisionsPreserveBlocksProvenanceAndRejectionReasons() throws {
        let acceptedLines = [
            TranscriptSegment(start: 0, end: 10,
                              text: "This episode is sponsored by Acme."),
            TranscriptSegment(start: 10, end: 20,
                              text: "Visit acme.com and use code ARC."),
        ]
        let lexical = AdDetector.detect(acceptedLines)
        XCTAssertEqual(lexical.map { [$0.startSec, $0.endSec] }, [[0, 20]])

        let accepted = AdEngine.detect(
            transcript: acceptedLines,
            episodeDuration: 100,
            lexical: lexical,
            modelProbabilities: nil,
            policy: policy(),
            modelIsCalibrated: false,
            emitModelOnly: false,
            collectTrace: true)
        XCTAssertEqual(accepted.blocks.count, 1)
        XCTAssertEqual(accepted.blocks[0].source, .detector)
        XCTAssertEqual(accepted.blocks[0].start, 0)
        XCTAssertEqual(accepted.blocks[0].end, 20)
        XCTAssertTrue(accepted.blocks[0].evidence.contains("prior:pre-roll"))
        XCTAssertTrue(accepted.blocks[0].evidence.contains("lexical:opener-survival"))
        XCTAssertEqual(accepted.trace[0].accepted, true)

        let rejectedLines = [
            TranscriptSegment(start: 0, end: 15,
                              text: "That would be sponsored by Acme."),
        ]
        let rejected = AdEngine.detect(
            transcript: rejectedLines,
            episodeDuration: 100,
            lexical: [lexicalBlock(start: 0, end: 15)],
            modelProbabilities: nil,
            policy: policy(),
            collectTrace: true)
        XCTAssertTrue(rejected.blocks.isEmpty)
        XCTAssertEqual(rejected.rejected.first?.reason, .counterfactualVeto)
        XCTAssertEqual(rejected.trace.first?.reasons, ["rule:counterfactualVeto"])
    }

    func testSharedReplayExecutableUsesTheSameEngineContract() throws {
        let executable = Bundle(for: ReplayParityTests.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("ad-engine-replay")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path))

        let fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-engine-replay-parity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: fixtureRoot) }
        let generated = fixtureRoot.appendingPathComponent("data/generated")
        try FileManager.default.createDirectory(
            at: generated, withIntermediateDirectories: true)

        let manifest = generated.appendingPathComponent("episodes.json")
        let lexical = generated.appendingPathComponent("lexical.json")
        let policyURL = generated.appendingPathComponent("policy.json")
        let output = generated.appendingPathComponent("output.json")
        let transcript = fixtureRoot.appendingPathComponent("transcript.json")

        try jsonData([
            [
                "slug": "fixture",
                "show": "Fixture Show",
                "transcript": "transcript.json",
                "durationSec": 100.0,
                "source": "gold",
                "split": "parity",
                "tier": "gold",
            ],
        ]).write(to: manifest)
        try jsonData([
            "segments": [
                ["start": 0.0, "end": 10.0,
                 "text": "This episode is sponsored by Acme."],
                ["start": 10.0, "end": 20.0,
                 "text": "Visit acme.com and use code ARC."],
            ],
        ]).write(to: transcript)
        try jsonData([
            "fixture": [
                "slug": "fixture",
                "ads": [[
                    "startLine": 0,
                    "endLine": 1,
                    "startSec": 0.0,
                    "endSec": 20.0,
                    "openerHits": 1,
                    "ctaHits": 2,
                    "commercialHits": 0,
                    "evidence": ["sponsored by", "use code"],
                ]],
            ],
        ]).write(to: lexical)
        try JSONEncoder().encode(policy(
            version: "replay-parity-v1", passthrough: true)).write(to: policyURL)

        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--root", fixtureRoot.path,
            "--manifest", manifest.path,
            "--top100-lexical", lexical.path,
            "--gold-lexical", lexical.path,
            "--policy", policyURL.path,
            "--split", "parity",
            "--model-calibrated", "false",
            "--emit-model-only", "false",
            "--output", output.path,
        ]
        let errorPipe = Pipe()
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        let stderr = String(
            decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, stderr)

        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any])
        XCTAssertEqual(payload["schemaVersion"] as? Int, 1)
        XCTAssertEqual(payload["runner"] as? String,
                       "Shared production Swift AdEngine replay")
        XCTAssertEqual(payload["policyVersion"] as? String, "replay-parity-v1")
        let sources = try XCTUnwrap(payload["engineSources"] as? [String])
        XCTAssertEqual(sources.count, 5)
        XCTAssertTrue(sources.allSatisfy { $0.contains("AdDetectionCore") })

        let episodes = try XCTUnwrap(payload["episodes"] as? [[String: Any]])
        XCTAssertEqual(episodes.count, 1)
        let blocks = try XCTUnwrap(episodes[0]["blocks"] as? [[String: Any]])
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0]["source"] as? String, "lexical")
        XCTAssertEqual(blocks[0]["startSec"] as? Double, 0)
        XCTAssertEqual(blocks[0]["endSec"] as? Double, 20)
        let evidence = try XCTUnwrap(blocks[0]["evidence"] as? [String])
        XCTAssertTrue(evidence.contains("policy:passthrough"))
        let trace = try XCTUnwrap(episodes[0]["trace"] as? [[String: Any]])
        XCTAssertEqual(trace[0]["accepted"] as? Bool, true)
        XCTAssertEqual(
            trace[0]["reasons"] as? [String],
            ["policy:passthrough", "lexical:opener-survival"])
    }

    private func policy(
        version: String = "parity-v1",
        passthrough: Bool = false
    ) -> AdEnginePolicy {
        AdEnginePolicy(
            policyVersion: version,
            absoluteMinBlockSeconds: 4,
            singleLine: .init(minSeconds: 12, requireOpenerAndCTA: true),
            mergeGapSeconds: 1,
            acceptLogOdds: 1,
            prior: .init(),
            evidence: .init(),
            decode: .init(mode: .hysteresis),
            rules: .init(
                counterfactualMarkers: [
                    "would be", "would have been", "could be", "imagine",
                    "hypothetically", "let's say", "suppose", "if ... were",
                ],
                counterfactualWindowCharacters: 180,
                interrogativeLeads: ["is this", "are you", "who", "what"],
                selfPromotionPhrases: [
                    "patreon", "our merch", "subscribe to the show", "support the show",
                ],
                selfPromotionActionWords: ["subscribe", "support", "follow", "listen"]),
            modelCandidateProbabilityFloor: 0.5,
            modelOnly: .init(emit: true),
            longRange: .init(),
            brandStopwords: ["the", "a", "an", "is", "to", "our", "this", "show"],
            passthrough: passthrough)
    }

    private func lexicalBlock(start: Double, end: Double) -> AdDetector.Block {
        AdDetector.Block(
            startLine: 0,
            endLine: 0,
            startSec: start,
            endSec: end,
            openerHits: 1,
            ctaHits: 0,
            commercialHits: 0,
            evidence: ["sponsored by"])
    }

    private func jsonData(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
