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
        let verificationSpans: [[Double]]?
    }
    struct Output: Encodable {
        let probabilities: [Double]
        var starts: [Double]? = nil
        var ends: [Double]? = nil
        var verification: [Double]? = nil
        let tokens: [[Int32]]
        let timing: [Float]
        let elapsed: Double
    }
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 4 || (arguments.count == 5 && arguments[4] == "--boundary") else { fatalError("usage: parity RELEASE VOCAB INPUT.json") }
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
        var config = AdModelConfig(schemaVersion: 4, modelVersion: "parity", experimental: true,
            gatePassed: false, failedCriteria: [], windowTokens: 512, strideTokens: 384)
        if arguments.count == 5 {
            config = try JSONDecoder().decode(AdModelConfig.self, from: Data(contentsOf: release.appending(path: "config.json")))
            guard config.schemaVersion == 5 else { fatalError("boundary parity requires schema 5") }
            // Return raw probabilities so Python and Swift compare inference,
            // with calibration applied separately by the same interval replay.
            let identity = try AdModelCalibration(method: "isotonic", knots: [[0, 0], [1, 1]])
            config.calibration = identity; config.startCalibration = identity; config.endCalibration = identity
        }
        var verifier: CoreMLModelBox?
        var compiledVerifier: URL?
        if config.verifierModelSHA256 != nil {
            let url = try await MLModel.compileModel(at: release.appending(path: "AdVerifier.mlpackage"))
            compiledVerifier = url
            verifier = CoreMLModelBox(try MLModel(contentsOf: url, configuration: settings))
        }
        defer { if let compiledVerifier { try? FileManager.default.removeItem(at: compiledVerifier) } }
        let adapter = AdEpisodeAdapter(
            encoder: CoreMLModelBox(try MLModel(contentsOf: compiledEncoder, configuration: settings)),
            context: CoreMLModelBox(try MLModel(contentsOf: compiledContext, configuration: settings)),
            tokenizer: tokenizer, config: config, verifier: verifier)
        let started = Date()
        let prediction = try await adapter.prediction(for: input.lines, episodeDuration: input.duration, progress: nil)
        var output = Output(probabilities: prediction.probabilities, tokens: input.lines.map { tokenizer.encode($0.text) },
            timing: AdEpisodeAdapter.timeFeatures(input.lines, duration: input.duration), elapsed: Date().timeIntervalSince(started))
        if arguments.count == 5 { output.starts = prediction.boundaries.starts; output.ends = prediction.boundaries.ends }
        if let spans = input.verificationSpans {
            guard let context = prediction.verificationContext, spans.allSatisfy({ $0.count == 2 }) else {
                throw AdModelAdapterError.invalidVerificationContext
            }
            output.verification = try await adapter.verify(spans.map { .init(start: $0[0], end: $0[1]) }, context: context)
        }
        let data = try JSONEncoder().encode(output)
        FileHandle.standardOutput.write(data)
    }
}
