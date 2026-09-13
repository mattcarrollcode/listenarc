import CoreML
import Foundation

// The command-line runner intentionally has no diagnostic sink. All actual
// tokenization, pooling, context inference and calibration come from app sources.
enum Diagnostics {
    static func emit(_ event: String, outcome: String, fields: [String: String]) {}
}

@main
struct ParityMain {
    struct Input: Decodable {
        let lines: [TranscriptSegment]
        let duration: Double?
    }
    struct Output: Encodable {
        let probabilities: [Double]
        let tokens: [[Int32]]
        let timing: [Float]
        let elapsed: Double
    }
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 4 else { fatalError("usage: parity RELEASE VOCAB INPUT.json") }
        let release = URL(fileURLWithPath: arguments[1])
        let input = try JSONDecoder().decode(Input.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[3])))
        let tokenizer = try WordPiece(vocabularyURL: URL(fileURLWithPath: arguments[2]), bertCompatible: true)
        let settings = MLModelConfiguration()
        settings.computeUnits = .cpuOnly
        let compiledEncoder = try await MLModel.compileModel(at: release.appending(path: "AdClassifier.mlpackage"))
        let compiledContext = try await MLModel.compileModel(at: release.appending(path: "AdEpisode.mlpackage"))
        defer {
            try? FileManager.default.removeItem(at: compiledEncoder)
            try? FileManager.default.removeItem(at: compiledContext)
        }
        let config = AdModelConfig(schemaVersion: 4, modelVersion: "parity", experimental: true,
            gatePassed: false, failedCriteria: [], windowTokens: 512, strideTokens: 384)
        let adapter = AdEpisodeAdapter(
            encoder: CoreMLModelBox(try MLModel(contentsOf: compiledEncoder, configuration: settings)),
            context: CoreMLModelBox(try MLModel(contentsOf: compiledContext, configuration: settings)),
            tokenizer: tokenizer, config: config)
        let started = Date()
        let probabilities = try await adapter.lineProbabilities(for: input.lines, episodeDuration: input.duration, progress: nil)
        let output = Output(probabilities: probabilities, tokens: input.lines.map { tokenizer.encode($0.text) },
            timing: AdEpisodeAdapter.timeFeatures(input.lines, duration: input.duration), elapsed: Date().timeIntervalSince(started))
        let data = try JSONEncoder().encode(output)
        FileHandle.standardOutput.write(data)
    }
}
