import CoreML
import Foundation

struct TokenizedInput: Decodable {
    struct Window: Decodable {
        let index: Int
        let inputIds: [Int]
        let attentionMask: [Int]
    }
    let windows: [Window]
}

enum BenchError: Error, CustomStringConvertible {
    case usage
    case noWindows
    case invalidShape

    var description: String {
        switch self {
        case .usage: return "usage: coreml-bench <mlpackage> <pretokenized.json> <windowTokens> <stride>"
        case .noWindows: return "pretokenized input contains no windows"
        case .invalidShape: return "a window's input_ids or attention_mask does not match windowTokens"
        }
    }
}

func multiArray(_ values: [Int], shape: [Int]) throws -> MLMultiArray {
    let array = try MLMultiArray(shape: shape.map(NSNumber.init(value:)), dataType: .int32)
    for (index, value) in values.enumerated() {
        array[index] = NSNumber(value: value)
    }
    return array
}

func computePlanSummary(_ url: URL, configuration: MLModelConfiguration) async -> String {
    guard #available(macOS 14.4, *) else {
        return "unavailable-before-macOS-14.4"
    }
    do {
        let plan = try await MLComputePlan.load(contentsOf: url, configuration: configuration)
        var counts: [String: Int] = [:]
        switch plan.modelStructure {
        case .program(let program):
            for function in program.functions.values {
                for operation in function.block.operations {
                    if let usage = plan.deviceUsage(for: operation) {
                        counts[usage.preferred.description, default: 0] += 1
                    }
                }
            }
        case .neuralNetwork(let network):
            for layer in network.layers {
                if let usage = plan.deviceUsage(for: layer) {
                    counts[usage.preferred.description, default: 0] += 1
                }
            }
        case .pipeline, .unsupported:
            break
        @unknown default:
            break
        }
        if counts.isEmpty { return "available-no-operation-usage" }
        return counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    } catch {
        return "unavailable: \(error)"
    }
}

func run() async throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard arguments.count == 4, let windowTokens = Int(arguments[2]), let stride = Int(arguments[3]) else {
        throw BenchError.usage
    }
    let modelURL = URL(fileURLWithPath: arguments[0])
    let compiledURL: URL
    if modelURL.pathExtension == "mlpackage" {
        compiledURL = try await MLModel.compileModel(at: modelURL)
    } else {
        compiledURL = modelURL
    }
    let configuration = MLModelConfiguration()
    configuration.computeUnits = .all
    let model = try MLModel(contentsOf: compiledURL, configuration: configuration)
    let data = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))
    let tokenized = try JSONDecoder().decode(TokenizedInput.self, from: data)
    guard !tokenized.windows.isEmpty else { throw BenchError.noWindows }

    let start = DispatchTime.now().uptimeNanoseconds
    for window in tokenized.windows {
        guard window.inputIds.count == windowTokens, window.attentionMask.count == windowTokens else {
            throw BenchError.invalidShape
        }
        let ids = try multiArray(window.inputIds, shape: [1, windowTokens])
        let mask = try multiArray(window.attentionMask, shape: [1, windowTokens])
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: ids),
            "attention_mask": MLFeatureValue(multiArray: mask),
        ])
        _ = try await model.prediction(from: provider)
    }
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
    let minutes = tokenized.windows.count > 0 ? Double(tokenized.windows.count) : 1
    print("windows=\(tokenized.windows.count) windowTokens=\(windowTokens) stride=\(stride)")
    print(String(format: "wallClockSec=%.3f", elapsed))
    print(String(format: "meanWindowMs=%.3f", elapsed * 1000 / minutes))
    print("computeUnits=requested-all")
    print("computePlan=\(await computePlanSummary(compiledURL, configuration: configuration))")
}

@main
struct BenchMain {
    static func main() async {
        do {
            try await run()
        } catch {
            fputs("coreml-bench: \(error)\n", stderr)
            exit(2)
        }
    }
}
