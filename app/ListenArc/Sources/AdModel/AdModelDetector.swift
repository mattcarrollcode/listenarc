import CoreML
import Foundation

// Core ML's Objective-C feature types are not annotated for Swift 6
// concurrency. These values are immutable for the lifetime of a prediction,
// and the owning detector supplies the serialization guarantee.
private final class AdModelInput: NSObject, MLFeatureProvider, @unchecked Sendable {
    private let features: [String: MLFeatureValue]

    init(inputIds: MLMultiArray, attentionMask: MLMultiArray) {
        self.features = [
            "input_ids": MLFeatureValue(multiArray: inputIds),
            "attention_mask": MLFeatureValue(multiArray: attentionMask),
        ]
    }

    var featureNames: Set<String> { Set(features.keys) }

    func featureValue(for featureName: String) -> MLFeatureValue? {
        features[featureName]
    }
}

/// The loaded model is immutable; this box lets Core ML's concurrent
/// prediction API receive it without transferring actor-isolated state.
/// Carries an `MLModel` across isolation boundaries. Core ML models are
/// thread-safe for inference but not `Sendable`, so the box is the one place
/// that unsafety is asserted, rather than at every call site.
final class CoreMLModelBox: @unchecked Sendable {
    let value: MLModel

    init(_ value: MLModel) {
        self.value = value
    }

    fileprivate func prediction(from provider: AdModelInput) async throws -> MLFeatureProvider {
        try await value.prediction(from: provider)
    }
}

struct AdModelWindow: Equatable, Sendable {
    let index: Int
    let startLineIndex: Int
    let lineIndices: [Int]
    let inputIds: [Int32]
    let attentionMask: [Int32]
    let tokenLineIndices: [Int]
    let rawTokenCount: Int

    var tokenCount: Int { inputIds.count }
    var realTokenCount: Int { rawTokenCount + 2 }
}

struct AdModelWindowingResult: Equatable, Sendable {
    let windows: [AdModelWindow]
    let truncatedLineIndices: [Int]

    var truncatedLineCount: Int { truncatedLineIndices.count }
}

struct AdModelPassMetrics: Equatable, Sendable {
    let windowCount: Int
    let truncatedLineCount: Int
    let wallClockSeconds: Double
}

enum AdModelDetectorError: Error, Equatable, LocalizedError, Sendable {
    case invalidConfiguration
    case missingOutput(String)
    case invalidOutputShape([Int])
    case nonFiniteOutput

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return "The ad model window configuration is invalid."
        case .missingOutput(let name):
            return "The ad model did not produce the required output \(name)."
        case .invalidOutputShape(let shape):
            return "The ad model output has an invalid shape: \(shape)."
        case .nonFiniteOutput:
            return "The ad model returned an invalid numerical result."
        }
    }
}

/// Runs the model on a generic actor so Core ML work cannot occupy the main
/// actor. Predictions stay sequential because the accelerator is a shared
/// resource and concurrent calls increase memory pressure without improving
/// throughput for this fixed-shape model.
actor AdModelDetector {
    private let model: CoreMLModelBox
    private let tokenizer: WordPiece
    private let config: AdModelConfig


    init(model: CoreMLModelBox, tokenizer: WordPiece, config: AdModelConfig) {
        self.model = model
        self.tokenizer = tokenizer
        self.config = config

    }

    /// Returns one raw model probability for every transcript line.
    ///
    /// The model predicts at token level (and may see a line more than once
    /// when windows overlap). Predictions are first averaged within each
    /// line/window occurrence and then across occurrences, exactly as they
    /// are for detect(_:). Decoding is deliberately not part of this API;
    /// the engine owns thresholding, merging, and duration gates.
    ///
    /// `progress` reports completed windows as a 0...1 fraction. Inference is
    /// the long pole of the ad stage — one prediction per window, sequentially
    /// — so the window loop is the only place with enough resolution to move a
    /// progress bar. It is called from this actor, never the main one.
    func lineProbabilities(
        _ lines: [TranscriptSegment],
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [Double] {
        let inference = try await inferLineProbabilities(lines, progress: progress)
        log(metrics: inference.metrics)
        return inference.lineProbabilities
    }

    private struct LineProbabilityInference: Sendable {
        let lineProbabilities: [Double]
        let metrics: AdModelPassMetrics
    }

    private func inferLineProbabilities(
        _ lines: [TranscriptSegment],
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> LineProbabilityInference {
        let started = DispatchTime.now().uptimeNanoseconds
        let windowing = try Self.buildWindows(
            lines: lines, tokenizer: tokenizer, config: config)
        var perLineProbabilities = [[Double]](repeating: [], count: lines.count)

        let windowCount = windowing.windows.count
        progress?(windowCount == 0 ? 1 : 0)
        for (index, window) in windowing.windows.enumerated() {
            let probabilities = try await predict(window)
            var valuesByLine = [Int: [Double]]()
            for tokenIndex in window.tokenLineIndices.indices {
                let lineIndex = window.tokenLineIndices[tokenIndex]
                guard lineIndex >= 0,
                      window.attentionMask[tokenIndex] != 0 else { continue }
                valuesByLine[lineIndex, default: []].append(probabilities[tokenIndex])
            }
            for (lineIndex, values) in valuesByLine {
                guard !values.isEmpty else { continue }
                perLineProbabilities[lineIndex].append(
                    values.reduce(0, +) / Double(values.count))
            }
            progress?(Double(index + 1) / Double(windowCount))
        }

        let lineProbabilities = perLineProbabilities.map { values in
            guard !values.isEmpty else { return 0.0 }
            return values.reduce(0, +) / Double(values.count)
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
        let metrics = AdModelPassMetrics(
            windowCount: windowCount,
            truncatedLineCount: windowing.truncatedLineCount,
            wallClockSeconds: elapsed)
        return LineProbabilityInference(lineProbabilities: lineProbabilities, metrics: metrics)
    }

    private func log(metrics: AdModelPassMetrics) {
        Diagnostics.emit("model.inference", outcome: "succeeded", fields: [
            "windows": "\(metrics.windowCount)", "truncated_lines": "\(metrics.truncatedLineCount)",
            "seconds": "\(metrics.wallClockSeconds)"])
    }

    /// Builds fixed-size inputs while preserving transcript line boundaries.
    static func buildWindows(
        lines: [TranscriptSegment],
        tokenizer: WordPiece,
        config: AdModelConfig
    ) throws -> AdModelWindowingResult {
        guard config.windowTokens >= 3,
              config.strideTokens > 0,
              config.strideTokens < config.windowTokens else {
            throw AdModelDetectorError.invalidConfiguration
        }

        let rawLimit = config.windowTokens - 2
        var encodedLines = [[Int32]]()
        var truncatedLineIndices = [Int]()
        encodedLines.reserveCapacity(lines.count)

        for (lineIndex, line) in lines.enumerated() {
            let encoded = tokenizer.encode(line.text)
            if encoded.count > rawLimit {
                truncatedLineIndices.append(lineIndex)
            }
            encodedLines.append(Array(encoded.prefix(rawLimit)))
        }

        var windows = [AdModelWindow]()
        var startLineIndex = 0
        while startLineIndex < lines.count {
            var endLineIndex = startLineIndex
            var rawTokenCount = 0
            while endLineIndex < lines.count {
                let lineTokenCount = encodedLines[endLineIndex].count
                if endLineIndex > startLineIndex,
                   rawTokenCount + lineTokenCount > rawLimit {
                    break
                }
                rawTokenCount += lineTokenCount
                endLineIndex += 1
                if rawTokenCount >= rawLimit { break }
            }
            if endLineIndex == startLineIndex {
                endLineIndex += 1
            }

            let selectedLines = Array(startLineIndex..<endLineIndex)
            var rawIds = [Int32]()
            var tokenLineIndices = [Int]()
            rawIds.reserveCapacity(rawTokenCount)
            tokenLineIndices.reserveCapacity(config.windowTokens)
            for lineIndex in selectedLines {
                rawIds.append(contentsOf: encodedLines[lineIndex])
                tokenLineIndices.append(
                    contentsOf: repeatElement(lineIndex, count: encodedLines[lineIndex].count))
            }

            var inputIds = [Int32](repeating: 0, count: config.windowTokens)
            var attentionMask = [Int32](repeating: 0, count: config.windowTokens)
            var mappedLineIndices = [Int](repeating: -1, count: config.windowTokens)
            inputIds[0] = 101
            attentionMask[0] = 1
            for (offset, value) in rawIds.enumerated() {
                inputIds[offset + 1] = value
                attentionMask[offset + 1] = 1
                mappedLineIndices[offset + 1] = tokenLineIndices[offset]
            }
            inputIds[rawIds.count + 1] = 102
            attentionMask[rawIds.count + 1] = 1

            let window = AdModelWindow(
                index: windows.count,
                startLineIndex: startLineIndex,
                lineIndices: selectedLines,
                inputIds: inputIds,
                attentionMask: attentionMask,
                tokenLineIndices: mappedLineIndices,
                rawTokenCount: rawIds.count)
            windows.append(window)

            guard endLineIndex < lines.count else { break }
            // Match the release builder exactly: snap the token stride to the
            // earliest non-empty selected line at or beyond the stride. If a
            // short final overlap never reaches it, retain the last line.
            var offset = 0
            var nextStart = max(startLineIndex + 1, endLineIndex - 1)
            for candidate in selectedLines {
                if offset >= config.strideTokens,
                   !encodedLines[candidate].isEmpty {
                    nextStart = candidate
                    break
                }
                offset += encodedLines[candidate].count
            }
            startLineIndex = max(startLineIndex + 1, nextStart)
        }

        return AdModelWindowingResult(
            windows: windows, truncatedLineIndices: truncatedLineIndices)
    }

    private func predict(_ window: AdModelWindow) async throws -> [Double] {
        let ids = try Self.multiArray(window.inputIds, shape: [1, config.windowTokens])
        let mask = try Self.multiArray(window.attentionMask, shape: [1, config.windowTokens])
        let provider = AdModelInput(inputIds: ids, attentionMask: mask)
        let output = try await model.prediction(from: provider)
        guard let logits = output.featureValue(for: "var_918")?.multiArrayValue else {
            throw AdModelDetectorError.missingOutput("var_918")
        }
        let shape = logits.shape.map(\.intValue)
        guard shape == [1, config.windowTokens, 2] else {
            throw AdModelDetectorError.invalidOutputShape(shape)
        }

        let tokenStride = logits.strides[1].intValue
        let classStride = logits.strides[2].intValue
        var probabilities = [Double](repeating: 0, count: config.windowTokens)
        for tokenIndex in probabilities.indices {
            let base = tokenIndex * tokenStride
            let first: Double
            let second: Double
            switch logits.dataType {
            case .double:
                let values = logits.dataPointer.assumingMemoryBound(to: Double.self)
                first = values[base]
                second = values[base + classStride]
            case .float32:
                let values = logits.dataPointer.assumingMemoryBound(to: Float.self)
                first = Double(values[base])
                second = Double(values[base + classStride])
            case .float16:
                let values = logits.dataPointer.assumingMemoryBound(to: Float16.self)
                first = Double(values[base])
                second = Double(values[base + classStride])
            default:
                throw AdModelDetectorError.invalidOutputShape(shape)
            }
            let maximum = max(first, second)
            guard first.isFinite, second.isFinite else {
                throw AdModelDetectorError.nonFiniteOutput
            }
            let firstExponent = exp(first - maximum)
            let secondExponent = exp(second - maximum)
            probabilities[tokenIndex] = secondExponent / (firstExponent + secondExponent)
        }
        return probabilities
    }

    private static func multiArray(_ values: [Int32], shape: [Int]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map(NSNumber.init(value:)), dataType: .int32)
        guard array.count == values.count else {
            throw AdModelDetectorError.invalidOutputShape(shape)
        }
        let destination = array.dataPointer.assumingMemoryBound(to: Int32.self)
        values.withUnsafeBufferPointer { source in
            destination.update(from: source.baseAddress!, count: source.count)
        }
        return array
    }
}
