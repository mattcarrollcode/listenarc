import CryptoKit
import Foundation
import XCTest
@testable import ListenArc

/// Hash-bound ModernBERT release directories for store and layout tests. A
/// qualified artifact carries complete (synthetic) qualification evidence.
enum ModernBERTTestArtifacts {
    static func make(qualified: Bool, artifactID: String = "modernbert-test", modelBytes: String = "runtime-bytes",
                     at location: URL? = nil, withPolicy: Bool = false) throws -> URL {
        let directory = location ?? FileManager.default.temporaryDirectory
            .appending(path: "modernbert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = directory.appending(path: "runtime.bin")
        let tokenizer = directory.appending(path: "tokenizer.json")
        let configuration = directory.appending(path: "config.json")
        try Data(modelBytes.utf8).write(to: model)
        try Data("tokenizer-bytes".utf8).write(to: tokenizer)
        try Data("configuration-bytes".utf8).write(to: configuration)
        let bindings = [
            "runtime.bin": try hash(model),
            "tokenizer.json": try hash(tokenizer),
            "config.json": try hash(configuration)
        ]
        let provisional = ModernBERTArtifactManifest(
            artifactID: artifactID, model: .init(path: "runtime.bin", sha256: bindings["runtime.bin"]!),
            tokenizer: .init(path: "tokenizer.json", sha256: bindings["tokenizer.json"]!),
            configuration: .init(path: "config.json", sha256: bindings["config.json"]!),
            maxSequenceLength: 512,
            qualification: .init(qualified: qualified, evaluationID: "eval-1", artifactDigest: ""))
        let proofHash = String(repeating: "a", count: 64)
        let freezeHash = String(repeating: "b", count: 64)
        let artifactDigest = provisional.artifactDigest
        func proof(_ kind: String, _ character: Character) -> ModernBERTArtifactManifest.Qualification.ReceiptProof {
            .init(kind: kind, sha256: String(repeating: character, count: 64),
                  candidateID: provisional.artifactID, freezeSHA256: freezeHash,
                  artifactID: provisional.artifactID, artifactDigest: artifactDigest, passed: true)
        }
        let evidence = ModernBERTArtifactManifest.Qualification.Evidence(
            candidateID: provisional.artifactID, freezeSHA256: freezeHash,
            freezeFileSHA256: proofHash, artifactID: provisional.artifactID,
            artifactDigest: artifactDigest,
            grade: .init(receipt: proof("modernbert-human32-final-grade", "c"),
                         episodeCount: 32, failedCriteria: [], coverageBlockers: []),
            parity: .init(receipt: proof("modernbert-measured-parity-v1", "d"),
                          episodeCount: 32, maximumLogitError: 0, tolerance: 1e-4,
                          tokenIDsEqual: true, wordsEqual: true, textHashesEqual: true,
                          intervalsEqual: true),
            device: .init(receipt: proof("modernbert-physical-device-v1", "e"),
                          physicalDevice: true, oldestSupported: true, backgroundPassed: true,
                          energyMeasured: true, audibleJoinPassed: true, throughputMeasured: true,
                          memoryMeasured: true, cancellationPassed: true, resumePassed: true),
            resourceHashes: ["runtime.bin": bindings["runtime.bin"]!,
                             "tokenizer.json": bindings["tokenizer.json"]!,
                             "config.json": bindings["config.json"]!])
        let manifest = ModernBERTArtifactManifest(
            artifactID: provisional.artifactID, model: provisional.model,
            tokenizer: provisional.tokenizer, configuration: provisional.configuration,
            maxSequenceLength: provisional.maxSequenceLength,
            qualification: .init(qualified: qualified, evaluationID: "eval-1",
                                 artifactDigest: provisional.artifactDigest,
                                 evidence: qualified ? evidence : nil))
        try JSONEncoder().encode(manifest).write(
            to: directory.appending(path: "manifest.json"), options: .atomic)
        if withPolicy {
            let policy = try XCTUnwrap(Bundle.main.url(
                forResource: "engine-policy", withExtension: "json", subdirectory: "AdModel")
                ?? Bundle.main.url(forResource: "engine-policy", withExtension: "json"))
            try FileManager.default.copyItem(at: policy, to: directory.appending(path: "engine-policy.json"))
        }
        return directory
    }

    private static func hash(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
