import Foundation
import AdDetectionCore

struct Request: Decodable {
    let id: String
    let rows: [TranscriptSegment]
    let duration: Double
    let probabilities: [Double]
    let mode: String
    let trained: Trained?
    struct Trained: Decodable { let starts: [Double]; let ends: [Double]; let verification: [Double] }
}
struct Result: Encodable {
    let id: String
    let mode: String
    let intervals: [[Double]]
    let lexical: [[Double]]
    let rejected: [Rejection]
    struct Rejection: Encodable { let start: Double; let end: Double; let reason: String }
}

@main
struct Main {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            throw NSError(domain: "Usage: ad-quality-replay POLICY.json < requests.jsonl", code: 1)
        }
        let policyURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let policyData = try Data(contentsOf: policyURL)
        let original = try AdEnginePolicy.load(from: policyURL)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        while let line = readLine() {
            let request = try decoder.decode(Request.self, from: Data(line.utf8))
            guard request.probabilities.count == request.rows.count,
                  request.probabilities.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
                  request.duration.isFinite, request.duration > 0,
                  request.rows.allSatisfy({ $0.start >= 0 && $0.end > $0.start && $0.end <= request.duration }),
                  zip(request.rows, request.rows.dropFirst()).allSatisfy({ $0.start <= $1.start }) else {
                throw NSError(domain: "Invalid replay scores/timing", code: 2)
            }
            let lexical = AdDetector.detect(request.rows)
            let result: AdEngineResult
            if request.mode == "span" {
                result = AdSpanDecoder.detect(transcript: request.rows, probabilities: request.probabilities,
                    lexical: lexical, enter: original.decode.enterThreshold, stay: original.decode.stayThreshold,
                    policy: original.decode.span,
                    trained: .init(starts: request.trained?.starts ?? [], ends: request.trained?.ends ?? [],
                                   verification: request.trained?.verification ?? []), collectTrace: true)
            } else {
                guard ["shipped", "model", "lexical", "hysteresis", "semiCRF"].contains(request.mode) else {
                    throw NSError(domain: "Unknown replay mode", code: 3)
                }
                var object = try JSONSerialization.jsonObject(with: policyData) as! [String: Any]
                if ["hysteresis", "semiCRF"].contains(request.mode) {
                    object["passthrough"] = false
                    var decode = object["decode"] as! [String: Any]
                    decode["mode"] = request.mode; object["decode"] = decode
                }
                let policy = try decoder.decode(AdEnginePolicy.self, from: JSONSerialization.data(withJSONObject: object))
                try policy.validate()
                result = AdEngine.detect(transcript: request.rows, episodeDuration: request.duration,
                    lexical: request.mode == "model" ? [] : lexical,
                    modelProbabilities: request.mode == "lexical" ? nil : request.probabilities,
                    policy: policy, modelIsCalibrated: request.mode != "lexical",
                    emitModelOnly: request.mode != "lexical", collectTrace: true)
            }
            let output = Result(id: request.id, mode: request.mode,
                intervals: result.blocks.map { [$0.start, $0.end] },
                lexical: lexical.map { [$0.startSec, $0.endSec] },
                rejected: result.rejected.map { .init(start: $0.start, end: $0.end, reason: $0.reason.rawValue) })
            print(String(decoding: try encoder.encode(output), as: UTF8.self))
        }
    }
}
