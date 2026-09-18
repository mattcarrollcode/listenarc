import CoreML
import Foundation

enum Diagnostics { static func emit(_ event: String, outcome: String, fields: [String: String]) {} }

@main
struct VerifierParityMain {
    struct Input: Decodable {
        let rows: [TranscriptSegment]
        let embeddings: [Float]
        let probabilities: [Double]
        let spans: [[Double]]
    }
    struct Output: Encodable { let features: [[Float]]; let probabilities: [Double] }
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else { fatalError("verifier-parity PACKAGE INPUT") }
        let compiled = try await MLModel.compileModel(at: URL(fileURLWithPath: CommandLine.arguments[1]))
        defer { try? FileManager.default.removeItem(at: compiled) }
        let settings = MLModelConfiguration(); settings.computeUnits = .cpuOnly
        let model = CoreMLModelBox(try MLModel(contentsOf: compiled, configuration: settings))
        let input = try JSONDecoder().decode(Input.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
        let calibration = try AdModelCalibration(method: "isotonic", knots: [[0, 0], [1, 1]])
        let config = AdModelConfig(schemaVersion: 5, modelVersion: "parity", experimental: true, gatePassed: false,
            failedCriteria: ["synthetic"], windowTokens: 512, strideTokens: 384,
            verifierCalibration: calibration, verifierThreshold: 0.8)
        // Encoder/context are unused by verify. The test invokes the actual
        // app's feature builder and verifier actor with exact known inputs.
        let vocabulary = FileManager.default.temporaryDirectory.appending(path: "verifier-parity-vocab-\(UUID().uuidString).txt")
        try Data("[PAD]\n[UNK]\n[CLS]\n[SEP]\n[MASK]\n".utf8).write(to: vocabulary)
        defer { try? FileManager.default.removeItem(at: vocabulary) }
        let adapter = AdEpisodeAdapter(encoder: model, context: model,
            tokenizer: try WordPiece(vocabularyURL: vocabulary), config: config, verifier: model)
        let context = AdVerificationContext(release: "parity", rows: input.rows,
            embeddings: input.embeddings, rawProbabilities: input.probabilities, width: 768)
        guard input.spans.allSatisfy({ $0.count == 2 }) else { throw AdModelAdapterError.invalidVerificationContext }
        let spans = input.spans.map { AdVerificationSpan(start: $0[0], end: $0[1]) }
        let output = Output(features: try spans.map { try context.features(for: $0) },
            probabilities: try await adapter.verify(spans, context: context))
        FileHandle.standardOutput.write(try JSONEncoder().encode(output))
    }
}
