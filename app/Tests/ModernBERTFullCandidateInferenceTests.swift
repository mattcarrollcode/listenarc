#if DEBUG
import AdDetectionCore
import CoreFoundation
import CryptoKit
import Foundation
import UIKit
import XCTest
@testable import ListenArc

/// Transcript-only, opt-in shipping-adapter inference. Never reads review
/// labels, invokes a grader, installs a model, or changes qualification.
enum ModernBERTFullCandidateHarness {
    struct Input: Decodable {
        let episodeID: String
        let transcriptURL: URL
        let transcriptSHA256: String
        /// Duration of the exact transcribed asset; timed models read it.
        let durationSeconds: Double
    }

    private struct Benchmark: Decodable {
        struct Row: Decodable {
            struct Files: Decodable {
                struct Transcript: Decodable { let path: String; let sha256: String }
                let transcript: Transcript
            }
            let episodeID: String
            let files: Files
            let durationSeconds: Double
            enum CodingKeys: String, CodingKey {
                case episodeID = "episode_id", files, durationSeconds = "duration_seconds"
            }
        }
        let kind: String
        let records: [Row]
    }

    struct EpisodeOutput: Encodable {
        let schema: String
        let episodeID: String
        let sourceCandidateReceiptSHA256: String
        let artifactDigest: String
        let transcriptSHA256: String
        let modelSHA256: String
        let tokenizerSHA256: String
        let configurationSHA256: String
        let durationSeconds: Double
        let durationProvenance: String
        let prediction: ModernBERTDensePrediction
        enum CodingKeys: String, CodingKey {
            case schema, episodeID = "episode_id"
            case sourceCandidateReceiptSHA256 = "source_candidate_receipt_sha256"
            case artifactDigest = "artifact_digest", transcriptSHA256 = "transcript_sha256"
            case modelSHA256 = "model_sha256", tokenizerSHA256 = "tokenizer_sha256"
            case configurationSHA256 = "configuration_sha256", prediction
            case durationSeconds = "duration_seconds", durationProvenance = "duration_provenance"
        }
    }

    struct Complete: Encodable {
        let schema: String
        let sourceCandidateReceiptSHA256: String
        let artifactDigest: String
        let episodeSHA256: [String: String]
        enum CodingKeys: String, CodingKey {
            case schema, sourceCandidateReceiptSHA256 = "source_candidate_receipt_sha256"
            case artifactDigest = "artifact_digest", episodeSHA256 = "episode_sha256"
        }
    }

    struct PredictionRow: Encodable {
        struct Span: Encodable { let start: Double; let end: Double }
        let episodeID: String
        let transcriptSHA256: String
        let spans: [Span]
        enum CodingKeys: String, CodingKey {
            case episodeID = "episode_id", transcriptSHA256 = "transcript_sha256", spans
        }
    }

    struct HarnessReceipt: Encodable {
        struct Episode: Encodable {
            let episodeID: String
            let path: String
            let sha256: String
            enum CodingKeys: String, CodingKey { case episodeID = "episode_id", path, sha256 }
        }
        struct Device: Encodable {
            let physical: Bool
            let model: String
            let osVersion: String
            enum CodingKeys: String, CodingKey { case physical, model, osVersion = "os_version" }
        }
        let kind: String
        let schemaVersion: Int
        let sourceCandidateReceiptSHA256: String
        let predictionsSHA256: String
        let artifactDigest: String
        let device: Device
        let episodes: [Episode]
        enum CodingKeys: String, CodingKey {
            case kind, schemaVersion = "schema_version"
            case sourceCandidateReceiptSHA256 = "source_candidate_receipt_sha256"
            case predictionsSHA256 = "predictions_sha256", artifactDigest = "artifact_digest"
            case device, episodes
        }
    }

    struct SourceIdentity {
        let sha256: String
        let episodeIDs: Set<String>
    }

    /// Verify the actual text_ads.calibrate.freeze_candidate schema and its
    /// exported Core ML bindings. This is hash validation, not a signature or
    /// proof of historical ordering. No manual review path is dereferenced.
    static func verifySource(receiptURL: URL, benchmarkManifestURL: URL,
                             artifact: ModernBERTValidatedArtifact) throws -> SourceIdentity {
        let receiptBytes = try Data(contentsOf: receiptURL)
        guard let receipt = try JSONSerialization.jsonObject(with: receiptBytes) as? [String: Any],
              receipt["schema_version"] as? Int == 1,
              receipt["frozen"] as? Bool == true,
              receipt["historically_exposed"] as? Bool == true,
              let ids = receipt["prediction_ids"] as? [String], ids.count == 32,
              Set(ids).count == 32,
              let inputs = receipt["inputs"] as? [String: [String: String]],
              let package = receipt["model_package"] as? [String: Any],
              let packagePath = package["path"] as? String,
              let packageFiles = package["files"] as? [String: String],
              !packageFiles.isEmpty,
              let code = receipt["code"] as? [String: String], !code.isEmpty,
              let decoder = receipt["decoder_config"] as? [String: Any],
              artifact.manifest.qualification.qualified == false else {
            throw ModernBERTInferenceError.invalidInput
        }
        let required = ["checkpoint", "tokenizer", "export", "corpus_manifest",
                        "benchmark_manifest", "role_receipt", "calibration_receipt", "predictions",
                        "training_config"]
        guard required.allSatisfy({ inputs[$0] != nil }) else { throw ModernBERTInferenceError.invalidInput }
        for binding in inputs.values {
            guard let path = binding["path"], let digest = binding["sha256"],
                  try fileSHA256(URL(fileURLWithPath: path)) == digest else {
                throw ModernBERTInferenceError.invalidInput
            }
        }
        for (path, digest) in code {
            guard try fileSHA256(URL(fileURLWithPath: path)) == digest else {
                throw ModernBERTInferenceError.invalidInput
            }
        }
        guard inputs["benchmark_manifest"]?["sha256"] == (try fileSHA256(benchmarkManifestURL)),
              inputs["tokenizer"]?["sha256"] == artifact.manifest.tokenizer.sha256,
              let checkpointHash = inputs["checkpoint"]?["sha256"],
              artifact.manifest.artifactID == "modernbert-" + String(checkpointHash.prefix(20)),
              let exportPath = inputs["export"]?["path"] else {
            throw ModernBERTInferenceError.invalidInput
        }
        let packageURL = URL(fileURLWithPath: packagePath).standardizedFileURL
        let export = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: exportPath))) as? [String: Any]
        guard export?["kind"] as? String == "modernbert-coreml-export",
              export?["smoke_only"] as? Bool == false,
              export?["checkpoint_sha256"] as? String == checkpointHash,
              let exportedFiles = export?["files"] as? [String: String],
              exportedFiles == packageFiles,
              try AdModelReleaseLayout.contentSHA256(packageURL) == artifact.manifest.model.sha256 else {
            throw ModernBERTInferenceError.invalidInput
        }
        let actualFiles = try FileManager.default.subpathsOfDirectory(atPath: packageURL.path)
            .filter { FileManager.default.fileExists(atPath: packageURL.appendingPathComponent($0).path,
                                                      isDirectory: nil) &&
                (try? packageURL.appendingPathComponent($0).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        guard Set(actualFiles) == Set(packageFiles.keys) else { throw ModernBERTInferenceError.invalidInput }
        for (relative, digest) in packageFiles {
            let components = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.isEmpty,
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  !relative.contains("\\"),
                  try fileSHA256(packageURL.appendingPathComponent(relative)) == digest else {
                throw ModernBERTInferenceError.invalidInput
            }
        }
        let runtime = try JSONSerialization.jsonObject(with: Data(contentsOf: artifact.configurationURL)) as? [String: Any]
        let runtimeDecoder = runtime?["decoder"] as? [String: Any]
        let trainingPath = inputs["training_config"]!["path"]!
        let training = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: trainingPath))) as? [String: Any]
        guard runtime?["maxSequenceLength"] as? Int == artifact.manifest.maxSequenceLength,
              runtime?["maxSequenceLength"] as? Int == training?["max_length"] as? Int,
              runtime?["overlapTokens"] as? Int == training?["overlap"] as? Int,
              runtimeDecoder?.count == decoder.count + 1,
              runtimeDecoder?["mode"] as? String == "semi_markov",
              decoder.allSatisfy({ key, value in
                  guard let expected = value as? NSNumber,
                        let actual = runtimeDecoder?[key] as? NSNumber,
                        CFGetTypeID(expected) != CFBooleanGetTypeID(),
                        CFGetTypeID(actual) != CFBooleanGetTypeID() else { return false }
                  return actual.doubleValue == expected.doubleValue
              }) else {
            throw ModernBERTInferenceError.invalidInput
        }
        return SourceIdentity(sha256: sha256(receiptBytes), episodeIDs: Set(ids))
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
            guard row.durationSeconds.isFinite, row.durationSeconds > 0 else {
                throw ModernBERTInferenceError.invalidInput
            }
            return Input(episodeID: row.episodeID, transcriptURL: url, transcriptSHA256: digest,
                         durationSeconds: row.durationSeconds)
        }
    }

    static func run(artifactDirectory: URL, sourceReceiptURL: URL, benchmarkManifestURL: URL,
                    runsURL: URL) async throws -> URL {
        let artifact = try ModernBERTArtifactLoader.load(at: artifactDirectory, requireQualified: false)
        let source = try verifySource(receiptURL: sourceReceiptURL,
                                      benchmarkManifestURL: benchmarkManifestURL, artifact: artifact)
        let episodes = try inputs(manifestURL: benchmarkManifestURL, expectedIDs: source.episodeIDs)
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
        var predictionRows: [PredictionRow] = []
        var episodeFiles: [HarnessReceipt.Episode] = []
        for episode in episodes {
            try Task.checkCancellation()
            let bytes = try Data(contentsOf: episode.transcriptURL)
            guard sha256(bytes) == episode.transcriptSHA256 else { throw ModernBERTInferenceError.invalidInput }
            let transcript = try ModernBERTPredictionRunner.readTranscript(bytes)
            // Same duration the Python grader uses (manifest duration_seconds).
            let prediction = try await adapter.densePrediction(for: transcript,
                                                               episodeDuration: episode.durationSeconds)
            let row = EpisodeOutput(schema: "modernbert-swift-human32-prediction-v1",
                episodeID: episode.episodeID, sourceCandidateReceiptSHA256: source.sha256,
                artifactDigest: artifact.manifest.artifactDigest,
                transcriptSHA256: episode.transcriptSHA256,
                modelSHA256: artifact.manifest.model.sha256,
                tokenizerSHA256: artifact.manifest.tokenizer.sha256,
                configurationSHA256: artifact.manifest.configuration.sha256,
                durationSeconds: episode.durationSeconds,
                durationProvenance: "human32_manifest.duration_seconds", prediction: prediction)
            let destination = output.appendingPathComponent("episodes")
                .appendingPathComponent(sha256(Data(episode.episodeID.utf8)) + ".json")
            let encoded = try encoder.encode(row)
            try writeOnce(encoded, to: destination)
            hashes[episode.episodeID] = sha256(encoded)
            episodeFiles.append(.init(episodeID: episode.episodeID, path: destination.path,
                                      sha256: sha256(encoded)))
            predictionRows.append(.init(episodeID: episode.episodeID,
                transcriptSHA256: episode.transcriptSHA256,
                spans: prediction.intervals.map { .init(start: $0.start, end: $0.end) }))
        }
        let predictionsBytes = try encoder.encode(predictionRows)
        try writeOnce(predictionsBytes, to: output.appendingPathComponent("predictions.json"))
        #if targetEnvironment(simulator)
        let physical = false
        #else
        let physical = true
        #endif
        let device = await MainActor.run {
            HarnessReceipt.Device(physical: physical, model: UIDevice.current.model,
                                  osVersion: UIDevice.current.systemVersion)
        }
        let harness = HarnessReceipt(kind: "listenarc-swift-coreml-human32-preview-v1",
            schemaVersion: 1, sourceCandidateReceiptSHA256: source.sha256,
            predictionsSHA256: sha256(predictionsBytes), artifactDigest: artifact.manifest.artifactDigest,
            device: device, episodes: episodeFiles)
        try writeOnce(encoder.encode(harness), to: output.appendingPathComponent("harness-receipt.json"))
        let complete = Complete(schema: "modernbert-swift-human32-complete-v1",
            sourceCandidateReceiptSHA256: source.sha256,
            artifactDigest: artifact.manifest.artifactDigest, episodeSHA256: hashes)
        try writeOnce(encoder.encode(complete), to: output.appendingPathComponent("complete.json"))
        return output
    }

    private static func writeOnce(_ bytes: Data, to destination: URL) throws {
        guard destination.resolvingSymlinksInPath() == destination.standardizedFileURL else {
            throw ModernBERTInferenceError.invalidInput
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            guard try Data(contentsOf: destination) == bytes else { throw ModernBERTInferenceError.invalidOutput }
            return
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: destination, options: .atomic)
    }

    private static func fileSHA256(_ url: URL) throws -> String {
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        var hasher = SHA256()
        while true {
            let chunk = try stream.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

final class ModernBERTFullCandidateInferenceTests: XCTestCase {
    func testCurrentPythonReceiptAndPackageBindingsWithoutLegacyFreezeFields() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func save(_ name: String, _ bytes: Data) throws -> (URL, String) {
            let url = root.appendingPathComponent(name)
            try bytes.write(to: url)
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return (url, hash)
        }
        func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
        let checkpoint = try save("checkpoint", Data("weight".utf8))
        let tokenizer = try save("tokenizer.json", Data("tokenizer".utf8))
        let benchmark = try save("benchmark.json", Data("benchmark".utf8))
        let training = try save("training.json", json(["max_length": 128, "overlap": 32]))
        let package = root.appendingPathComponent("model.mlpackage")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let weight = try save("model.mlpackage/weight.bin", Data("coreml".utf8))
        let export = try save("export.json", json([
            "kind": "modernbert-coreml-export", "smoke_only": false,
            "checkpoint_sha256": checkpoint.1, "files": ["weight.bin": weight.1]
        ]))
        let decoder: [String: Any] = ["threshold": 0.2, "temperature": 1.0,
            "boundary_weight": 0.25, "duration_weight": 0.15, "segment_penalty": 2.0,
            "min_seconds": 0.1, "max_seconds": 300.0, "max_words": 700,
            "max_gap_seconds": 3.0]
        var runtimeDecoder = decoder
        runtimeDecoder["mode"] = "semi_markov"
        let config = try save("config.json", json(["maxSequenceLength": 128,
            "overlapTokens": 32, "decoder": runtimeDecoder]))
        let modelHash = try AdModelReleaseLayout.contentSHA256(package)
        let manifest = ModernBERTArtifactManifest(
            artifactID: "modernbert-" + checkpoint.1.prefix(20),
            model: .init(path: "model.mlpackage", sha256: modelHash),
            tokenizer: .init(path: "tokenizer.json", sha256: tokenizer.1),
            configuration: .init(path: "config.json", sha256: config.1),
            maxSequenceLength: 128,
            qualification: .init(qualified: false, evaluationID: "candidate", artifactDigest: ""))
        let artifact = ModernBERTValidatedArtifact(manifest: manifest, directory: root,
            modelURL: package, tokenizerURL: tokenizer.0, configurationURL: config.0, identity: "test")
        var inputs: [String: [String: String]] = [:]
        for (name, file) in ["checkpoint": checkpoint, "tokenizer": tokenizer,
                             "benchmark_manifest": benchmark, "export": export,
                             "training_config": training] {
            inputs[name] = ["path": file.0.path, "sha256": file.1]
        }
        for name in ["corpus_manifest", "role_receipt", "calibration_receipt", "predictions"] {
            let file = try save(name, Data(name.utf8))
            inputs[name] = ["path": file.0.path, "sha256": file.1]
        }
        let code = try save("code.py", Data("source".utf8))
        let ids = (0..<32).map { "episode-\($0)" }
        let receipt = try save("candidate-receipt.json", json([
            "schema_version": 1, "frozen": true, "historically_exposed": true,
            "prediction_ids": ids, "inputs": inputs, "code": [code.0.path: code.1],
            "decoder_config": decoder,
            "model_package": ["path": package.path, "files": ["weight.bin": weight.1]]
        ]))
        let identity = try ModernBERTFullCandidateHarness.verifySource(
            receiptURL: receipt.0, benchmarkManifestURL: benchmark.0, artifact: artifact)
        XCTAssertEqual(identity.episodeIDs, Set(ids))
        XCTAssertEqual(identity.sha256, receipt.1)
        try Data("changed".utf8).write(to: weight.0)
        XCTAssertThrowsError(try ModernBERTFullCandidateHarness.verifySource(
            receiptURL: receipt.0, benchmarkManifestURL: benchmark.0, artifact: artifact))
    }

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
            rows.append(["episode_id": id, "duration_seconds": 60.0 + Double(index), "files": [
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
        XCTAssertEqual(inputs.map(\.durationSeconds).sorted(), (0..<32).map { 60.0 + Double($0) })
        XCTAssertThrowsError(try ModernBERTFullCandidateHarness.inputs(manifestURL: manifest,
                                                                       expectedIDs: Set(["wrong"])))
    }

    func testFrozenCandidateAll32TranscriptInference() async throws {
        let env = ProcessInfo.processInfo.environment
        let names = ["LISTENARC_MODERNBERT_CANDIDATE_PATH", "LISTENARC_MODERNBERT_SOURCE_RECEIPT_PATH",
                     "LISTENARC_MODERNBERT_HUMAN32_MANIFEST_PATH", "LISTENARC_MODERNBERT_RUNS_PATH"]
        guard names.allSatisfy({ let value = env[$0] ?? ""; return !value.isEmpty && !value.hasPrefix("$(") }) else {
            throw XCTSkip("Set all four LISTENARC_MODERNBERT_* candidate paths to opt into 32-episode inference")
        }
        let destination = try await ModernBERTFullCandidateHarness.run(
            artifactDirectory: URL(fileURLWithPath: env[names[0]]!),
            sourceReceiptURL: URL(fileURLWithPath: env[names[1]]!),
            benchmarkManifestURL: URL(fileURLWithPath: env[names[2]]!),
            runsURL: URL(fileURLWithPath: env[names[3]]!))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("complete.json").path))
    }
}
#endif
