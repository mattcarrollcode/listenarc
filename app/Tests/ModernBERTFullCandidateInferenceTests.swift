#if DEBUG
import AdDetectionCore
import CryptoKit
import Foundation
import XCTest
@testable import ListenArc

/// Transcript-only, opt-in shipping-adapter inference. Never reads review
/// labels, invokes a grader, installs a model, or changes qualification.
enum ModernBERTFullCandidateHarness {
    struct Input: Decodable {
        let episodeID: String
        let transcriptURL: URL
        let transcriptSHA256: String
    }

    private struct Benchmark: Decodable {
        struct Row: Decodable {
            struct Files: Decodable {
                struct Transcript: Decodable { let path: String; let sha256: String }
                let transcript: Transcript
            }
            let episodeID: String
            let files: Files
            enum CodingKeys: String, CodingKey { case episodeID = "episode_id", files }
        }
        let kind: String
        let records: [Row]
    }

    struct EpisodeOutput: Encodable {
        let schema: String
        let episodeID: String
        let candidateID: String
        let freezeSHA256: String
        let artifactDigest: String
        let transcriptSHA256: String
        let modelSHA256: String
        let tokenizerSHA256: String
        let configurationSHA256: String
        let prediction: ModernBERTDensePrediction
    }

    struct Complete: Encodable {
        let schema: String
        let candidateID: String
        let freezeSHA256: String
        let artifactDigest: String
        let episodeSHA256: [String: String]
    }

    static func inputs(manifestURL: URL, expectedIDs: Set<String>) throws -> [Input] {
        let base = manifestURL.deletingLastPathComponent().standardizedFileURL
        let benchmark = try JSONDecoder().decode(Benchmark.self, from: Data(contentsOf: manifestURL))
        let ids = benchmark.records.map(\.episodeID)
        guard benchmark.kind == "listenarc_human32_benchmark", ids.count == 32,
              Set(ids).count == 32, Set(ids) == expectedIDs else {
            throw ModernBERTInferenceError.invalidInput
        }
        return try benchmark.records.sorted { $0.episodeID < $1.episodeID }.map { row in
            let relative = row.files.transcript.path
            let components = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard components.count >= 2, components[0] == "transcripts",
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  !relative.contains("\\"), row.files.transcript.sha256.count == 64 else {
                throw ModernBERTInferenceError.invalidInput
            }
            let url = base.appendingPathComponent(relative).standardizedFileURL
            guard url.path.hasPrefix(base.appendingPathComponent("transcripts").path + "/"),
                  url.resolvingSymlinksInPath() == url,
                  FileManager.default.isReadableFile(atPath: url.path) else {
                throw ModernBERTInferenceError.invalidInput
            }
            let digest = sha256(try Data(contentsOf: url))
            guard digest == row.files.transcript.sha256 else {
                throw ModernBERTInferenceError.invalidInput
            }
            return Input(episodeID: row.episodeID, transcriptURL: url, transcriptSHA256: digest)
        }
    }

    static func run(artifactDirectory: URL, freezeURL: URL, benchmarkManifestURL: URL,
                    runsURL: URL) async throws -> URL {
        let artifact = try ModernBERTArtifactLoader.load(at: artifactDirectory, requireQualified: false)
        let freeze = try ModernBERTQualificationCoordinator.verifiedFreeze(Data(contentsOf: freezeURL))
        guard freeze.candidateID == artifact.manifest.artifactID,
              try ModernBERTQualificationCoordinator.stableRuntimeDigest(at: artifact.directory) == freeze.runtimeDigest else {
            throw ModernBERTInferenceError.invalidInput
        }
        let episodes = try inputs(manifestURL: benchmarkManifestURL, expectedIDs: Set(freeze.episodeIDs))
        let runs = runsURL.standardizedFileURL
        let benchmarkBase = benchmarkManifestURL.deletingLastPathComponent().standardizedFileURL
        guard runs.lastPathComponent == "runs", runs.resolvingSymlinksInPath() == runs,
              runs != benchmarkBase, !runs.path.hasPrefix(benchmarkBase.path + "/"),
              runs != artifact.directory, !runs.path.hasPrefix(artifact.directory.path + "/") else {
            throw ModernBERTInferenceError.invalidInput
        }
        let output = runs.appendingPathComponent("swift-human32-\(artifact.manifest.artifactDigest.prefix(16))")
        let adapter = try CoreMLModernBERTModelAdapter(artifact: artifact)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var hashes: [String: String] = [:]
        for episode in episodes {
            try Task.checkCancellation()
            let bytes = try Data(contentsOf: episode.transcriptURL)
            guard sha256(bytes) == episode.transcriptSHA256 else { throw ModernBERTInferenceError.invalidInput }
            let transcript = try ModernBERTPredictionRunner.readTranscript(bytes)
            let prediction = try await adapter.densePrediction(for: transcript, episodeDuration: nil)
            let row = EpisodeOutput(schema: "modernbert-swift-human32-prediction-v1",
                episodeID: episode.episodeID, candidateID: freeze.candidateID,
                freezeSHA256: freeze.freezeSHA256, artifactDigest: artifact.manifest.artifactDigest,
                transcriptSHA256: episode.transcriptSHA256,
                modelSHA256: artifact.manifest.model.sha256,
                tokenizerSHA256: artifact.manifest.tokenizer.sha256,
                configurationSHA256: artifact.manifest.configuration.sha256, prediction: prediction)
            let destination = output.appendingPathComponent("episodes")
                .appendingPathComponent(sha256(Data(episode.episodeID.utf8)) + ".json")
            let encoded = try encoder.encode(row)
            try writeOnce(encoded, to: destination)
            hashes[episode.episodeID] = sha256(encoded)
        }
        let complete = Complete(schema: "modernbert-swift-human32-complete-v1",
            candidateID: freeze.candidateID, freezeSHA256: freeze.freezeSHA256,
            artifactDigest: artifact.manifest.artifactDigest, episodeSHA256: hashes)
        try writeOnce(encoder.encode(complete), to: output.appendingPathComponent("complete.json"))
        return output
    }

    private static func writeOnce(_ bytes: Data, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            guard try Data(contentsOf: destination) == bytes else { throw ModernBERTInferenceError.invalidOutput }
            return
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: destination, options: .atomic)
    }

    private static func sha256(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

final class ModernBERTFullCandidateInferenceTests: XCTestCase {
    func testBenchmarkInputSelectionNeverOpensLabels() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transcripts = root.appendingPathComponent("transcripts")
        try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
        let bytes = Data(#"{"segments":[{"start":0,"end":1,"text":"hello"}]}"#.utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        var rows: [[String: Any]] = []
        for index in 0..<32 {
            let id = "episode-\(index)"
            try bytes.write(to: transcripts.appendingPathComponent("\(id).json"))
            rows.append(["episode_id": id, "files": [
                "transcript": ["path": "transcripts/\(id).json", "sha256": digest],
                "annotation": ["path": "annotations/forbidden-\(id).json", "sha256": digest]
            ]])
        }
        let manifest = root.appendingPathComponent("manifest.json")
        try JSONSerialization.data(withJSONObject: ["kind": "listenarc_human32_benchmark", "records": rows])
            .write(to: manifest)
        let ids = Set((0..<32).map { "episode-\($0)" })
        let inputs = try ModernBERTFullCandidateHarness.inputs(manifestURL: manifest, expectedIDs: ids)
        XCTAssertEqual(inputs.count, 32)
        XCTAssertTrue(inputs.allSatisfy { $0.transcriptURL.path.contains("/transcripts/") })
        XCTAssertThrowsError(try ModernBERTFullCandidateHarness.inputs(manifestURL: manifest,
                                                                       expectedIDs: Set(["wrong"])))
    }

    func testFrozenCandidateAll32TranscriptInference() async throws {
        let env = ProcessInfo.processInfo.environment
        let names = ["LISTENARC_MODERNBERT_CANDIDATE_PATH", "LISTENARC_MODERNBERT_FREEZE_PATH",
                     "LISTENARC_MODERNBERT_HUMAN32_MANIFEST_PATH", "LISTENARC_MODERNBERT_RUNS_PATH"]
        guard names.allSatisfy({ let value = env[$0] ?? ""; return !value.isEmpty && !value.hasPrefix("$(") }) else {
            throw XCTSkip("Set all four LISTENARC_MODERNBERT_* candidate paths to opt into 32-episode inference")
        }
        let destination = try await ModernBERTFullCandidateHarness.run(
            artifactDirectory: URL(fileURLWithPath: env[names[0]]!),
            freezeURL: URL(fileURLWithPath: env[names[1]]!),
            benchmarkManifestURL: URL(fileURLWithPath: env[names[2]]!),
            runsURL: URL(fileURLWithPath: env[names[3]]!))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("complete.json").path))
    }
}
#endif
